import Foundation

enum IngredientName {
  /// Plurals whose singular already ends in "-ie", which the "-ies" rule
  /// below would wrongly hand a "-y": a cookie is not a cooky. Listed rather
  /// than inferred, because nothing in the spelling tells the two apart —
  /// "berries" and "brownies" end the same way and go opposite directions.
  private static let iePlurals: Set<String> = [
    "brownies", "cookies", "goodies", "hoagies", "pies", "smoothies", "veggies",
  ]

  static func depluralize(_ word: String) -> String {
    if iePlurals.contains(word) { return String(word.dropLast()) }
    // Too short for the trailing-s rule below, and the commonest US weight
    // abbreviation there is: "1 lb" and "2 lbs" must land in the same family.
    if word == "lbs" { return "lb" }
    if word.hasSuffix("ies"), word.count > 4 {
      return String(word.dropLast(3)) + "y"
    }
    if word.hasSuffix("es"), word.count > 4, word.hasSuffix("oes") || word.hasSuffix("ches") {
      return String(word.dropLast(2))
    }
    if word.hasSuffix("s"), !word.hasSuffix("ss"), word.count > 3 {
      return String(word.dropLast())
    }
    return word
  }
}
