import Foundation

/// Approximate densities (g/ml) for converting recipe measures into grams.
enum DensityTable {
  /// One answer per name, worked out once.
  ///
  /// The walk below is forty `keyMatches`, and nearly all of each one is spent
  /// inside `PantryStore.ingredientMatches` — about a tenth of a millisecond a
  /// call, because it re-asks which synonym group the same name belongs to for
  /// every key. The recipe screen wants a density per ingredient from inside
  /// `body`, so a fifteen-ingredient recipe was paying tens of milliseconds of
  /// main-actor work on every stepper tick. The answer depends on nothing but
  /// the name: the tables here and the scan lexicon behind them are all `let`.
  // NSCache is documented thread-safe; `nonisolated(unsafe)` only acknowledges
  // that Sendable checking cannot see it. The scan pipeline asks for densities
  // off the main actor.
  private nonisolated(unsafe) static let densityCache: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 4096
    return cache
  }()

  static func gramsPerMilliliter(for name: String) -> Double {
    // Keyed on the normalised name, not the raw one. Every path below already
    // normalises before it decides anything, so "Flour", "flour", "FLOUR" and
    // " flour " are one answer — but four cache entries when the raw string is
    // the key, each paying the forty-`keyMatches` walk this cache exists to
    // avoid, and each crowding a live entry out of the 4096. Scan and OCR feed
    // this exactly the inconsistently-cased label text that multiplies.
    // `GroceryAisle.classify` lowercases before building its key for the same
    // reason.
    let key = PantryStore.normalize(name) as NSString
    if let hit = densityCache.object(forKey: key) { return hit.doubleValue }
    let density = computeGramsPerMilliliter(for: name)
    densityCache.setObject(NSNumber(value: density), forKey: key)
    return density
  }

  private static func computeGramsPerMilliliter(for name: String) -> Double {
    if let fromLexicon = ScanLexicon.gramsPerMilliliter(for: name) {
      return fromLexicon
    }
    let n = PantryStore.normalize(name)
    let table: [(keys: [String], density: Double)] = [
      (["olive oil", "vegetable oil", "oil"], 0.91),
      (["butter", "ghee"], 0.91),
      (["milk"], 1.03),
      (["cream"], 0.994),
      (["yogurt", "yoghurt"], 1.06),
      (["honey", "molasses"], 1.42),
      (["maple syrup", "syrup"], 1.32),
      (["flour"], 0.53),
      (["brown sugar"], 0.80),
      (["sugar"], 0.85),
      (["rice"], 0.75),
      (["oat", "oats"], 0.41),
      (["salt"], 1.20),
      (["water", "stock", "broth", "juice"], 1.0),
      (["vinegar"], 1.01),
      (["wine"], 0.99),
      (["tomato"], 0.96),
      (["cheese"], 0.96),
      (["egg"], 1.03),
    ]
    var best: (len: Int, density: Double)?
    for row in table {
      for key in row.keys where keyMatches(name: n, key: key) {
        if best == nil || key.count > best!.len {
          best = (key.count, row.density)
        }
      }
    }
    return best?.density ?? 1.0
  }

  /// Token match so "flour" does not steal cauliflower, and "oil" does not steal foil.
  ///
  /// The boundary test is written out rather than left to
  /// `range(of:options:.regularExpression)`, which compiles a fresh
  /// `NSRegularExpression` on every call. The recipe screen reaches this about
  /// ninety times per ingredient, inside `body`, so one stepper tick on a
  /// fifteen-ingredient recipe spent a tenth of a second on the main actor
  /// building the same few patterns over and over. Same rule and the same
  /// answers: the key has to sit in `name` with a space or an end either side.
  static func keyMatches(name: String, key: String) -> Bool {
    if name == key { return true }
    if PantryStore.ingredientMatches(pantryItem: name, recipeItem: key) { return true }
    return containsWholeWord(name, key)
  }

  private static func containsWholeWord(_ name: String, _ key: String) -> Bool {
    guard !key.isEmpty, name.count > key.count else { return false }
    var from = name.startIndex
    while from < name.endIndex, let found = name.range(of: key, range: from..<name.endIndex) {
      let startsWord =
        found.lowerBound == name.startIndex
        || name[name.index(before: found.lowerBound)] == " "
      let endsWord = found.upperBound == name.endIndex || name[found.upperBound] == " "
      if startsWord, endsWord { return true }
      from = name.index(after: found.lowerBound)
    }
    return false
  }
}

enum IngredientMeasure {
  struct GramsLine: Identifiable {
    let id = UUID()
    let name: String
    let original: String
    let grams: Double?
  }

  /// An amount as a person writes it: "3", not "3.0"; "2.5", not "2".
  ///
  /// The one shared spelling of a rule that was written out five times, each
  /// copy built on `Int(x)` — a *trapping* conversion that kills the process
  /// on a `Double` past `Int.max` or an infinity rather than printing
  /// something wrong. Three of those copies (`scaled`, `GroceryListStore
  /// .combine`, `RecipeDetailView.measureText`) format a number parsed out of
  /// corpus recipe text, which is free-form and unbounded: `Double("1e400")`
  /// is `+inf`, and `inf == inf.rounded()` is true, so the integer branch is
  /// exactly the one an absurd measure takes. The other two (`Utensil
  /// .shortLabel`) are fed stepper-bounded numbers and were only ever a
  /// duplicate. This is the same trap `PantryItem.quantityLabel` was already
  /// fixed for, for the same reason; `formatted` never traps.
  ///
  /// `decimals` is how many places a non-integer keeps; the output for every
  /// amount anyone actually cooks with is unchanged.
  static func amountText(_ value: Double, decimals: Int = 1) -> String {
    guard value.isFinite else { return "—" }
    guard value == value.rounded() else {
      // Left as `String(format:)` deliberately. It rounds the *binary* value
      // half-to-even, and `FormatStyle` rounds the shortest decimal spelling
      // instead — so 0.05, whose Double is a hair above the midpoint, prints
      // as "0.1" here and "0.0" there. Only the integer branch ever trapped;
      // changing this one too would quietly move rounding as well.
      return String(format: "%.\(decimals)f", value)
    }
    // The branch that used to be `"\(Int(value))"`. There is no rounding
    // question left — the value is already integral — so this is the same
    // digits for every amount in `Int`'s range, and digits rather than a
    // crash for the ones past it. Grouping off: a quantity of flour is not a
    // financial figure, and "1,000 g" reads worse than "1000 g" on a line.
    return value.formatted(.number.precision(.fractionLength(0)).grouping(.never))
  }

  // MARK: - Parsing

  /// One measure, read apart: what it says and where each part of it sits in
  /// the original text.
  ///
  /// The ranges are the point. Rewriting a measure by rebuilding it from the
  /// pieces loses the spacing, the capitals and the trailing "(about 400 g)"
  /// the recipe wrote; replacing the number where it stands keeps all of it.
  struct Parsed {
    /// The amount the text actually writes. Nil when it writes none — "a
    /// pinch" and "to taste" both name an amount without stating one, and a
    /// number nobody wrote is not one this app may deduct from a pantry or
    /// multiply on screen without saying why.
    var amount: Double?
    /// 1 for "a" and "an". The amount a reader would infer.
    var impliedAmount: Double?
    /// The upper end of a range: "2-3 tbsp", "2 to 3 tbsp".
    var highAmount: Double?
    /// The unit, a piece word, or the food itself when it is counted out.
    var unit: String?
    /// The size the count multiplies: the "400g" of "1 x 400g can", the
    /// "14 ounce" of "1 (14 ounce) can". Two of them is 800 g, and reading
    /// the "x" or the "14" as the unit answered 240 g instead.
    var packAmount: Double?
    var packUnit: String?
    /// Where the numbers sit, low end first. A word number's span includes
    /// the article after it, so replacing "half an" with "1" gives "1 onion"
    /// rather than "1 an onion".
    var amountRanges: [Range<String.Index>] = []
    var unitRange: Range<String.Index>?
    /// Where the parse stopped looking, so a second quantity in the same
    /// line ("1 cup plus 2 tbsp") can be found after it.
    var tailIndex: String.Index?
  }

  /// The amount and unit of a measure.
  ///
  /// Kept as a tuple because half the app calls it. `amount` is still only
  /// what the text writes — see `Parsed.amount` — which is what keeps "a
  /// pinch" from being deducted from the salt.
  static func parse(_ measure: String) -> (amount: Double?, unit: String?) {
    let parsed = parseDetailed(measure)
    return (parsed.amount, parsed.unit)
  }

  /// Reads the shapes a scraped recipe actually uses.
  ///
  /// The old parser was `Double(firstToken)` with an "n/d" special case, so
  /// it read "2 cups" and nothing else. Unicode fractions ("½ cup"), closed-up
  /// mixed numbers ("1½ cups"), ranges ("2-3 tbsp"), word numbers ("one large
  /// onion"), leading articles ("a pinch") and glued units ("200g") are all
  /// ordinary corpus lines and it returned nil for every one of them — and a
  /// nil amount is a measure the portion stepper leaves alone, which is the
  /// bug the user reported as "everything does not change".
  static func parseDetailed(_ measure: String) -> Parsed {
    var result = Parsed()
    let all = tokens(measure)
    guard let first = all.first else { return result }

    var index = 1
    if let range = dashRange(first, in: measure) {
      result.amount = range.low
      result.highAmount = range.high
      result.amountRanges = [range.lowRange, range.highRange]
    } else if let number = NumberText.numericPrefix(measure[first.range]),
      number.length == measure.distance(from: first.range.lowerBound, to: first.range.upperBound)
    {
      result.amount = number.value
      result.amountRanges = [first.range]
      // "1 1/2 cups" and "2 to 3 tbsp": the rest of the number, or the rest
      // of the range, is the next token along.
      if all.indices.contains(1), isPlainInteger(first.text) {
        if let part = NumberText.value(of: all[1].text[...]), part < 1 {
          result.amount = number.value + part
          result.amountRanges = [first.range.lowerBound..<all[1].range.upperBound]
          index = 2
        } else if isRangeWord(all[1].text), all.indices.contains(2),
          let high = NumberText.value(of: all[2].text[...])
        {
          result.highAmount = high
          result.amountRanges = [first.range, all[2].range]
          index = 3
        }
      }
    } else if let number = NumberText.numericPrefix(measure[first.range]) {
      // A unit glued to its number: "200g", "5ml", "1tbsp".
      result.amount = number.value
      let split = first.range.lowerBound
      let cut = measure.index(split, offsetBy: number.length)
      // "50g/2oz" writes one amount twice inside one token. The unit is the
      // letters against the number and nothing after them: taking the rest of
      // the token made the unit "g/2oz", which came out as "100g/2ozes".
      var end = cut
      while end < first.range.upperBound, measure[end].isLetter {
        end = measure.index(after: end)
      }
      let unitEnd = end > cut ? end : first.range.upperBound
      result.amountRanges = [split..<cut]
      result.unit = String(measure[cut..<unitEnd]).lowercased()
      result.unitRange = cut..<unitEnd
    } else if let word = NumberText.words[first.text] {
      result.amount = NumberText.impliedWords.contains(first.text) ? nil : word
      result.impliedAmount = word
      result.amountRanges = [first.range]
      // "half an onion" — the article belongs to the number, not the food.
      if all.indices.contains(1), ["a", "an", "the"].contains(all[1].text) {
        result.amountRanges = [first.range.lowerBound..<all[1].range.upperBound]
        index = 2
      }
    } else {
      // No number at all. The unit is still read the way it always was, so
      // "to taste" keeps parsing as it did.
      if all.indices.contains(1) {
        result.unit = all[1].text
        result.unitRange = all[1].range
      }
      result.tailIndex = all.indices.contains(1) ? all[1].range.upperBound : first.range.upperBound
      return result
    }

    if result.unit == nil {
      index = skippingQualifiers(all, from: index)
      // "1 x 400g can", "1 (14 ounce) can", "1 400g tin": what follows the
      // count is the size of the thing, not the unit. Reading the "x" as the
      // unit is where "2 xes 400g can" came from, and reading the "14" as one
      // is why two 400 g tins of tomatoes weighed 240 g.
      if let pack = packSize(all, from: index) {
        result.packAmount = pack.amount
        result.packUnit = pack.unit
        index = skippingQualifiers(all, from: pack.next)
      }
      if all.indices.contains(index) {
        result.unit = all[index].text
        result.unitRange = all[index].range
        // "4 fl oz" is one unit written as two tokens. Splitting on whitespace
        // handed back "fl", so the `case "fl oz"` in `toGrams` — and the same
        // entry in `PantryStore.gramsPerUnit` — could never be reached, and
        // every fluid ounce in the corpus converted to nothing.
        if all[index].text == "fl", all.indices.contains(index + 1),
          all[index + 1].text.hasPrefix("oz")
        {
          result.unit = "fl oz"
          result.unitRange = all[index].range.lowerBound..<all[index + 1].range.upperBound
          index += 1
        }
        index += 1
      }
    }
    result.tailIndex = result.unitRange?.upperBound ?? result.amountRanges.last?.upperBound
    return result
  }

  private static func skippingQualifiers(_ all: [Token], from start: Int) -> Int {
    var index = start
    while all.indices.contains(index), NumberText.skippableWords.contains(all[index].text) {
      index += 1
    }
    return index
  }

  /// The size the count is multiplying, when the measure writes one out.
  ///
  /// Only a real number against a real unit counts, so "9 x 13 dish" and
  /// "1 cup plus 2 tbsp" both come back nil and are read exactly as before.
  private static func packSize(_ all: [Token], from start: Int)
    -> (amount: Double, unit: String, next: Int)?
  {
    var index = start
    if all.indices.contains(index), all[index].text == "x" || all[index].text == "×" {
      index += 1
    }
    guard all.indices.contains(index) else { return nil }
    let token = all[index].text
    // "400g": the number and its unit written as one token.
    if let number = NumberText.numericPrefix(token[...]), number.length < token.count {
      let unit = String(token.dropFirst(number.length))
      guard MeasureUnits.isUnitWord(unit) else { return nil }
      return (number.value, unit, index + 1)
    }
    // "14 ounce": the same thing written as two.
    if let value = NumberText.value(of: token[...]), all.indices.contains(index + 1),
      MeasureUnits.isUnitWord(all[index + 1].text)
    {
      return (value, all[index + 1].text, index + 2)
    }
    return nil
  }

  /// One word of a measure, and where it sits in the original.
  struct Token {
    let text: String
    let range: Range<String.Index>
  }

  static func tokens(_ measure: String) -> [Token] {
    var out: [Token] = []
    var index = measure.startIndex
    while index < measure.endIndex {
      guard !measure[index].isWhitespace else {
        index = measure.index(after: index)
        continue
      }
      var end = index
      while end < measure.endIndex, !measure[end].isWhitespace { end = measure.index(after: end) }
      var start = index
      var stop = end
      // Punctuation around a word is the recipe's, not part of the word:
      // "(1", "tbsp.", "cups,". Trimmed off the range as well as the text so
      // a rewrite puts the new number back inside the brackets.
      while start < stop, isEdgePunctuation(measure[start]) { start = measure.index(after: start) }
      while stop > start, isEdgePunctuation(measure[measure.index(before: stop)]) {
        stop = measure.index(before: stop)
      }
      if start < stop {
        out.append(Token(text: measure[start..<stop].lowercased(), range: start..<stop))
      }
      index = end
    }
    return out
  }

  private static func isEdgePunctuation(_ c: Character) -> Bool {
    ",;:!?()[]".contains(c) || c == "."
  }

  private static func isPlainInteger(_ text: String) -> Bool {
    !text.isEmpty && text.allSatisfy { $0.isNumber && $0.isASCII }
  }

  private static func isRangeWord(_ text: String) -> Bool {
    text == "to" || text == "-" || text == "–" || text == "—" || text == "or"
  }

  /// "2-3", "2–3": a range written as one token.
  ///
  /// Worked out against the original text rather than the token's lower-cased
  /// copy, so the ranges handed back are indices into the string the caller
  /// is going to rewrite.
  private static func dashRange(_ token: Token, in text: String) -> (
    low: Double, high: Double, lowRange: Range<String.Index>, highRange: Range<String.Index>
  )? {
    guard let low = NumberText.numericPrefix(text[token.range]) else { return nil }
    let afterLow = text.index(token.range.lowerBound, offsetBy: low.length)
    guard afterLow < token.range.upperBound, "-–—".contains(text[afterLow]) else { return nil }
    let highStart = text.index(after: afterLow)
    guard let high = NumberText.numericPrefix(text[highStart..<token.range.upperBound]),
      text.index(highStart, offsetBy: high.length) == token.range.upperBound
    else { return nil }
    return (
      low.value, high.value,
      token.range.lowerBound..<afterLow, highStart..<token.range.upperBound
    )
  }

  // MARK: - Scaling

  /// The measure a cook should read at this portion size.
  ///
  /// An amount the recipe did not write is left as it stands: "a pinch"
  /// doubled is still a pinch, and the alternative is inventing a number for
  /// a line that deliberately has none. `scaledMeasure` takes the other view
  /// for the recipe screen, where the stepper has to be seen to do something.
  static func scaled(_ measure: String, by factor: Double) -> String {
    scaledText(measure, by: factor, scaleImplied: false)
  }

  /// One ingredient line, scaled and converted — what the recipe screen shows.
  ///
  /// `system` decides what the second figure is spelled in. It defaults to
  /// `.asWritten`, which is the metric-underneath behaviour every caller had
  /// before the setting existed, so a caller that has no opinion keeps working.
  static func scaledMeasure(
    name: String, measure: String, by factor: Double, system: MeasureSystem = .asWritten
  ) -> ScaledMeasure {
    let display = scaledText(measure, by: factor, scaleImplied: true)
    let parsed = parseDetailed(measure)
    // The name is scaled with the measure and handed back with it. A count
    // written into the name — "2 eggs" with an empty measure column — is read
    // below to work the metric figure out, so a screen that drew the name as
    // the recipe wrote it put "2 eggs" next to the weight of four.
    //
    // Only when the measure column is empty, though. That is the one shape
    // where the name's number is an amount. Everywhere else the number names
    // the thing: "00 flour" beside "500 g" is the grade of the flour, and it
    // came back as "0 flours". The loader is what makes the empty-measure case
    // common — `scripts/load_openrecipe.py` only lifts a leading token into
    // `measure` when it is all digits, so "2½ cups flour" arrives with the
    // whole quantity still in the name.
    let measureHasAmount = parsed.amount != nil || parsed.impliedAmount != nil
    let countedName = measureHasAmount ? name : scaledName(name, by: factor)
    var amount = parsed.amount ?? parsed.impliedAmount
    var unit = parsed.unit
    var pack = packOf(parsed)
    if amount == nil {
      // The count is in the name often enough to be worth looking for:
      // "2 eggs" with an empty measure column is an ordinary corpus row.
      let fromName = parseDetailed(name)
      if let counted = fromName.amount {
        amount = counted
        unit = fromName.unit
        pack = packOf(fromName)
      }
    }
    guard let base = amount, factor.isFinite, factor > 0 else {
      return ScaledMeasure(
        display: display, name: countedName, metric: nil, grams: nil, milliliters: nil,
        isApproximate: false)
    }
    // The same rounding the display used, so the two lines cannot disagree:
    // "3 cloves" over "about 15 g", never "3 cloves" over "about 22 g".
    let scaledAmount = present(base * factor, isCount: isCountUnit(unit))
    // "2 x 400g tins" is a multiplication the recipe wrote out, so the metric
    // figure is two times four hundred grams — not four hundred, and not what
    // a tin of the stuff typically weighs.
    let convertAmount = pack.map { scaledAmount * $0.amount } ?? scaledAmount
    let convertUnit = pack?.unit ?? unit
    guard
      let metric = MeasureConversion.metric(
        name: name, amount: convertAmount, unit: convertUnit)
    else {
      return ScaledMeasure(
        display: display, name: countedName, metric: nil, grams: nil, milliliters: nil,
        isApproximate: false)
    }
    var converted = metric
    converted.display = display
    converted.name = countedName
    // A recipe that says "2-3 tbsp" is quoting a range, and the metric figure
    // is worked out off the low end so nobody over-buys. That is an
    // approximation whatever the unit says.
    if parsed.highAmount != nil, !converted.isApproximate {
      converted.isApproximate = true
      converted.metric = converted.metric.map { "about " + $0 }
    }
    // The line already reads "200 g". Printing "200 g" under it is not a
    // conversion, it is the same sentence twice. A pack size is the exception:
    // "2 x 400g" does not say 800 g anywhere, which is the figure the cook
    // wants.
    //
    // Which units count as "already said it" depends on the system, and the
    // old `isMetricUnit` test had it backwards for half of them: under
    // Imperial, a recipe written in grams is exactly the row that needs the
    // ounce figure, and suppressing it left an American cook reading grams
    // with the setting switched on.
    let saysItAlready = pack == nil && system.alreadySpeaks(unit)
    // Re-spelled before the suppression, not after: computing the imperial
    // figure and *then* blanking it is the only order that works, because
    // blanking first and re-spelling after simply puts it back — which is how
    // "2 cups" ended up with "2⅛ cups" printed underneath it.
    if system == .imperial, !saysItAlready {
      converted.metric = MeasureConversion.text(for: converted, system: .imperial)
    }
    if saysItAlready { converted.metric = nil }
    return converted
  }

  private static func packOf(_ parsed: Parsed) -> (amount: Double, unit: String)? {
    guard let amount = parsed.packAmount, let unit = parsed.packUnit else { return nil }
    return (amount, unit)
  }

  /// A name with a count in it, at this portion size: "2 eggs" -> "3 eggs".
  /// Names without one come back untouched.
  static func scaledName(_ name: String, by factor: Double) -> String {
    // "2% milk" and "70% dark chocolate" write a number that is part of what
    // the thing is, not how much of it there is, and doubling the portions
    // must not ask for 4% milk. A count is a number in front of a *word*.
    let parsed = parseDetailed(name)
    if let unit = parsed.unit, !unit.isEmpty, !unit.allSatisfy(\.isLetter) { return name }
    // A count of nothing is not a count. "00 flour" parses as an amount of
    // zero in front of a word, which is exactly the shape this scales, and it
    // came out as "0 flours" on the recipe screen.
    guard let counted = parsed.amount, counted > 0 else { return name }
    return scaledText(name, by: factor, scaleImplied: false)
  }

  /// Rewrites every amount in `text`, in place, leaving everything around
  /// them exactly as the recipe wrote it.
  private static func scaledText(_ text: String, by factor: Double, scaleImplied: Bool) -> String {
    guard factor.isFinite, factor > 0, factor != 1 else { return text }
    let parsed = parseDetailed(text)
    let base = parsed.amount ?? (scaleImplied ? parsed.impliedAmount : nil)
    guard let base else { return text }

    let isCount = isCountUnit(parsed.unit)
    var replacements: [(range: Range<String.Index>, text: String)] = []
    let low = present(base * factor, isCount: isCount)
    var last = low
    if parsed.amountRanges.count == 2, let high = parsed.highAmount {
      last = present(high * factor, isCount: isCount)
      replacements.append((parsed.amountRanges[0], NumberText.pretty(low)))
      replacements.append((parsed.amountRanges[1], NumberText.pretty(last)))
    } else if let range = parsed.amountRanges.first {
      replacements.append((range, NumberText.pretty(low)))
    }
    if let unitRange = parsed.unitRange, let unit = parsed.unit,
      inflects(unit, in: text, after: unitRange)
    {
      let agreeing = Plural.agreeing(String(text[unitRange]), with: last)
      if agreeing != String(text[unitRange]) { replacements.append((unitRange, agreeing)) }
    }
    replacements.append(contentsOf: trailingQuantities(in: text, after: parsed, by: factor))
    return splice(text, replacements)
  }

  /// Builds the rewritten string by reading the original once.
  ///
  /// Not `replaceSubrange` in a loop: mutating a `String` may move its
  /// storage, and every range here indexes the string as it was, so the
  /// second edit would be working from indices the first one may have
  /// invalidated. Reading forward and splicing never touches the source.
  static func splice(_ text: String, _ replacements: [(range: Range<String.Index>, text: String)])
    -> String
  {
    guard !replacements.isEmpty else { return text }
    var out = ""
    var cursor = text.startIndex
    for replacement in replacements.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
      guard replacement.range.lowerBound >= cursor, replacement.range.upperBound <= text.endIndex
      else { continue }
      out += text[cursor..<replacement.range.lowerBound]
      out += replacement.text
      cursor = replacement.range.upperBound
    }
    out += text[cursor...]
    return out
  }

  /// The second quantity on a line: "1 cup plus 2 tbsp", "400 g (2 cups)".
  /// Only numbers standing directly in front of a unit word are touched, for
  /// the same reason `StepTextScaler` is that careful — a number attached to
  /// nothing is as likely to be a tin size or a temperature as an amount.
  private static func trailingQuantities(
    in text: String, after parsed: Parsed, by factor: Double
  ) -> [(range: Range<String.Index>, text: String)] {
    guard let tail = parsed.tailIndex else { return [] }
    let rest = tokens(text).filter { $0.range.lowerBound >= tail }
    var out: [(range: Range<String.Index>, text: String)] = []
    var index = 0
    while index < rest.count {
      guard let value = NumberText.value(of: rest[index].text[...]) else {
        index += 1
        continue
      }
      var unitIndex = index + 1
      while unitIndex < rest.count, NumberText.skippableWords.contains(rest[unitIndex].text) {
        unitIndex += 1
      }
      guard unitIndex < rest.count, MeasureUnits.isUnitWord(rest[unitIndex].text) else {
        index += 1
        continue
      }
      let scaled = present(value * factor, isCount: isCountUnit(rest[unitIndex].text))
      out.append((rest[index].range, NumberText.pretty(scaled)))
      let agreeing = Plural.agreeing(String(text[rest[unitIndex].range]), with: scaled)
      if agreeing != String(text[rest[unitIndex].range]) {
        out.append((rest[unitIndex].range, agreeing))
      }
      index = unitIndex + 1
    }
    return out
  }

  /// Whether the parsed unit is a word this may put an "s" on.
  ///
  /// `Parsed.unit` is only ever "the first token after the number that is not
  /// a qualifier", which on a real corpus line is as often "x", "14" or
  /// "400g" as it is a unit — and pluralising those wrote "2 xes 400g can" and
  /// "2 (14s ounce) can" onto the recipe screen, the mise en place and the
  /// shared grocery list. So: it has to be a word, and it has to be either a
  /// unit this app knows or the last thing on the line. "2 garlic cloves" is
  /// the case that needs the second half — "garlic" is a word and is not the
  /// unit, and "4 garlics cloves" is worse than leaving it alone.
  private static func inflects(
    _ unit: String, in text: String, after range: Range<String.Index>
  ) -> Bool {
    guard unit.allSatisfy(\.isLetter) else { return false }
    if MeasureUnits.isUnitWord(unit) { return true }
    return tokens(text)
      .filter { $0.range.lowerBound >= range.upperBound }
      .allSatisfy { NumberText.skippableWords.contains($0.text) }
  }

  /// Things you count come out whole. "4½ cloves of garlic" is not an
  /// instruction anyone can follow, but "½ an onion" is, so the rounding only
  /// applies once there is more than one of the thing.
  static func present(_ value: Double, isCount: Bool) -> Double {
    guard isCount, value.isFinite, value >= 1 else { return value }
    return value.rounded()
  }

  /// True when the word after the number names a thing rather than a
  /// measurement — a clove, a can, an onion, or nothing at all.
  static func isCountUnit(_ unit: String?) -> Bool {
    guard let unit, !unit.isEmpty else { return true }
    let one = Plural.singular(MeasureUnits.cleaned(unit))
    if MeasureUnits.milliliters(per: one) != nil { return false }
    if MeasureUnits.grams(per: one) != nil, !MeasureUnits.countPieces.contains(one) { return false }
    return true
  }

  // MARK: - Conversion

  /// Grams for a measure, or nil when nothing in it names a weight or a
  /// volume.
  ///
  /// Deliberately still nil for "3 cloves", "2 eggs" and "1 can":
  /// `PantryStore.unitFamily` asks this function whether a unit has a weight
  /// to decide whether two pantry rows are the same kind of thing, and a
  /// container word that suddenly has one stops "2 cans" merging with "1 can"
  /// and starts subtracting invented amounts off counted rows. The typical
  /// weight of a clove is real knowledge and it lives in `TypicalWeight`,
  /// where `scaledMeasure` can use it and the pantry arithmetic cannot.
  static func toGrams(name: String, measure: String, scale: Double = 1) -> Double? {
    let parsed = parse(measure)
    guard let amount = parsed.amount, amount > 0, let unit = parsed.unit, !unit.isEmpty
    else { return nil }
    guard let grams = MeasureConversion.definiteGrams(name: name, unit: unit, amount: amount)
    else { return nil }
    return grams * scale
  }
}
