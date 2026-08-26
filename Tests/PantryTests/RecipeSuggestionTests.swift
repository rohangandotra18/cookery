import Foundation
import Testing

@testable import Cookery

// MARK: - Fixtures

private func detail(
  id: String = "1",
  name: String = "Test Dish",
  category: String = "Chicken",
  area: String = "Test",
  instructions: String = "Cook it.",
  thumbnail: String? = nil,
  ingredients: [(String, String)] = []
) -> RecipeDetail {
  RecipeDetail(
    id: id,
    name: name,
    category: category,
    area: area,
    instructions: instructions,
    thumbnailURL: thumbnail.flatMap(URL.init(string:)),
    youtubeURL: nil,
    tags: [],
    ingredients: ingredients.map { RecipeIngredient(name: $0.0, measure: $0.1) }
  )
}

private func ranked(
  id: String = "1",
  name: String = "Dish",
  have: Int,
  total: Int,
  essentialHave: Int? = nil,
  essentialTotal: Int? = nil,
  expiringUsed: Int = 0,
  diets: [Diet] = []
) -> RankedRecipe {
  RankedRecipe(
    id: id,
    summary: RecipeSummary(id: id, name: name, thumbnailURL: nil),
    haveCount: have,
    totalCount: total,
    prefersExpiring: expiringUsed > 0,
    expiringUsedCount: expiringUsed,
    essentialHave: essentialHave ?? have,
    essentialTotal: essentialTotal ?? total,
    dietConflicts: diets)
}

// MARK: - The decode that emptied every listing

struct RecipeListingDecodeTests {

  /// The bug this whole area existed to fix.
  ///
  /// Only TheMealDB's rows carry a photo, so the Worker sends `strMealThumb: ""`
  /// for most of a 300-row listing. Decoding that into `URL?` threw, one throw
  /// failed the whole array, and Cook ranked an empty candidate set — every
  /// category, every ingredient search, every time.
  @Test func aPhotolessRecipeDoesNotEmptyTheWholeListing() throws {
    let json = """
      {"meals":[
        {"idMeal":"ar:1","strMeal":"45 Minute Chicken","strMealThumb":""},
        {"idMeal":"52772","strMeal":"Teriyaki","strMealThumb":"https://img.example/t.jpg"}
      ]}
      """
    let resp = try JSONDecoder().decode(MealListResponse.self, from: Data(json.utf8))
    let meals = try #require(resp.meals)
    #expect(meals.count == 2)
    #expect(meals[0].thumbnailURL == nil)
    #expect(meals[1].thumbnailURL?.absoluteString == "https://img.example/t.jpg")
  }

  @Test func aMissingThumbKeyIsAlsoFine() throws {
    let json = #"{"meals":[{"idMeal":"1","strMeal":"Soup"}]}"#
    let resp = try JSONDecoder().decode(MealListResponse.self, from: Data(json.utf8))
    #expect(resp.meals?.count == 1)
    #expect(resp.meals?.first?.thumbnailURL == nil)
  }

  /// A single malformed row is dropped, not the 299 good ones with it.
  @Test func oneUnreadableRowDoesNotTakeTheRestWithIt() throws {
    let json = """
      {"meals":[
        {"idMeal":"1","strMeal":"Soup","strMealThumb":""},
        {"strMeal":"No id at all"},
        {"idMeal":"3","strMeal":"Stew","strMealThumb":""}
      ]}
      """
    let resp = try JSONDecoder().decode(MealListResponse.self, from: Data(json.utf8))
    #expect(resp.meals?.map(\.id) == ["1", "3"])
  }

  @Test func nullMealsIsNoRecipesRatherThanAFailure() throws {
    let resp = try JSONDecoder().decode(
      MealListResponse.self, from: Data(#"{"meals":null}"#.utf8))
    #expect(resp.meals == nil)
  }

  @Test func summariesSurviveARoundTripThroughTheCache() throws {
    let original = RecipeSummary(
      id: "52772", name: "Teriyaki", thumbnailURL: URL(string: "https://img.example/t.jpg"))
    let data = try JSONEncoder().encode(original)
    #expect(try JSONDecoder().decode(RecipeSummary.self, from: data) == original)

    let photoless = RecipeSummary(id: "ar:1", name: "Chicken", thumbnailURL: nil)
    let photolessData = try JSONEncoder().encode(photoless)
    #expect(try JSONDecoder().decode(RecipeSummary.self, from: photolessData) == photoless)
  }
}

// MARK: - Ranking

@MainActor
struct RecipeRankingTests {

  @Test func saltDoesNotDecideWhetherADishIsCookable() {
    #expect(PantryStore.isCommonStaple("salt"))
    #expect(PantryStore.isCommonStaple("black pepper"))
    #expect(PantryStore.isCommonStaple("water"))
    // Things worth a trip to the shop must never be on that list.
    #expect(!PantryStore.isCommonStaple("chicken thigh"))
    #expect(!PantryStore.isCommonStaple("saffron"))
    #expect(!PantryStore.isCommonStaple("lamb shoulder"))
  }

  @Test func aDishMissingOnlySaltIsReadyNow() {
    let dish = detail(ingredients: [("Eggs", "3"), ("Butter", "10 g"), ("Salt", "a pinch")])
    let pantry = ["egg", "butter"]
    let score = PantryStore.shared.essentialScore(for: dish.ingredients, pantry: pantry)
    #expect(score == (2, 2))

    let row = ranked(
      have: 2, total: 3, essentialHave: score.have, essentialTotal: score.total)
    #expect(row.canMake)
    #expect(row.tier == 0)
    // The row still *says* 2 of 3 — hiding the salt would read as wrong.
    #expect(row.haveCount == 2 && row.totalCount == 3)
  }

  @Test func aRecipeOfNothingButStaplesIsScoredOnItsStaples() {
    let dish = detail(ingredients: [("Water", "1 l"), ("Salt", "1 tsp")])
    #expect(PantryStore.shared.essentialScore(for: dish.ingredients, pantry: ["water"]) == (1, 2))
  }

  /// A recipe with no ingredient list cannot be declared cookable — nobody can
  /// check it.
  @Test func aRecipeWithNoIngredientsIsNotReady() {
    #expect(!ranked(have: 0, total: 0).canMake)
    #expect(ranked(have: -1, total: 0).isLoading)
    // And a row whose detail never arrived belongs in "Need more", not "Almost".
    #expect(ranked(have: -1, total: 0).tier == 2)
  }

  @Test func twoThingsShortIsAlmostHoweverLongTheList() {
    // 18 of 20 is 90%; 2 of 4 is 50%. Both are two items short, and a shopping
    // trip does not care about the percentage.
    #expect(ranked(have: 18, total: 20).tier == 1)
    #expect(ranked(have: 2, total: 4).tier == 1)
    #expect(ranked(have: 2, total: 9).tier == 2)
  }

  @Test func theDishThatSavesMostFoodFromTheBinComesFirst() {
    let one = ranked(id: "a", have: 4, total: 5, expiringUsed: 1)
    let two = ranked(id: "b", have: 4, total: 5, expiringUsed: 3)
    #expect(RankedRecipe.ordered([one, two]).map(\.id) == ["b", "a"])
  }

  @Test func aDietClashSinksBelowADishThatFits() {
    let clash = ranked(id: "a", have: 5, total: 5, diets: [.vegetarian])
    let fits = ranked(id: "b", have: 5, total: 5)
    #expect(RankedRecipe.ordered([clash, fits]).map(\.id) == ["b", "a"])
  }

  /// `sorted(by:)` is not stable, so without a final tie-break two refreshes of
  /// an unchanged pantry reordered equal rows and the list shuffled under the
  /// user's thumb.
  @Test func anUnchangedPantryProducesTheSameOrderTwice() {
    let rows = (1...12).map { ranked(id: "id\($0)", name: "Dish \($0)", have: 3, total: 5) }
    let first = RankedRecipe.ordered(rows).map(\.id)
    let second = RankedRecipe.ordered(rows.reversed()).map(\.id)
    #expect(first == second)
  }
}

// MARK: - Saved recipes

@MainActor
struct SavedRecipeStoreTests {

  private func fresh() -> SavedRecipeStore {
    let store = SavedRecipeStore.shared
    store.clear()
    return store
  }

  @Test func starringARecipeKeepsTheWholeThingNotJustItsId() {
    let store = fresh()
    defer { store.clear() }
    let dish = detail(
      id: "52772", name: "Teriyaki", instructions: "Marinate. Grill.",
      ingredients: [("Chicken", "2"), ("Soy sauce", "60 ml")])

    #expect(store.toggleFavourite(dish))
    let kept = try? #require(store.detail(id: "52772"))
    #expect(kept?.ingredients.count == 2)
    #expect(kept?.instructions == "Marinate. Grill.")
    #expect(store.isFavourite("52772"))
  }

  @Test func unstarringARecipeNothingElseHoldsForgetsIt() {
    let store = fresh()
    defer { store.clear() }
    let dish = detail(id: "1")
    store.toggleFavourite(dish)
    #expect(!store.toggleFavourite(dish))
    #expect(store.detail(id: "1") == nil)
    #expect(store.favouriteCount == 0)
  }

  /// Scheduling must not star, and un-starring must not un-schedule. They are
  /// two different reasons to keep a copy and either alone is enough.
  @Test func schedulingAndStarringAreIndependent() {
    let store = fresh()
    defer { store.clear() }
    let dish = detail(id: "1")

    store.keepScheduled(dish)
    #expect(store.detail(id: "1") != nil)
    #expect(!store.isFavourite("1"))

    store.toggleFavourite(dish)
    #expect(store.isFavourite("1"))

    // Un-starring a dish that is still on the plan keeps the copy.
    store.toggleFavourite(dish)
    #expect(!store.isFavourite("1"))
    #expect(store.detail(id: "1") != nil)
  }

  @Test func pruningDropsWhatIsNeitherStarredNorPlanned() {
    let store = fresh()
    defer { store.clear() }
    store.keepScheduled(detail(id: "planned"))
    store.keepScheduled(detail(id: "dropped"))
    store.toggleFavourite(detail(id: "starred"))

    store.prune(plannedIDs: ["planned"])
    #expect(store.detail(id: "planned") != nil)
    #expect(store.detail(id: "starred") != nil)
    #expect(store.detail(id: "dropped") == nil)
  }

  @Test func aSavedRecipeSurvivesTheDiskRoundTrip() throws {
    let dish = detail(
      id: "1", name: "Stew", instructions: "Brown. Simmer.",
      thumbnail: "https://img.example/s.jpg",
      ingredients: [("Beef", "500 g")])
    let row = SavedRecipe(detail: dish, favouritedAt: .now)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let back = try decoder.decode(SavedRecipe.self, from: try encoder.encode(row))
    #expect(back.detail.name == "Stew")
    #expect(back.detail.ingredients.map(\.name) == ["Beef"])
    #expect(back.detail.thumbnailURL?.absoluteString == "https://img.example/s.jpg")
    #expect(back.isFavourite)
  }
}

// MARK: - Run-on methods

struct RecipeStepSplittingTests {

  /// Numbered prose is already steps; leave it alone.
  @Test func lineBrokenInstructionsAreLeftAsTheyAre() {
    let dish = detail(instructions: "Chop the onion.\r\nFry it.\r\nAdd stock.")
    #expect(dish.steps == ["Chop the onion.", "Fry it.", "Add stock."])
  }

  /// The book corpora run whole methods together as one paragraph, and a single
  /// 400-word "step" is not a step.
  @Test func aRunOnMethodIsSplitIntoStepsAtSentenceEnds() {
    let long = String(
      repeating:
        "Melt the butter in a heavy pan over a low heat until it foams gently. "
        + "Stir in the flour and cook it out for two minutes without colouring. ",
      count: 4)
    let dish = detail(instructions: long)
    #expect(dish.steps.count > 1)
    #expect(dish.steps.allSatisfy { $0.count < 400 })
    // Nothing may be lost in the split.
    let rejoined = dish.steps.joined(separator: " ")
    #expect(rejoined.contains("Melt the butter"))
    #expect(rejoined.contains("cook it out for two minutes"))
  }

  /// "1." and "Mrs." end a token with a full stop and neither ends a sentence.
  @Test func abbreviationsAndListNumbersDoNotEndASentence() {
    let steps = RecipeDetail.sentenceSteps(
      "1. Take a pound of Mrs. Beeton's best flour and sift it well into a bowl, "
        + "then add the butter in small pieces and rub it through with the fingertips. "
        + "2. Pour in the milk a little at a time until the dough just comes together.",
      target: 120)
    #expect(steps.count >= 1)
    #expect(!steps.contains { $0.trimmingCharacters(in: .whitespaces) == "1." })
    #expect(!steps.contains { $0.hasSuffix("Mrs.") })
  }

  @Test func aShortTailJoinsThePreviousStepRatherThanStandingAlone() {
    let steps = RecipeDetail.sentenceSteps(
      "Bring the pan up to a steady simmer and leave it alone for twenty minutes, "
        + "checking once or twice that it has not caught on the bottom. Serve hot.",
      target: 80)
    #expect(!steps.contains("Serve hot."))
    #expect(steps.last?.hasSuffix("Serve hot.") == true)
  }
}
