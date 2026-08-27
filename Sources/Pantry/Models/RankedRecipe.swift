import SwiftUI

// MARK: - Ranked recipe model (used in cook mode)

struct RankedRecipe: Identifiable, Hashable {
  let id: String
  let summary: RecipeSummary
  var haveCount: Int  // -1 = detail not yet fetched
  var totalCount: Int
  var prefersExpiring: Bool = false
  /// How many of this recipe's ingredients are food that has to be used up.
  /// Two is a better reason to cook something tonight than one, and the old
  /// boolean could not say so.
  var expiringUsedCount: Int = 0
  /// Coverage counted over the ingredients that actually decide whether the
  /// dish is cookable — salt and water excluded. `haveCount`/`totalCount` stay
  /// as they were because they are what the row *says*; this is what the row
  /// is *sorted* by. Zero total means it was never computed.
  var essentialHave: Int = 0
  var essentialTotal: Int = 0
  /// Diets this recipe conflicts with, recorded during ranking. Allergen
  /// recipes never reach here — they are filtered out entirely, because an
  /// allergy is a safety matter rather than a preference.
  var dietConflicts: [Diet] = []
  /// How long the recipe says it takes. Nil when the row was built from
  /// something that did not carry one.
  ///
  /// Declared last on purpose: the memberwise initialiser orders its
  /// parameters by declaration, and putting a new field in the middle changes
  /// the order every call site has to match.
  var minutes: Int? = nil

  /// The cook time, spelled the same way every other list spells it.
  var timeLabel: String? { RecipeTime.label(minutes) }

  var isLoading: Bool { haveCount < 0 }
  var matchPercent: Double { totalCount > 0 ? Double(max(0, haveCount)) / Double(totalCount) : 0 }
  var missingCount: Int { max(0, totalCount - haveCount) }

  /// What the sections and the sort actually run on.
  ///
  /// Falls back to the plain counts when no essential score was computed, so a
  /// `RankedRecipe` built by hand — a test, or the picker — behaves as before.
  var essentialPercent: Double {
    guard essentialTotal > 0 else { return matchPercent }
    return Double(max(0, essentialHave)) / Double(essentialTotal)
  }

  /// Ingredients still to buy, ignoring the ones every kitchen has.
  var essentialMissing: Int {
    guard essentialTotal > 0 else { return missingCount }
    return max(0, essentialTotal - essentialHave)
  }

  /// Cookable tonight.
  ///
  /// Judged on the essential ingredients: a recipe whose only unticked line is
  /// "salt to taste" is one the user can cook, and calling it "Almost" sent
  /// them to the shop for salt. A recipe with no ingredients at all is not
  /// ready — `totalCount == 0` means the corpus row has no ingredient list, and
  /// "you have everything" is a lie about a recipe nobody can check.
  var canMake: Bool {
    guard totalCount > 0 else { return false }
    if essentialTotal > 0 { return essentialHave >= essentialTotal }
    return haveCount >= totalCount
  }

  // 0 = ready, 1 = almost, 2 = need ingredients
  var tier: Int {
    // A row whose detail never arrived knows nothing about its ingredients.
    // `missingCount` on `haveCount == -1` computes to 1, which would file it
    // under "Almost" — a claim about a recipe that has not been read.
    if isLoading { return 2 }
    if canMake { return 0 }
    // One or two things short is "almost" however long the ingredient list is.
    // A percentage alone put a 20-ingredient curry missing two items (90%) in
    // the same tier as a 4-ingredient dish missing two (50%), which is not how
    // a shopping trip works.
    if essentialMissing <= 2 { return 1 }
    if essentialPercent >= 0.5 { return 1 }
    return 2
  }

  var badgeColor: Color {
    if canMake { return .green }
    if tier == 1 { return .orange }
    return Color.secondary.opacity(0.6)
  }

  /// "not vegetarian" when the recipe clashes with a household diet.
  var dietWarning: String? {
    DietaryScreen.conflictLabel(dietConflicts)
  }

  /// The order Cook shows recipes in.
  ///
  /// A total order, and deliberately so: every comparison ends in a tie-break
  /// on the id, so two refreshes of an unchanged pantry produce the same list
  /// in the same order. `sorted(by:)` is not a stable sort, so without a final
  /// tie-break equal-scoring rows swapped places between refreshes and the list
  /// visibly shuffled under the user's thumb.
  static func ordered(_ recipes: [RankedRecipe]) -> [RankedRecipe] {
    recipes.sorted { a, b in
      if a.tier != b.tier { return a.tier < b.tier }
      // A dish that fits the household's diet outranks one that clashes.
      let aClash = !a.dietConflicts.isEmpty
      let bClash = !b.dietConflicts.isEmpty
      if aClash != bClash { return !aClash }
      // Then: how much food it saves from the bin. More expiring ingredients
      // used is a better reason to cook it tonight than fewer.
      if a.expiringUsedCount != b.expiringUsedCount {
        return a.expiringUsedCount > b.expiringUsedCount
      }
      // Then: fewest things to buy, then best coverage.
      if a.essentialMissing != b.essentialMissing { return a.essentialMissing < b.essentialMissing }
      if a.essentialPercent != b.essentialPercent { return a.essentialPercent > b.essentialPercent }
      return a.id < b.id
    }
  }
}
