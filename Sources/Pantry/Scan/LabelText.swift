import Foundation
import Vision

struct ScanLexiconFile: Decodable, Sendable {
  var source: String?
  var brands: [String]
  var skip: [String]
  var stores: [String: [String]]
  var densities: [DensityRow]

  struct DensityRow: Decodable, Sendable {
    var keys: [String]
    var g_ml: Double
  }
}

/// Small pure cache. `make` runs outside the lock, so a racing pair of callers
/// may both compute — fine, every memoized function here is pure.
final class ScanMemo<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [Key: Value] = [:]
  private let limit: Int

  init(limit: Int = 512) { self.limit = limit }

  func value(_ key: Key, _ make: (Key) -> Value) -> Value {
    lock.lock()
    let hit = storage[key]
    lock.unlock()
    if let hit { return hit }
    let made = make(key)
    lock.lock()
    if storage.count >= limit { storage.removeAll(keepingCapacity: true) }
    storage[key] = made
    lock.unlock()
    return made
  }
}

enum ScanLexicon {
  static let file: ScanLexiconFile = load()

  /// Sorted once. This used to sort on every access, from inside the per-frame
  /// OCR loop.
  static let brands: [String] = file.brands.sorted { $0.count > $1.count }
  static let skip: [String] = file.skip

  /// Languages the OCR passes will try, in priority order.
  ///
  /// Was hardcoded to `en-US`, which quietly capped the scanner at English
  /// packaging — the "foreign-language label" case it is supposed to serve.
  /// The device's own languages come first, English after, and the list is
  /// capped: Vision reads each language it is given, so an unused one is pure
  /// cost on every frame.
  static let recognitionLanguages: [String] = {
    let probe = VNRecognizeTextRequest()
    // Ask at the level the live pass runs. `.accurate` supports a superset, so
    // a list valid for `.fast` is valid for both.
    probe.recognitionLevel = .fast
    let supported = (try? probe.supportedRecognitionLanguages()) ?? []
    guard !supported.isEmpty else { return ["en-US"] }

    var wanted: [String] = []
    func add(_ language: String) {
      guard !wanted.contains(language), wanted.count < 3 else { return }
      wanted.append(language)
    }
    for tag in Locale.preferredLanguages.prefix(3) {
      if let exact = supported.first(where: { $0 == tag }) {
        add(exact)
        continue
      }
      // Vision names its languages regionally — "fr-FR", "zh-Hans". Match on
      // the language subtag so a device set to fr-CA still reads French.
      guard let code = Locale(identifier: tag).language.languageCode?.identifier else { continue }
      if let near = supported.first(where: { $0 == code || $0.hasPrefix(code + "-") }) {
        add(near)
      }
    }
    if let english = supported.first(where: { $0 == "en-US" || $0.hasPrefix("en") }) {
      add(english)
    }
    return wanted.isEmpty ? ["en-US"] : wanted
  }()

  static let ocrHints: [String] = {
    var words = Array(brands.prefix(40))
    for row in file.densities {
      for key in row.keys where key.count >= 4 { words.append(key) }
    }
    var seen = Set<String>()
    return words.filter { seen.insert($0).inserted }
  }()

  /// Density keys long enough to name a food, flattened once.
  static let staples: [String] = {
    var out: [String] = []
    for row in file.densities {
      for key in row.keys where key.count >= 4 { out.append(key) }
    }
    return out
  }()

  private static let privateLabelCache = ScanMemo<String, [String]>(limit: 64)

  static func privateLabels(for store: String) -> [String] {
    privateLabelCache.value(store) { store in
      let needle = store.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !needle.isEmpty else { return [] }
      if let exact = file.stores.first(where: { $0.key.lowercased() == needle }) {
        return exact.value
      }
      if let partial = file.stores.first(where: {
        needle.contains($0.key.lowercased()) || $0.key.lowercased().contains(needle)
      }) {
        return partial.value
      }
      return []
    }
  }

  static func gramsPerMilliliter(for name: String) -> Double? {
    let n = PantryStore.normalize(name)
    var best: (len: Int, density: Double)?
    for row in file.densities {
      for key in row.keys {
        guard DensityTable.keyMatches(name: n, key: key) else { continue }
        if best == nil || key.count > best!.len {
          best = (key.count, row.g_ml)
        }
      }
    }
    return best?.density
  }

  private static func load() -> ScanLexiconFile {
    let bundle = Bundle(for: PantryModel.self)
    guard let url = bundle.url(forResource: "ScanLexicon", withExtension: "json"),
      let data = try? Data(contentsOf: url),
      let file = try? JSONDecoder().decode(ScanLexiconFile.self, from: data)
    else {
      return ScanLexiconFile(source: "missing", brands: [], skip: [], stores: [:], densities: [])
    }
    return file
  }
}

struct ParsedLabel: Equatable, Sendable {
  var brand: String
  var product: String
  var identityConfidence: Double
}

enum LabelText {
  private static let extraSkip = [
    "serving size",
    "total fat",
    "total carb",
    "trans fat",
    "manufactured",
    "keep refrigerated",
    "keep frozen",
    "best if used",
    "smartlabel",
    "scan for",
    "contains",
    "allergen",
    "produced for",
    "packed by",
    "www",
  ]

  /// Skip phrases padded once, so `isJunk` is a handful of substring checks.
  private static let skipNeedles: [String] = {
    let lexicon = ScanLexicon.skip.map { " " + $0.lowercased() + " " }
    return lexicon + extraSkip.map { " " + $0 + " " }
  }()

  private static let unitWords: Set<String> = [
    "fl", "floz", "oz", "ml", "l", "g", "kg", "lb", "lbs", "ct", "count", "pack", "pk", "net", "wt",
  ]

  private static let foldCache = ScanMemo<String, String>(limit: 1024)
  private static let junkCache = ScanMemo<String, Bool>(limit: 1024)
  private static let stapleCache = ScanMemo<String, Bool>(limit: 512)
  private static let shapeCache = ScanMemo<ShapeKey, LabelShape?>(limit: 512)
  private static let catalogCache = ScanMemo<String, [BrandEntry]>(limit: 32)

  /// A brand with its OCR variants pre-tokenized, so matching a label is a few
  /// array compares instead of a fresh `NSRegularExpression` per brand.
  private struct BrandEntry: Sendable {
    var raw: String
    var variants: [[String]]
  }

  private struct ShapeKey: Hashable, Sendable {
    var ocr: String
    var store: String
  }

  private struct LabelShape: Sendable {
    var brand: String
    var product: String
    var brandMatched: Bool
    var knownFood: Bool
  }

  static func folded(_ text: String) -> String {
    foldCache.value(text) { raw in
      var out = ""
      out.reserveCapacity(raw.count)
      var pendingSpace = false
      for scalar in raw.lowercased().unicodeScalars {
        let keep =
          (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
        if keep {
          if pendingSpace, !out.isEmpty { out.append(" ") }
          pendingSpace = false
          out.unicodeScalars.append(scalar)
        } else {
          pendingSpace = true
        }
      }
      return out
    }
  }

  /// Whether a read line is not worth treating as a product name.
  ///
  /// The letter and digit counts run over the **raw** text, not over `folded`.
  /// `folded` keeps only ASCII `a-z0-9`, which is right for the substring
  /// matching it exists for and wrong as a census of what was written: a label
  /// reading "ЯЖЕНКА", "牛乳" or "ΓΆΛΑ" folds to the empty string, and the
  /// old `guard !folded.isEmpty else { return true }` then rejected it as
  /// junk. Every non-Latin label on the shelf was silently discarded — on a
  /// pipeline that deliberately runs Vision in the device's own languages, and
  /// says so.
  ///
  /// `folded` is still what the needle and volume-line checks see, because
  /// those are ASCII substring tests. When it comes back empty they are simply
  /// skipped rather than treated as a verdict.
  static func isJunk(_ text: String) -> Bool {
    junkCache.value(text) { raw in
      let folded = folded(raw)
      if !folded.isEmpty {
        let padded = " " + folded + " "
        if skipNeedles.contains(where: { padded.contains($0) }) { return true }
        if isVolumeLine(folded) { return true }
      }
      var letters = 0
      var digits = 0
      for character in raw {
        if character.isLetter { letters += 1 } else if character.isNumber { digits += 1 }
      }
      if letters < 3 { return true }
      if digits >= 6, digits > letters { return true }
      return false
    }
  }

  /// Size lines like "16.9 FL OZ" or "NET WT 500 G" with no product words.
  static func isVolumeLine(_ text: String) -> Bool {
    let base = folded(text)
    guard !base.isEmpty else { return false }
    // Digits split tokens, matching the old `\d+` strip, then unit words go.
    var kept: [String] = []
    var current = ""
    var length = 0
    func flush() {
      guard !current.isEmpty else { return }
      if !unitWords.contains(current) {
        kept.append(current)
        length += current.count + (kept.count > 1 ? 1 : 0)
      }
      current = ""
    }
    for character in base {
      if character == " " || character.isNumber {
        flush()
      } else {
        current.append(character)
      }
    }
    flush()
    return kept.isEmpty || length < 3
  }

  static func parse(ocr: String, ocrConfidence: Double, store: String) -> ParsedLabel? {
    guard let shape = shape(ocr: ocr, store: store) else { return nil }
    return ParsedLabel(
      brand: shape.brand,
      product: shape.product,
      identityConfidence: identityScore(
        brandMatched: shape.brandMatched,
        knownFood: shape.knownFood,
        ocrConfidence: ocrConfidence
      )
    )
  }

  /// Everything about a label that does not depend on this frame's OCR
  /// confidence, cached so repeat reads of the same jar are free.
  private static func shape(ocr: String, store: String) -> LabelShape? {
    shapeCache.value(ShapeKey(ocr: ocr, store: store)) { key in
      let cleaned = collapseWhitespace(key.ocr)
      guard !cleaned.isEmpty, !isJunk(cleaned) else { return nil }
      let lower = cleaned.lowercased()
      let labelVariants = tokenVariants(lower)
      let brandHit = catalog(for: key.store).first { entry in
        entry.variants.contains { contains(labelVariants, brand: $0) }
      }
      let brand = brandHit.map { pretty($0.raw) } ?? ""
      var product = cleaned
      var stripped = ""
      if let brandHit {
        stripped = stripBrand(from: cleaned, brand: brandHit.raw)
        product = stripped
      }
      if product.isEmpty { product = cleaned }
      let brandOnly =
        !brand.isEmpty
        && (stripped.isEmpty || PantryStore.normalize(product) == PantryStore.normalize(brand))
      return LabelShape(
        brand: brand,
        product: product,
        brandMatched: !brand.isEmpty && !brandOnly,
        knownFood: looksLikeKnownFood(product)
      )
    }
  }

  /// Known brand token plus a readable OCR line is enough to pass the 99% identity gate.
  static func identityScore(
    brandMatched: Bool,
    knownFood: Bool = false,
    ocrConfidence: Double
  ) -> Double {
    if brandMatched, ocrConfidence >= 0.5 {
      return max(ocrConfidence, ConfidenceGate.required)
    }
    if knownFood, ocrConfidence >= 0.55 {
      return ConfidenceGate.required
    }
    return ocrConfidence
  }

  static func pickBestOCR(_ candidates: [(text: String, confidence: Double)]) -> (text: String, confidence: Double)? {
    let cleaned = candidates.compactMap { item -> (text: String, confidence: Double)? in
      let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard text.count >= 2, text.contains(where: \.isLetter), !isJunk(text) else { return nil }
      return (text, item.confidence)
    }
    guard !cleaned.isEmpty else { return nil }
    let branded = cleaned.filter { item in
      guard let shape = shape(ocr: item.text, store: "") else { return false }
      return shape.brandMatched || shape.knownFood
    }
    if let best = branded.max(by: { $0.confidence < $1.confidence }) {
      return best
    }
    return cleaned.max(by: { $0.confidence < $1.confidence })
  }

  /// Brand + product for catalog search, so OCR digit swaps do not go on the wire.
  static func catalogQuery(parsed: ParsedLabel?, ocr: String) -> String {
    if let parsed {
      let named = [parsed.brand, parsed.product].filter { !$0.isEmpty }.joined(separator: " ")
      if named.count >= 3 { return named }
    }
    return ScanClustering.usableIdentityText(ocr)
  }

  /// Does this line carry a brand from the bundled scan lexicon?
  static func hasKnownBrand(_ text: String) -> Bool {
    let variants = tokenVariants(text.lowercased())
    return catalog(for: "").contains { entry in
      entry.variants.contains { contains(variants, brand: $0) }
    }
  }

  /// Staple names from the density lexicon, so generic "olive oil" can lock
  /// without waiting on Open Food Facts.
  static func looksLikeKnownFood(_ text: String) -> Bool {
    stapleCache.value(text) { raw in
      let n = PantryStore.normalize(raw)
      guard n.count >= 4 else { return false }
      return ScanLexicon.staples.contains { DensityTable.keyMatches(name: n, key: $0) }
    }
  }

  static func matchesBrand(label: String, brand: String) -> Bool {
    let labelVariants = tokenVariants(label)
    for brandVariant in tokenVariants(brand) where contains(labelVariants, brand: brandVariant) {
      return true
    }
    return false
  }

  /// Fast OCR often swaps 0/O and 1/I/L on packaged brands.
  static func ocrVariants(_ text: String) -> [String] {
    let lower = text.lowercased()
    let asI = lower.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "i")
    let asL = lower.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l")
    let asS = lower.replacingOccurrences(of: "5", with: "s")
    var seen = Set<String>()
    return [lower, asI, asL, asS].filter { seen.insert($0).inserted }
  }

  // MARK: - Token matching

  private static func tokenVariants(_ text: String) -> [[String]] {
    ocrVariants(text).map(tokens(of:))
  }

  private static func tokens(of text: String) -> [String] {
    text.split(whereSeparator: \.isWhitespace).map(String.init)
  }

  /// True when any label variant carries `brand` as a whole run of tokens —
  /// the token-array equivalent of the old `(^| )brand($| )` regex.
  private static func contains(_ labelVariants: [[String]], brand: [String]) -> Bool {
    guard !brand.isEmpty else { return false }
    for label in labelVariants {
      guard label.count >= brand.count else { continue }
      if brand.count == 1 {
        if label.contains(brand[0]) { return true }
        continue
      }
      for start in 0...(label.count - brand.count) {
        var matched = true
        for offset in 0..<brand.count where label[start + offset] != brand[offset] {
          matched = false
          break
        }
        if matched { return true }
      }
    }
    return false
  }

  private static func firstRun(of needle: [String], in haystack: [String]) -> Int? {
    guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
    for start in 0...(haystack.count - needle.count) {
      var matched = true
      for offset in 0..<needle.count where haystack[start + offset] != needle[offset] {
        matched = false
        break
      }
      if matched { return start }
    }
    return nil
  }

  private static func catalog(for store: String) -> [BrandEntry] {
    catalogCache.value(store) { store in
      let names = (ScanLexicon.brands + ScanLexicon.privateLabels(for: store))
        .filter { $0.count >= 3 }
        .sorted { $0.count > $1.count }
      var seen = Set<String>()
      return names.compactMap { name in
        guard seen.insert(name).inserted else { return nil }
        return BrandEntry(raw: name, variants: tokenVariants(name))
      }
    }
  }

  private static func collapseWhitespace(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func stripBrand(from text: String, brand: String) -> String {
    for textVariant in ocrVariants(text) {
      let words = tokens(of: textVariant)
      for brandVariant in ocrVariants(brand) {
        let brandWords = tokens(of: brandVariant)
        guard let start = firstRun(of: brandWords, in: words) else { continue }
        var remaining = words
        remaining.removeSubrange(start..<(start + brandWords.count))
        let cleaned = remaining.joined(separator: " ")
        if cleaned != textVariant { return cleaned }
      }
    }
    return text
  }

  private static func pretty(_ raw: String) -> String {
    raw.split(separator: " ").map { part in
      part == "&" ? "&" : part.capitalized
    }.joined(separator: " ")
  }
}

enum ScanStock {
  static func match(
    ocr: String,
    parsed: ParsedLabel?,
    barcode: String?,
    in stock: [PantryItem]
  ) -> PantryItem? {
    if let barcode {
      let keys = Set(BarcodeCodec.lookupKeys(barcode))
      if let hit = stock.first(where: { item in
        guard let code = item.barcode, !code.isEmpty else { return false }
        return keys.contains(code)
          || BarcodeCodec.lookupKeys(code).contains(where: { keys.contains($0) })
      }) {
        return hit
      }
    }
    let needle = PantryStore.normalize(
      [parsed?.brand, parsed?.product, ocr].compactMap { $0?.nilIfEmpty }.joined(separator: " ")
    )
    guard needle.count >= 6 else { return nil }
    return stock.first { item in
      let name = PantryStore.normalize(item.name)
      let branded = [PantryStore.normalize(item.brand ?? ""), name]
        .filter { !$0.isEmpty }.joined(separator: " ")
      if needle == name || needle == branded { return true }
      if name.count >= 6 {
        let parts = name.split(whereSeparator: \.isWhitespace)
        if parts.count >= 2, needle.contains(name) { return true }
      }
      if branded.count >= 6, branded != name, needle.contains(branded) { return true }
      return false
    }
  }
}
