import CoreGraphics
import Foundation

/// Accumulates the lines of one receipt across many camera frames as the user
/// pans down the paper.
///
/// Pure by design — no UIKit, no Vision, nothing beyond `CGRect` — because this
/// is where every rule that decides what ends up in the pantry lives, and those
/// rules have to be testable without a camera.
struct ReceiptLineLedger {

  /// One text region Vision read on one frame. `box` is Vision-normalized
  /// (origin bottom-left, 0…1 on both axes).
  struct Observation: Equatable, Sendable {
    var text: String
    var confidence: Double
    var box: CGRect

    init(text: String, confidence: Double, box: CGRect) {
      self.text = text
      self.confidence = confidence
      self.box = box
    }
  }

  /// A line that has been read on enough frames to be trusted.
  struct Captured: Identifiable, Equatable, Sendable {
    let id: UUID
    /// The best-confidence raw reading of this line, price and all. Downstream
    /// parsing (`PantryItem.fromReceiptLine`) strips the trailing price itself.
    var text: String
    /// The normalized dedup key this line was filed under.
    var key: String
    /// Where the line sat on the frame it was *first* read. Pinned: the overlay
    /// must not wander, and a user sweeping back up must not see it re-animate.
    var box: CGRect
    var confidence: Double
    /// The frame this line was *first* seen on. Capture order follows it.
    var firstFrame: Int
  }

  /// A line read on exactly one frame, waiting for a second opinion.
  private struct Pending {
    var key: LineKey
    var variants: [(text: String, confidence: Double)]
    var box: CGRect
    var firstFrame: Int
    var lastFrame: Int
    /// Distinct frames this line has been read on.
    var frames: Int
  }

  /// How many distinct frames have to agree before a line is captured.
  ///
  /// The reason is the same one the blur gate exists for and it is the whole
  /// point of this type: a smeared frame does not fail OCR, it returns
  /// *different* text. A one-frame read is how a pantry ends up holding
  /// something nobody owns. Two frames is the cheapest evidence that the
  /// camera actually saw what it says it saw.
  static let requiredFrames = 2

  /// Hard ceiling on captured lines. A receipt is a page, not a stream; a
  /// camera left running on a countertop must not grow this without bound.
  static let maxCaptured = 400

  /// Readings kept per line while it waits, and at capture time.
  static let maxVariants = 6

  /// Same idea for the waiting room. Lines that never get a second frame — a
  /// reflection, a passing hand — would otherwise accumulate forever.
  static let maxPending = 600

  /// How far the paper has to travel past the camera, measured in frame
  /// heights, before the sweep counts as a whole receipt.
  ///
  /// A receipt held at a comfortable reading distance shows a dozen or so lines
  /// at a time, and a grocery shop runs to two or three of those screenfuls.
  /// The number is a target for a progress bar, not a measurement of the paper
  /// — nothing on a hand-held camera can know how long the receipt is — so it
  /// is deliberately on the short side: reaching 100% and continuing to capture
  /// reads better than a bar that never fills.
  static let sweepTarget = 2.5

  /// Distinct lines that have to be recognised across two accurate passes
  /// before the shift between them is believed. One line in common could be a
  /// coincidence of two different lines normalizing alike; two is a pan.
  private static let minTrackedLines = 2

  private(set) var captured: [Captured] = []
  private var capturedFolded: Set<String> = []
  /// The key of every captured line, in the same order as `captured`. Held
  /// alongside rather than recomputed: the near-miss scan runs against all of
  /// them for every unrecognised reading on every accurate frame.
  private var capturedKeys: [LineKey] = []
  private var pending: [String: Pending] = [:]
  /// Merged bands of *receipt* that have yielded readable text, in frame
  /// heights, relative to wherever the first frame happened to be pointing.
  private var spans: [(low: Double, high: Double)] = []
  /// Where the current frame sits along the receipt, in frame heights,
  /// accumulated from how far the lines already seen have moved between passes.
  private var origin = 0.0
  /// Mid-height of every line read on the previous pass, by folded key. The
  /// only way to tell "the camera moved" from "the paper says something new".
  private var lastPositions: [String: Double] = [:]
  /// This ledger's ceiling on captured lines. Injectable so the cap itself can
  /// be exercised without feeding four hundred lines through a test.
  private let capacity: Int

  init(capacity: Int = ReceiptLineLedger.maxCaptured) {
    self.capacity = max(1, capacity)
  }

  /// How much *receipt* has passed through the frame, in frame heights.
  ///
  /// Receipt-relative, not frame-relative, and that distinction is the whole
  /// value of the number. A frame-band union saturates on the first look — a
  /// receipt filling the viewfinder covers the whole frame immediately — and
  /// then never moves however far the user pans, which is the opposite of the
  /// feedback a sweep needs. Bands are merged rather than summed, so panning
  /// back over ground already covered adds nothing.
  var sweptExtent: Double {
    spans.reduce(0.0) { $0 + ($1.high - $1.low) }
  }

  /// `sweptExtent` as a 0…1 progress signal for the coverage bar.
  var coverage: Double {
    min(1, max(0, sweptExtent / Self.sweepTarget))
  }

  /// Captured lines in the order they were first seen, which for a receipt read
  /// top to bottom is the order they are printed on the paper.
  var capturedTexts: [String] { captured.map(\.text) }

  /// Whether a reading is already captured. The live overlay asks per frame, so
  /// it can colour a line the camera is looking at right now without disturbing
  /// the pinned box the ledger recorded when it was first trusted.
  ///
  /// Deliberately looser than the rule that decides what gets captured: the
  /// caller feeds this the *fast* pass, whose characters are garbled, against
  /// keys built from the *accurate* pass. Insisting on capture-grade agreement
  /// here means a captured line keeps rendering as "not captured yet" for the
  /// rest of the scan, which is exactly the signal the overlay exists to give.
  /// The cost of being wrong is one box shown green a moment early; the cost of
  /// being strict is the feature not working.
  func holds(_ raw: String) -> Bool {
    let key = LineKey(raw)
    guard !key.isEmpty else { return false }
    if capturedFolded.contains(key.folded) { return true }
    return capturedKeys.contains { Self.looksLikeSameLine(key, $0) }
  }

  // MARK: - Ingest

  /// Folds one frame's readings in and returns the lines this frame promoted
  /// from "seen once" to captured — the newly-green boxes, for feedback.
  @discardableResult
  mutating func observe(_ observations: [Observation], at frameIndex: Int) -> [Captured] {
    // Vision hands back regions in no order that means anything. Sorting the
    // frame top-to-bottom before ingesting is what makes `captured` read like
    // the paper when several lines are promoted on the same frame.
    let ordered = observations.sorted { $0.box.maxY > $1.box.maxY }
    // Normalized once per reading and reused: the movement tracker, the
    // coverage band and the dedup all want the same key, and `key(for:)` is the
    // most expensive thing in this type.
    let read = ordered.map { observation -> (observation: Observation, key: LineKey) in
      let raw = observation.text.trimmingCharacters(in: .whitespacesAndNewlines)
      return (Observation(text: raw, confidence: observation.confidence, box: observation.box),
        LineKey(raw))
    }
    trackPaperMovement(in: read)
    // The band of paper this frame read, top to bottom. One band per frame and
    // not one per line: the paper between two printed lines was in front of the
    // camera and has been swept, and counting only the ink would have the bar
    // creep at a fraction of the speed the receipt is actually moving. Anything
    // legible counts, including the totals block — the bar answers "have I
    // swept the paper", not "how much of it is food".
    noteSweep(across: read.filter { !$0.observation.text.isEmpty }.map(\.observation.box))
    var promoted: [Captured] = []

    for (observation, key) in read {
      // A line that normalizes to nothing — a bare price, a rule of dashes — is
      // not a line worth remembering, though it did count towards the sweep.
      guard !observation.text.isEmpty, !key.isEmpty else { continue }
      let raw = observation.text

      // Already captured: pinned, and deliberately not updated. Re-reading a
      // line thirty more times must not move its box or rewrite its text.
      if capturedFolded.contains(key.folded) { continue }
      if capturedKeys.contains(where: { Self.sameLine(key, $0) }) { continue }

      let slot = pendingSlot(for: key)
      if var entry = pending[slot] {
        entry.variants.append((raw, observation.confidence))
        // A line stays in view for dozens of frames. Keeping every reading
        // would grow without bound and make the pick at capture time cost more
        // than the OCR did; the best few are all `bestText` can use anyway.
        if entry.variants.count > Self.maxVariants {
          entry.variants.sort { $0.confidence > $1.confidence }
          entry.variants.removeLast(entry.variants.count - Self.maxVariants)
        }
        // Distinct *frames*, not distinct readings: one frame that happens to
        // hand back the same line twice is one opinion, not two.
        if frameIndex != entry.lastFrame {
          entry.frames += 1
          entry.lastFrame = frameIndex
        }
        if entry.frames >= Self.requiredFrames, captured.count < capacity {
          pending.removeValue(forKey: slot)
          let line = Self.capture(entry)
          insert(line, key: entry.key)
          promoted.append(line)
        } else {
          pending[slot] = entry
        }
        continue
      }

      guard captured.count < capacity else { continue }
      pending[key.folded] = Pending(
        key: key,
        variants: [(raw, observation.confidence)],
        box: observation.box,
        firstFrame: frameIndex,
        lastFrame: frameIndex,
        frames: 1
      )
      prunePendingIfNeeded()
    }
    return promoted
  }

  /// Files a promoted line where the paper says it belongs.
  ///
  /// Not an append: a line is captured when its *second* look arrives, and
  /// those do not arrive in printed order. A line clipped at the frame edge on
  /// one accurate pass gets its second read after a line printed below it, and
  /// appending would put it below on the review sheet — reversed relative to
  /// the paper, which is the one ordering the sheet promises.
  private mutating func insert(_ line: Captured, key: LineKey) {
    var low = 0
    var high = captured.count
    while low < high {
      let mid = (low + high) / 2
      if Self.printedBefore(captured[mid], line) { low = mid + 1 } else { high = mid }
    }
    captured.insert(line, at: low)
    capturedKeys.insert(key, at: low)
    capturedFolded.insert(key.folded)
  }

  /// Printed order: first sighting, then down the frame that sighting was on.
  static func printedBefore(_ a: Captured, _ b: Captured) -> Bool {
    if a.firstFrame != b.firstFrame { return a.firstFrame < b.firstFrame }
    return a.box.maxY > b.box.maxY
  }

  private static func capture(_ entry: Pending) -> Captured {
    let best = bestText(of: entry.variants)
    return Captured(
      id: UUID(),
      text: best.text,
      key: entry.key.text,
      box: entry.box,
      confidence: best.confidence,
      firstFrame: entry.firstFrame
    )
  }

  /// Picks the reading to keep out of everything seen for one line.
  ///
  /// `OnDeviceIdentity.pickBestOCR` knows which of several candidate strings
  /// looks most like a real product, so it goes first — but it refuses junk,
  /// and on a receipt the "junk" is the date line, the store phone number and
  /// the totals block, all of which this ledger has to keep. So the fallback is
  /// plain highest-confidence rather than nothing.
  static func bestText(of variants: [(text: String, confidence: Double)])
    -> (text: String, confidence: Double)
  {
    if let best = OnDeviceIdentity.pickBestOCR(variants) { return best }
    return variants.max(by: { $0.confidence < $1.confidence }) ?? ("", 0)
  }

  /// Drops the least recently seen waiting entries. Ordered by `lastFrame` so a
  /// line the camera is still looking at survives a line it passed long ago.
  private mutating func prunePendingIfNeeded() {
    guard pending.count > Self.maxPending else { return }
    let doomed = pending
      .sorted { $0.value.lastFrame < $1.value.lastFrame }
      .prefix(pending.count - Self.maxPending)
      .map(\.key)
    for key in doomed { pending.removeValue(forKey: key) }
  }

  /// The pending slot this reading belongs in: the exact folded key when one
  /// exists, otherwise a near-miss already waiting, otherwise itself.
  private func pendingSlot(for key: LineKey) -> String {
    if pending[key.folded] != nil { return key.folded }
    for (slot, entry) in pending where Self.sameLine(key, entry.key) { return slot }
    return key.folded
  }

  // MARK: - Where the paper is

  /// Updates `origin` from how far the lines this pass shares with the last one
  /// have moved through the frame.
  ///
  /// The median, not the mean: one line that normalizes the same as an
  /// unrelated line somewhere else on the paper would drag an average across
  /// the whole receipt. When nothing is recognised — a pan so fast that the
  /// frame turned over completely — the offset simply does not advance, and
  /// coverage under-reports rather than inventing travel that may not have
  /// happened.
  private mutating func trackPaperMovement(in read: [(observation: Observation, key: LineKey)]) {
    var positions: [String: Double] = [:]
    var shifts: [Double] = []
    for (observation, key) in read {
      guard !key.isEmpty else { continue }
      let y = Double(observation.box.midY)
      guard positions[key.folded] == nil else { continue }
      positions[key.folded] = y
      if let previous = lastPositions[key.folded] { shifts.append(y - previous) }
    }
    if shifts.count >= Self.minTrackedLines {
      shifts.sort()
      let middle = shifts.count / 2
      let median =
        shifts.count.isMultiple(of: 2)
        ? (shifts[middle - 1] + shifts[middle]) / 2
        : shifts[middle]
      origin += median
    }
    lastPositions = positions
  }

  private mutating func noteSweep(across boxes: [CGRect]) {
    guard let lowest = boxes.map(\.minY).min(), let highest = boxes.map(\.maxY).max() else {
      return
    }
    let low = Double(min(1, max(0, lowest))) - origin
    let high = Double(min(1, max(0, highest))) - origin
    guard high > low else { return }
    var merged = (low: low, high: high)
    var kept: [(low: Double, high: Double)] = []
    for span in spans {
      // Touching counts as overlapping: two bands that meet exactly are one
      // band, and leaving a zero-width seam between them would be noise.
      if span.low > merged.high || span.high < merged.low {
        kept.append(span)
      } else {
        merged.low = min(merged.low, span.low)
        merged.high = max(merged.high, span.high)
      }
    }
    kept.append(merged)
    spans = kept.sorted { $0.low < $1.low }
  }

  // MARK: - Normalization

  private static let currency = CharacterSet(charactersIn: "$£€¥₹")
  /// Punctuation a till prints after a size: "26 OZ.", "2 L,", "500G:".
  private static let sizePunctuation = CharacterSet(charactersIn: ".,:*-")

  /// The dedup key for a receipt line: lowercased, currency stripped, trailing
  /// price and unit trailers dropped, punctuation removed, whitespace collapsed.
  ///
  /// The trailing price has to go. The same line read on two frames often
  /// disagrees about the price (the digits are the smallest print on the page),
  /// and "WHOLE MILK 3.49" and "WHOLE MILK 349" are one purchase, not two.
  static func key(for raw: String) -> String {
    var text = raw.lowercased()
    text.removeAll { $0.unicodeScalars.allSatisfy(currency.contains) }
    var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
    while let last = tokens.last {
      // A size is not a trailer. "COKE 2 L" and "COKE 1 L" are two products and
      // the number in front of the unit is the only thing saying so, so the
      // pair is folded into one token that stays in the key rather than being
      // eaten a token at a time. Stopping here matters as much as keeping it:
      // the loop used to strip the unit, then read the quantity as a bare price
      // and strip that too, leaving both bottles keyed as plain "coke" and the
      // second one discarded as a duplicate of the first.
      // Trimmed the same way the other trailer tests trim. Thermal receipts
      // print "26 OZ." and "2 L," as often as they print them bare, and an
      // untrimmed match missed every punctuated one — which dropped it through
      // to `isTrailer`, ate the unit and then the size, and keyed both pack
      // sizes as plain "campbell soup" so the second was discarded as a
      // duplicate of the first.
      let unit = last.trimmingCharacters(in: sizePunctuation)
      if trailerUnits.contains(unit), tokens.count >= 2,
        let size = bareNumber(tokens[tokens.count - 2])
      {
        tokens.removeLast(2)
        tokens.append(size + unit)
        break
      }
      if isTrailer(last) {
        tokens.removeLast()
        continue
      }
      // A lone tax-class letter is a trailer only when it is sitting on a price
      // ("0.99 F"). On its own it is part of the name, and stripping it blindly
      // would fold "MILK VIT D" and "MILK VIT A" into one line.
      if last.count == 1, let flag = last.first, taxFlags.contains(flag),
        tokens.count >= 2, isPrice(tokens[tokens.count - 2])
      {
        tokens.removeLast()
        continue
      }
      break
    }
    let cleaned = tokens.joined(separator: " ").map { character -> Character in
      // Percent survives: "milk 2%" and "milk 1%" are different products and
      // the digit is the only thing telling them apart.
      if character.isLetter || character.isNumber || character == "%" { return character }
      return " "
    }
    return String(cleaned).split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// Trailing tokens that are price, quantity or tax-class marks rather than
  /// part of the item's name.
  private static func isTrailer(_ token: String) -> Bool {
    let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,:*-"))
    if trimmed.isEmpty { return true }
    if trimmed == "@" || trimmed == "x" { return true }
    if isPrice(trimmed) { return true }
    return trailerUnits.contains(trimmed)
  }

  /// "3.49", "3,49", and the single tax-class letter grocers print onto the end
  /// of one ("3.49F", "1.99N", "2.00T").
  private static func isPrice(_ token: String) -> Bool {
    var digits = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,:*-"))
    if digits.count > 1, let last = digits.last, last.isLetter, taxFlags.contains(last) {
      digits.removeLast()
    }
    let body = digits.replacingOccurrences(of: ",", with: ".")
    guard !body.isEmpty, body.contains(where: \.isNumber) else { return false }
    return body.allSatisfy { $0.isNumber || $0 == "." }
  }

  /// The digits of a token that is nothing but a number, so "2" and "2." and
  /// "0.75" all fold to a form two frames can agree on.
  private static func bareNumber(_ token: String) -> String? {
    let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,:*-"))
    guard !trimmed.isEmpty, trimmed.contains(where: \.isNumber),
      trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," })
    else { return nil }
    return String(trimmed.filter(\.isNumber))
  }

  private static let taxFlags: Set<Character> = ["f", "n", "t", "b", "a", "x"]
  private static let trailerUnits: Set<String> = [
    "ct", "ea", "pk", "pcs", "pc", "lb", "lbs", "oz", "kg", "g", "ml", "l", "gal", "qt", "pt",
  ]

  /// Folds the character pairs fast OCR trades for each other, so `WH0LE MILK`
  /// and `WHOLE MILK` land in the same slot. Same swaps
  /// `OnDeviceIdentity.ocrVariants` uses for brand matching, applied one way so
  /// the result is a single canonical string rather than a set of guesses.
  static func folded(_ key: String) -> String {
    var out = ""
    out.reserveCapacity(key.count)
    for character in key {
      switch character {
      case "0": out.append("o")
      case "1": out.append("l")
      case "5": out.append("s")
      case "8": out.append("b")
      default: out.append(character)
      }
    }
    return out
  }

  /// A normalized line with the derived forms the comparison needs, computed
  /// once. `observe` compares every unrecognised reading against every waiting
  /// and captured line, so recomputing these per comparison is measurable.
  struct LineKey: Equatable {
    /// The normalized key: what the line says, price and punctuation gone.
    let text: String
    /// `text` with the characters fast OCR trades folded together.
    let folded: String
    /// The digits that survived normalization — the guard against collapsing
    /// two products that differ only by a number.
    let digits: String
    /// `folded` with everything but letters removed: the shape of the words,
    /// for the overlay's tolerant comparison against garbled fast-pass text.
    let letters: String
    let length: Int

    init(_ raw: String) {
      let key = ReceiptLineLedger.key(for: raw)
      text = key
      let fold = ReceiptLineLedger.folded(key)
      folded = fold
      digits = String(key.filter(\.isNumber))
      letters = String(fold.filter(\.isLetter))
      length = key.count
    }

    var isEmpty: Bool { text.isEmpty }
  }

  /// Whether two normalized readings are the same physical line.
  ///
  /// Exact agreement on the folded key first. Beyond that the tolerance is
  /// deliberately narrow, because on a receipt almost every one-character
  /// difference is a real one: "BUTTER" and "BATTER", "MILK VIT D" and
  /// "MILK VIT A", "MILK 1%" and "MILK 2%" are all a single edit apart and all
  /// separate purchases. A blanket Levenshtein-1 over the whole line silently
  /// drops one of each pair, and a dropped line is a purchase that never
  /// reaches the pantry — where a missed merge only ever costs a duplicate row
  /// the user can untick. So a fuzzy match needs all of:
  ///
  /// * identical surviving digits — the quantity and strength discriminators;
  /// * the same length, with exactly one differing character, and that pair has
  ///   to be one OCR is known to trade (`c`/`e`, `n`/`h`, …) rather than any
  ///   two letters that happen to differ;
  /// * or the difference is a single space, which is Vision splitting or
  ///   joining two words rather than reading a different one.
  static func sameLine(_ a: LineKey, _ b: LineKey) -> Bool {
    if a.folded == b.folded { return true }
    // Cheapest rejections first: this runs tens of thousands of times a second
    // on a long receipt.
    guard a.length >= 6, b.length >= 6, abs(a.length - b.length) <= 1 else { return false }
    guard a.digits == b.digits else { return false }
    if a.length != b.length {
      return a.folded.filter { $0 != " " } == b.folded.filter { $0 != " " }
    }
    guard let difference = loneDifference(a.folded, b.folded) else { return false }
    return isConfusable(difference.0, difference.1)
  }

  /// The one position two equal-length readings disagree on, or nil when they
  /// disagree in more than one place.
  private static func loneDifference(_ a: String, _ b: String) -> (Character, Character)? {
    var found: (Character, Character)?
    var left = a.startIndex
    var right = b.startIndex
    while left < a.endIndex, right < b.endIndex {
      if a[left] != b[right] {
        if found != nil { return nil }
        found = (a[left], b[right])
      }
      left = a.index(after: left)
      right = b.index(after: right)
    }
    return found
  }

  /// Character pairs OCR genuinely trades, after `folded` has already dealt
  /// with the digit-for-letter swaps. Anything outside this set is treated as
  /// two different words, because on a receipt that is what it usually is.
  private static let confusables: Set<String> = [
    "ce", "co", "eo", "oq", "il", "ij", "it", "lt",
    "hn", "nr", "mn", "bh", "ft", "gq", "sz", "uv", "vy",
  ]

  private static func isConfusable(_ a: Character, _ b: Character) -> Bool {
    guard a.isLetter, b.isLetter else { return false }
    return confusables.contains(a < b ? String([a, b]) : String([b, a]))
  }

  /// The overlay's comparison: does this reading *look like* a line already
  /// captured, allowing for the fast pass mangling characters wholesale.
  ///
  /// Digits are dropped rather than compared, because they are what fast OCR
  /// gets wrong most (`2%` read as `27`, `12OZ` as `12OL`) and a receipt is
  /// mostly digits. The tolerance scales with length so a long line can be
  /// wrong in more than one place and still be recognised, while a short one
  /// cannot. Only ever used to colour a box.
  static func looksLikeSameLine(_ a: LineKey, _ b: LineKey) -> Bool {
    if sameLine(a, b) { return true }
    guard a.letters.count >= 6, b.letters.count >= 6 else { return false }
    let tolerance = max(1, min(a.letters.count, b.letters.count) / 6)
    guard abs(a.letters.count - b.letters.count) <= tolerance else { return false }
    return FuzzyMatch.levenshtein(a.letters, b.letters) <= tolerance
  }
}
