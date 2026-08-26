import Foundation

/// Screens recipe ingredients against a household's allergies and diets.
///
/// Pure functions with no state, so they are cheap to call inside ranking
/// loops and straightforward to unit test.
///
/// Matching is **word-boundary aware**, which is the whole difficulty here.
/// Plain `contains` produces false positives that matter: "butternut squash"
/// would read as butter, "eggplant" as egg, and "coconut" as a tree nut —
/// each one wrongly hiding a safe recipe or wrongly clearing an unsafe one.
/// The boundary technique is the same one `DensityTable.keyMatches` already
/// uses to stop "flour" matching "cauliflower".
enum DietaryScreen {

  /// Words that contain an allergen keyword as a substring but are not that
  /// allergen. Checked before matching so the boundary test never sees them.
  private static let falseFriends: [String: [String]] = [
    "butter": ["butternut", "butterfly", "butterhead", "buttercup", "buttermilk squash"],
    "egg": ["eggplant"],
    "nut": ["nutmeg", "coconut", "butternut", "doughnut", "donut"],
    "milk": ["milkweed"],
    "cream": ["cream of tartar"],
    "fish": ["fish sauce substitute"],
    "soy": ["soylent"],
  ]

  /// Screening one recipe against one diet runs ~70 keywords over ~15
  /// ingredients, and the ranking paths call it from inside list renders.
  /// Both caches are `NSCache`: these functions are nonisolated and run in
  /// detached ranking work, so the store must be thread-safe, and both are
  /// pure lookups that can be dropped under pressure without being wrong.
  // NSCache is documented thread-safe; `nonisolated(unsafe)` only
  // acknowledges that Sendable checking cannot see it.
  private nonisolated(unsafe) static let matchCache: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 8192
    return cache
  }()

  /// One compiled regex per keyword instead of `range(of:options:)`
  /// re-parsing the pattern on every ingredient of every recipe.
  private nonisolated(unsafe) static let regexCache = NSCache<NSString, NSRegularExpression>()

  /// True when `keyword` appears in `text` as a whole word or phrase.
  static func matches(text: String, keyword: String) -> Bool {
    let key = (keyword + "\u{1}" + text) as NSString
    if let hit = matchCache.object(forKey: key) { return hit.boolValue }
    let result = computeMatch(text: text, keyword: keyword)
    matchCache.setObject(NSNumber(value: result), forKey: key)
    return result
  }

  private static func computeMatch(text: String, keyword: String) -> Bool {
    let haystack = normalizedText(text)
    let needle = keyword.lowercased().trimmingCharacters(in: .whitespaces)
    guard !haystack.isEmpty, !needle.isEmpty else { return false }
    if haystack == needle { return true }

    // Strip known false friends before testing, so "butternut squash" cannot
    // satisfy the "butter" boundary match.
    var cleaned = haystack
    for (base, impostors) in falseFriends where needle.contains(base) {
      for impostor in impostors {
        cleaned = cleaned.replacingOccurrences(of: impostor, with: " ")
      }
    }
    cleaned = cleaned.trimmingCharacters(in: .whitespaces)
    guard !cleaned.isEmpty else { return false }

    // One pattern covering the bare word and its trailing plural — the
    // union of the two patterns this used to test separately.
    let regex: NSRegularExpression
    if let cached = regexCache.object(forKey: needle as NSString) {
      regex = cached
    } else {
      let pattern = "(^| )" + NSRegularExpression.escapedPattern(for: needle) + "(s|es)?( |$)"
      guard let built = try? NSRegularExpression(pattern: pattern) else { return false }
      regexCache.setObject(built, forKey: needle as NSString)
      regex = built
    }
    let range = NSRange(cleaned.startIndex..., in: cleaned)
    return regex.firstMatch(in: cleaned, range: range) != nil
  }

  /// Lowercase, punctuation-flattened text with padding so boundary tests work
  /// at the string edges.
  private static func normalizedText(_ raw: String) -> String {
    let lowered = raw.lowercased()
    let flattened = lowered.replacingOccurrences(
      of: "[^a-z0-9' ]+", with: " ", options: .regularExpression)
    let collapsed = flattened.replacingOccurrences(
      of: " +", with: " ", options: .regularExpression)
    return " " + collapsed.trimmingCharacters(in: .whitespaces) + " "
  }

  /// True when the recipe indicates `allergen`, in either an ingredient or the
  /// dish title.
  ///
  /// The title matters because source ingredient lists are sometimes
  /// incomplete — TheMealDB's "Antiguan Breakfast (Chop Up and 'Saltfish')"
  /// lists no fish at all. Trusting ingredients alone would clear a dish whose
  /// own name announces the allergen, which is exactly the failure an allergic
  /// household cannot afford.
  static func contains(
    _ allergen: Allergen,
    in ingredients: [RecipeIngredient],
    title: String = ""
  ) -> Bool {
    if !title.isEmpty, allergen.keywords.contains(where: { matches(text: title, keyword: $0) }) {
      return true
    }
    return ingredients.contains { ingredient in
      allergen.keywords.contains { matches(text: ingredient.name, keyword: $0) }
    }
  }

  /// Allergens from `allergens` that this recipe contains.
  ///
  /// Takes a plain `Set` rather than the `@MainActor` profile so screening
  /// stays nonisolated and can run inside the detached ranking work.
  static func allergenHits(
    _ ingredients: [RecipeIngredient],
    allergens: Set<Allergen>,
    title: String = ""
  ) -> [Allergen] {
    allergens
      .filter { contains($0, in: ingredients, title: title) }
      .sorted { $0.rawValue < $1.rawValue }
  }

  /// True when the recipe must be hidden outright: someone is allergic to
  /// something in it. Allergens are a safety matter, so this is a hard filter
  /// rather than a badge.
  static func isBlocked(
    _ ingredients: [RecipeIngredient],
    allergens: Set<Allergen>,
    title: String = ""
  ) -> Bool {
    guard !allergens.isEmpty else { return false }
    return allergens.contains { contains($0, in: ingredients, title: title) }
  }

  /// Diets the recipe conflicts with. These are preferences, so the caller
  /// shows a badge and leaves the recipe visible. The title is screened here
  /// too, for the same incomplete-ingredient-list reason.
  static func dietConflicts(
    _ ingredients: [RecipeIngredient],
    diets: [Diet],
    title: String = ""
  ) -> [Diet] {
    diets.filter { diet in
      diet.excludedKeywords.contains { keyword in
        if !title.isEmpty, matches(text: title, keyword: keyword) { return true }
        return ingredients.contains { matches(text: $0.name, keyword: keyword) }
      }
    }
  }

  /// "not vegetarian" / "not vegetarian or halal" for a badge.
  static func conflictLabel(_ diets: [Diet]) -> String? {
    guard !diets.isEmpty else { return nil }
    let names = diets.map { $0.title.lowercased() }
    if names.count == 1 { return "not \(names[0])" }
    return "not " + names.dropLast().joined(separator: ", ") + " or " + names[names.count - 1]
  }
}

// MARK: - Profile convenience

@MainActor
extension DietaryScreen {
  /// Allergens in the recipe paired with the people who react to them.
  static func allergenHits(
    _ ingredients: [RecipeIngredient],
    profile: HouseholdProfile,
    title: String = ""
  ) -> [(allergen: Allergen, people: [String])] {
    allergenHits(ingredients, allergens: profile.allAllergens, title: title)
      .map { (allergen: $0, people: profile.members(affectedBy: $0)) }
  }

  static func isBlocked(
    _ ingredients: [RecipeIngredient],
    profile: HouseholdProfile,
    title: String = ""
  ) -> Bool {
    isBlocked(ingredients, allergens: profile.allAllergens, title: title)
  }

  static func dietConflicts(
    _ ingredients: [RecipeIngredient],
    profile: HouseholdProfile,
    title: String = ""
  ) -> [Diet] {
    dietConflicts(ingredients, diets: profile.activeDiets, title: title)
  }

  // MARK: - Whole-recipe convenience

  /// Screens a fetched recipe, title included. Preferred over the
  /// ingredients-only calls wherever a full `RecipeDetail` is in hand.
  static func isBlocked(_ detail: RecipeDetail, allergens: Set<Allergen>) -> Bool {
    isBlocked(detail.ingredients, allergens: allergens, title: detail.name)
  }

  static func dietConflicts(_ detail: RecipeDetail, diets: [Diet]) -> [Diet] {
    dietConflicts(detail.ingredients, diets: diets, title: detail.name)
  }
}
