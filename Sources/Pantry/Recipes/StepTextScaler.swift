import Foundation

/// Rewrites the amounts written inside method prose so they follow the
/// portion stepper: "add 2 cups of flour" at scale 1.5 becomes
/// "add 3 cups of flour".
///
/// This is the half of the portion bug a cook actually trips over. The
/// ingredient list said "3 cups flour" and step four still said "sift the 2
/// cups of flour", so the recipe contradicted itself on screen and the number
/// the cook was looking at while holding the bag was the wrong one.
///
/// The rule throughout is that a wrong number in a kitchen is worse than an
/// unscaled one. A number is only touched when the word after it says it is
/// an amount of food — a unit, or a noun the recipe's own ingredient list
/// names. Everything else is left exactly as written, which means oven
/// temperatures, timings, tin sizes, step numbers, percentages and years are
/// safe by construction rather than by a list of exceptions that has to stay
/// complete.
enum StepTextScaler {
  static func scaled(_ step: String, by factor: Double) -> String {
    scaled(step, by: factor, ingredients: [])
  }

  static func scaled(steps: [String], by factor: Double) -> [String] {
    scaled(steps: steps, by: factor, ingredients: [])
  }

  /// `ingredients` are the recipe's own ingredient names. With them, a bare
  /// count in front of one of those names scales too — "beat 2 eggs" follows
  /// the stepper. Without them, only numbers in front of a unit move, because
  /// a bare count in prose is as likely to be a tin size as an amount.
  static func scaled(steps: [String], by factor: Double, ingredients: [String]) -> [String] {
    guard factor.isFinite, factor > 0, factor != 1 else { return steps }
    let nouns = nounSet(ingredients)
    return steps.map { rewrite($0, by: factor, nouns: nouns) }
  }

  static func scaled(_ step: String, by factor: Double, ingredients: [String]) -> String {
    guard factor.isFinite, factor > 0, factor != 1 else { return step }
    return rewrite(step, by: factor, nouns: nounSet(ingredients))
  }

  // MARK: - The rewrite

  private static func rewrite(_ step: String, by factor: Double, nouns: Set<String>) -> String {
    let tokens = IngredientMeasure.tokens(step)
    var replacements: [(range: Range<String.Index>, text: String)] = []
    var index = 0

    while index < tokens.count {
      guard !isBlockedByPreviousWord(tokens, index) else {
        index += 1
        continue
      }
      guard let run = quantity(at: index, tokens: tokens, in: step) else {
        index += 1
        continue
      }
      // A unit written against the digits needs no following word; anything
      // else has to be vouched for by the word after it.
      var unitIndex: Int?
      var decision: Decision?
      if let glued = run.glued {
        decision = decide(glued, glued: true, nouns: nouns)
      } else if let found = unitWordIndex(after: run.next, tokens: tokens) {
        unitIndex = found
        decision = decide(tokens[found].text, glued: false, nouns: nouns)
      }
      guard let decision else {
        index = max(index + 1, run.next)
        continue
      }

      var lastAmount = 0.0
      for value in run.values {
        lastAmount = IngredientMeasure.present(value.amount * factor, isCount: decision.isCount)
        replacements.append((value.range, NumberText.pretty(lastAmount)))
      }
      // The unit is only rewritten when it is a word of its own. A glued
      // "200g" is an abbreviation and takes no plural, and rewriting it would
      // have to guess where the number ended.
      if let unitIndex {
        let written = String(step[tokens[unitIndex].range])
        let agreeing = Plural.agreeing(written, with: lastAmount)
        if agreeing != written { replacements.append((tokens[unitIndex].range, agreeing)) }
      }
      index = max(index + 1, (unitIndex ?? run.next - 1) + 1)
    }

    return IngredientMeasure.splice(step, replacements)
  }

  /// One number, or the two ends of a range, starting at `index`.
  private struct Quantity {
    var values: [(amount: Double, range: Range<String.Index>)]
    /// The token the amount ends before.
    var next: Int
    /// The unit written against the digits with no space: the "g" of "200g".
    var glued: String?
  }

  private static func quantity(at index: Int, tokens: [IngredientMeasure.Token], in step: String)
    -> Quantity?
  {
    let token = tokens[index]
    guard let head = NumberText.numericPrefix(step[token.range]), head.value > 0 else {
      return nil
    }
    let consumedAll = head.length == step.distance(
      from: token.range.lowerBound, to: token.range.upperBound)

    if !consumedAll {
      // Either a range in one token ("2-3"), or something glued to the
      // digits — a unit ("200g"), a temperature ("180C"), a tin size
      // ("9-inch"), an ordinal ("2nd") or a pan ("9x13").
      let cut = step.index(token.range.lowerBound, offsetBy: head.length)
      let rest = String(step[cut..<token.range.upperBound]).lowercased()
      if let dash = rest.first, "-–—".contains(dash) {
        let highStart = step.index(after: cut)
        if let high = NumberText.numericPrefix(step[highStart..<token.range.upperBound]),
          step.index(highStart, offsetBy: high.length) == token.range.upperBound
        {
          return Quantity(
            values: [
              (head.value, token.range.lowerBound..<cut),
              (high.value, highStart..<token.range.upperBound),
            ], next: index + 1, glued: nil)
        }
        return nil
      }
      return Quantity(
        values: [(head.value, token.range.lowerBound..<cut)], next: index + 1, glued: rest)
    }

    // "1 1/2 cups": the rest of the number is the next token.
    if index + 1 < tokens.count, token.text.allSatisfy({ $0.isNumber && $0.isASCII }),
      let part = NumberText.value(of: tokens[index + 1].text[...]), part < 1
    {
      return Quantity(
        values: [
          (head.value + part, token.range.lowerBound..<tokens[index + 1].range.upperBound)
        ], next: index + 2, glued: nil)
    }
    // "2 to 3 tbsp".
    if index + 2 < tokens.count, ["to", "-", "–", "—", "or"].contains(tokens[index + 1].text),
      let high = NumberText.value(of: tokens[index + 2].text[...]), high > 0
    {
      return Quantity(
        values: [(head.value, token.range), (high, tokens[index + 2].range)],
        next: index + 3, glued: nil)
    }
    return Quantity(values: [(head.value, token.range)], next: index + 1, glued: nil)
  }

  /// The first word after the number that could be a unit. Words that only
  /// describe the food are stepped over, so "2 large eggs" is read the same
  /// way as "2 eggs".
  private static func unitWordIndex(after start: Int, tokens: [IngredientMeasure.Token]) -> Int? {
    var index = start
    while index < tokens.count, NumberText.skippableWords.contains(tokens[index].text) {
      index += 1
    }
    return index < tokens.count ? index : nil
  }

  private struct Decision {
    /// Whether the thing being counted comes in whole units. "4½ cloves" is
    /// not an instruction; "4½ cups" is.
    var isCount: Bool
  }

  private static func decide(_ word: String, glued: Bool, nouns: Set<String>) -> Decision? {
    if glued {
      // Only a unit written against the digits counts. "180C", "9-inch",
      // "2nd" and "9x13" all reach here too, and none of them is one.
      guard MeasureUnits.isUnitWord(word), !blockedWords.contains(word) else { return nil }
      return Decision(isCount: IngredientMeasure.isCountUnit(word))
    }
    guard !blockedWords.contains(word) else { return nil }
    if MeasureUnits.isUnitWord(word) {
      return Decision(isCount: IngredientMeasure.isCountUnit(word))
    }
    guard !nouns.isEmpty, isIngredientNoun(word, in: nouns) else { return nil }
    return Decision(isCount: true)
  }

  /// Words that look like units at a glance and are not. The whitelist above
  /// already rejects them; this is the second lock, because the cost of a
  /// mistake here is a cook baking at 270°C.
  private static let blockedWords: Set<String> = [
    "minute", "minutes", "min", "mins", "hour", "hours", "hr", "hrs",
    "second", "seconds", "sec", "secs", "day", "days", "week", "weeks",
    "night", "nights", "degree", "degrees", "c", "f", "celsius", "centigrade",
    "fahrenheit", "gas", "mark", "cm", "mm", "inch", "inches", "in", "ft",
    "percent", "times", "time", "people", "person", "serving", "servings",
    "portion", "portions", "step", "steps", "batch", "batches", "layer",
    "layers", "x", "×", "by", "more", "further",
  ]

  /// A number in front of one of these is an amount of food. Built from the
  /// recipe's own list, so it is exactly as wide as the dish and no wider.
  private static func nounSet(_ ingredients: [String]) -> Set<String> {
    var out: Set<String> = []
    for ingredient in ingredients {
      let whole = PantryStore.normalize(ingredient)
      if whole.count > 2 { out.insert(whole) }
      for word in whole.split(whereSeparator: \.isWhitespace) {
        let one = PantryStore.normalize(String(word))
        if one.count > 2 { out.insert(one) }
      }
    }
    return out.subtracting(blockedWords)
  }

  private static func isIngredientNoun(_ word: String, in nouns: Set<String>) -> Bool {
    let one = PantryStore.normalize(word)
    guard one.count > 2 else { return false }
    return nouns.contains(one)
  }

  /// Whether the word in front of the number rules it out: "step 3", "gas
  /// mark 4", "9 x 13", "serves 4".
  ///
  /// A number in front of a number is the third case, and it is the one that
  /// contradicted the screen it was drawn on. "Use two 400g tins", "add 1 (14
  /// ounce) can", "stir in a 400g tin" — the first figure is the count the
  /// stepper moves and the second is the size of the pack, which does not
  /// change however many people are eating. Scaling the size gave "800 g tin"
  /// and "28 ounces can", packs that do not exist, while the count next to
  /// them stayed put. The ingredient column has read the pair this way since
  /// `IngredientMeasure.packSize`; the prose has to agree or one screen
  /// contradicts the other.
  private static func isBlockedByPreviousWord(_ tokens: [IngredientMeasure.Token], _ index: Int)
    -> Bool
  {
    guard index > 0 else { return false }
    let previous = tokens[index - 1].text
    if NumberText.numericPrefix(previous[...]) != nil { return true }
    if NumberText.words[previous] != nil { return true }
    return previousWordBlockers.contains(previous)
  }

  /// "about 2 cups" is deliberately absent: a hedge in front of an amount is
  /// still an amount, and blocking it would leave half the numbers in a
  /// plain-spoken recipe behind.
  private static let previousWordBlockers: Set<String> = [
    "step", "mark", "gas", "no", "number", "x", "×", "by", "serves", "serve",
    "makes", "size", "version", "page", "chapter", "recipe", "temperature",
    "oven", "degrees", "degree",
  ]
}
