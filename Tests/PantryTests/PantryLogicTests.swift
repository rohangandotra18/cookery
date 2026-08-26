import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import Cookery

struct RecipeMatcherTests {
  @Test func peaDoesNotMatchPeanutButter() {
    #expect(
      !PantryStore.ingredientMatches(pantryItem: "pea", recipeItem: "peanut butter"))
  }

  @Test func onionMatchesRedOnion() {
    #expect(PantryStore.ingredientMatches(pantryItem: "onion", recipeItem: "red onion"))
  }

  @Test func milkSynonymGroup() {
    #expect(
      PantryStore.ingredientMatches(
        pantryItem: PantryStore.normalize("whole milk"),
        recipeItem: PantryStore.normalize("milk")))
  }

  @Test func matchScoreCountsOwnedIngredients() {
    let pantry = ["chicken", "rice", "onion"]
    let ingredients = [
      RecipeIngredient(name: "chicken breast", measure: "2"),
      RecipeIngredient(name: "basmati rice", measure: "1 cup"),
      RecipeIngredient(name: "soy sauce", measure: "1 tbsp"),
    ]
    let score = PantryStore.shared.matchScore(for: ingredients, pantry: pantry)
    #expect(score.have == 2)
    #expect(score.total == 3)
  }
}

struct PantryParsingTests {
  @Test func receiptLineStripsPrice() {
    let item = PantryItem.fromReceiptLine("WHOLE MILK 3.49")
    #expect(item?.name == "whole milk")
  }

  @Test func receiptLineKeepsLeadingCount() {
    let item = PantryItem.fromReceiptLine("2 GREEN PEPPERS")
    #expect(item?.name == "green peppers")
    #expect(item?.quantity == 2)
  }

  @Test func receiptLineStripsWeightPrice() {
    let item = PantryItem.fromReceiptLine("ORG BANANAS 1.49 LB")
    #expect(item?.name == "org bananas")
  }

  @Test func receiptLineDropsPackageSizeNotCount() {
    let broth = PantryItem.fromReceiptLine("32 OZ CHICKEN BROTH 5.99")
    #expect(broth?.name == "chicken broth")
    #expect(broth?.quantity == 1)
    let peppers = PantryItem.fromReceiptLine("2 CT GREEN PEPPERS")
    #expect(peppers?.name == "green peppers")
    #expect(peppers?.quantity == 2)
  }

  @Test func depluralizeOlives() {
    #expect(IngredientName.depluralize("olives") == "olive")
  }

  @Test func aisleClassifiesFishSauceAsPantry() {
    #expect(GroceryAisle.classify("fish sauce") == .pantry)
  }

  @Test func rankedTiers() {
    let summary = RecipeSummary(id: "1", name: "Soup", thumbnailURL: nil)
    let ready = RankedRecipe(id: "1", summary: summary, haveCount: 4, totalCount: 4)
    let almost = RankedRecipe(id: "2", summary: summary, haveCount: 3, totalCount: 5)
    let need = RankedRecipe(id: "3", summary: summary, haveCount: 1, totalCount: 5)
    #expect(ready.tier == 0)
    #expect(almost.tier == 1)
    #expect(need.tier == 2)
  }

  @Test func expiringFlagDoesNotChangeTier() {
    let summary = RecipeSummary(id: "1", name: "Soup", thumbnailURL: nil)
    let recipe = RankedRecipe(
      id: "1", summary: summary, haveCount: 4, totalCount: 4, prefersExpiring: true)
    #expect(recipe.canMake)
    #expect(recipe.tier == 0)
  }
}

struct BundleContentsTests {
  @Test func appBundleDoesNotShipProviderKeys() {
    let bundle = Bundle(for: PantryModel.self)
    #expect(bundle.object(forInfoDictionaryKey: "FIREWORKS_API_KEY") == nil)
    #expect(bundle.object(forInfoDictionaryKey: "LANGSMITH_API_KEY") == nil)
    #expect(bundle.object(forInfoDictionaryKey: "LANGCHAIN_API_KEY") == nil)
  }
}

struct ScanAndMeasureTests {
  @Test func confidenceGateRequiresNinetyNine() {
    #expect(!ConfidenceGate.accepts(0.98))
    #expect(ConfidenceGate.accepts(0.99))
  }

  @Test func eanCheckDigitForKnownCode() {
    #expect(BarcodeCodec.eanCheckDigit("400638133393") == "1")
  }

  @Test func lookupKeysIncludeUpcAndEan() {
    let keys = BarcodeCodec.lookupKeys("049000042311")
    #expect(keys.contains("049000042311"))
    #expect(keys.contains("0049000042311"))
  }

  @Test func gs1ExtractsGTIN() {
    #expect(BarcodeCodec.payload("(01)00490000423114") == "00490000423114")
  }

  @Test func upceExpandsToTwelveOrThirteenDigits() {
    let expanded = BarcodeCodec.expandUPCE("04252614")
    #expect(expanded?.count == 12)
  }

  @Test func fillPhrasesMapToQuarters() {
    #expect(FillChoice.quarters.first { $0.title == "1/2" }?.fraction == 0.5)
    #expect(FillChoice.phrases.first { $0.title == "More than half" }?.fraction == 0.6)
    #expect(FillChoice.phrases.first { $0.title == "A little less than half" }?.fraction == 0.4)
  }

  @Test func cupOfWaterIs240Grams() {
    let grams = IngredientMeasure.toGrams(name: "water", measure: "1 cup")
    #expect(grams == 240)
  }

  @Test func cupOfOilUsesDensity() {
    let grams = IngredientMeasure.toGrams(name: "olive oil", measure: "1 cup")
    #expect(grams != nil)
    #expect(abs((grams ?? 0) - 218.4) < 0.2)
  }

  @Test func identityKeySplitsBrands() {
    let lucerne = PantryItem.stocked(name: "milk", brand: "Lucerne")
    let kirkland = PantryItem.stocked(name: "milk", brand: "Kirkland")
    #expect(PantryStore.identityKey(lucerne) != PantryStore.identityKey(kirkland))
  }

  @Test func mealPlanFillsAWeekFromReadyRecipes() {
    let summary = RecipeSummary(id: "1", name: "Soup", thumbnailURL: nil)
    let ready = RankedRecipe(id: "1", summary: summary, haveCount: 4, totalCount: 4)
    let slots = MealPlanBuilder.week(from: [ready], people: 3)
    #expect(slots.count == 7)
    #expect(slots.allSatisfy { $0.people == 3 })
  }

  @Test func storeBiasPrefersKirklandAtCostco() {
    let kirkland = PantryItem.stocked(name: "Kirkland olive oil")
    let other = PantryItem.stocked(name: "generic oil")
    let ranked = GroceryStoreBias.apply(to: [other, kirkland], store: "Costco")
    #expect(ranked.first?.name == "Kirkland olive oil")
    #expect(ranked.first?.brand != nil)
  }

  @Test func labelParseSplitsKirkland() {
    let parsed = LabelText.parse(
      ocr: "KIRKLAND OLIVE OIL", ocrConfidence: 0.99, store: "Costco")
    #expect(parsed?.brand.lowercased().contains("kirkland") == true)
    #expect(parsed?.product.lowercased().contains("olive") == true)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func labelParseSkipsNutritionJunk() {
    #expect(LabelText.isJunk("Nutrition Facts"))
    #expect(LabelText.parse(ocr: "NET WT 12 OZ", ocrConfidence: 0.99, store: "") == nil)
  }

  @Test func extraVirginIsNotJunk() {
    #expect(!LabelText.isJunk("Extra Virgin Olive Oil"))
    let parsed = LabelText.parse(
      ocr: "KIRKLAND EXTRA VIRGIN OLIVE OIL", ocrConfidence: 0.62, store: "Costco")
    #expect(parsed?.brand.lowercased().contains("kirkland") == true)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func genericOliveOilLocksWithoutBrand() {
    #expect(LabelText.looksLikeKnownFood("EXTRA VIRGIN OLIVE OIL"))
    let parsed = LabelText.parse(
      ocr: "EXTRA VIRGIN OLIVE OIL", ocrConfidence: 0.7, store: "")
    #expect(parsed?.brand.isEmpty == true)
    #expect(parsed?.product.lowercased().contains("olive") == true)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func randomOcrDoesNotLock() {
    let parsed = LabelText.parse(
      ocr: "FLORBLIN QWEX", ocrConfidence: 0.8, store: "")
    #expect(!ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func cauliflowerIsNotFlourDensity() {
    let flour = DensityTable.gramsPerMilliliter(for: "flour")
    let cauliflower = DensityTable.gramsPerMilliliter(for: "cauliflower")
    #expect(flour == 0.53)
    #expect(cauliflower != 0.53)
  }

  @Test func mixedFractionCupUsesDensity() {
    let grams = IngredientMeasure.toGrams(name: "water", measure: "1 1/2 cups")
    #expect(grams == 360)
  }
}

struct ScanClusteringTests {
  @Test func sameLineWordsJoinLeftToRight() {
    let kirkland = OCRSpan(
      text: "KIRKLAND", box: CGRect(x: 0.2, y: 0.5, width: 0.18, height: 0.04), confidence: 0.8)
    let oil = OCRSpan(
      text: "OLIVE OIL", box: CGRect(x: 0.39, y: 0.5, width: 0.2, height: 0.04), confidence: 0.7)
    let labels = ScanClustering.labels(from: [oil, kirkland])
    #expect(labels.count == 1)
    #expect(labels[0].text == "KIRKLAND OLIVE OIL")
  }

  @Test func stackedBrandAndProductBecomeOneLabel() {
    let brand = OCRSpan(
      text: "KIRKLAND", box: CGRect(x: 0.3, y: 0.62, width: 0.22, height: 0.04), confidence: 0.8)
    let product = OCRSpan(
      text: "OLIVE OIL", box: CGRect(x: 0.29, y: 0.55, width: 0.24, height: 0.04), confidence: 0.75)
    let labels = ScanClustering.labels(from: [brand, product])
    #expect(labels.count == 1)
    #expect(labels[0].text == "KIRKLAND OLIVE OIL")
  }

  @Test func sideBySideJarsStaySeparate() {
    let left = OCRSpan(
      text: "KIRKLAND", box: CGRect(x: 0.1, y: 0.5, width: 0.18, height: 0.05), confidence: 0.8)
    let right = OCRSpan(
      text: "LUCERNE", box: CGRect(x: 0.55, y: 0.5, width: 0.18, height: 0.05), confidence: 0.8)
    let labels = ScanClustering.labels(from: [left, right])
    #expect(labels.count == 2)
  }

  @Test func packedShelfJarsStaySeparate() {
    let left = OCRSpan(
      text: "KIRKLAND", box: CGRect(x: 0.12, y: 0.5, width: 0.18, height: 0.04), confidence: 0.8)
    let right = OCRSpan(
      text: "LUCERNE", box: CGRect(x: 0.34, y: 0.5, width: 0.18, height: 0.04), confidence: 0.8)
    let labels = ScanClustering.labels(from: [left, right])
    #expect(labels.count == 2)
  }

  @Test func ocrFoldsFiveAsSInBest() {
    let parsed = LabelText.parse(
      ocr: "BE5T FOODS MAYONNAISE", ocrConfidence: 0.7, store: "")
    #expect(parsed?.brand.lowercased().contains("best") == true)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func tinyBoxesAreNotLabelSized() {
    #expect(ScanClustering.isLabelSized(CGRect(x: 0.4, y: 0.4, width: 0.02, height: 0.02)) == false)
    #expect(ScanClustering.isLabelSized(CGRect(x: 0.2, y: 0.3, width: 0.2, height: 0.08)))
  }

  @Test func ocrFoldsOneAsIInKirkland() {
    let parsed = LabelText.parse(
      ocr: "K1RKLAND OLIVE OIL", ocrConfidence: 0.7, store: "Costco")
    #expect(parsed?.brand.lowercased().contains("kirkland") == true)
    #expect(parsed?.product.lowercased().contains("olive") == true)
    #expect(parsed?.product.lowercased().contains("k1rkland") == false)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence))
  }

  @Test func brandAloneDoesNotLock() {
    let parsed = LabelText.parse(ocr: "KIRKLAND", ocrConfidence: 0.95, store: "Costco")
    #expect(parsed?.brand.lowercased().contains("kirkland") == true)
    #expect(ConfidenceGate.accepts(parsed?.identityConfidence) == false)
  }

  @Test func nutritionLineIsJunk() {
    #expect(LabelText.isJunk("TOTAL FAT 12G"))
    #expect(LabelText.isJunk("Serving Size 1 Tbsp"))
    #expect(LabelText.isJunk("KIRKLAND OLIVE OIL") == false)
  }

  @Test func punctuationDoesNotHideIngredientsJunk() {
    #expect(LabelText.isJunk("INGREDIENTS:"))
    #expect(LabelText.isJunk("NET WT. 12 OZ"))
    #expect(LabelText.isJunk("16.9 FL OZ"))
    #expect(LabelText.isJunk("CONTAINS: SOY"))
    #expect(!LabelText.isJunk("EXTRA VIRGIN OLIVE OIL"))
  }

  @Test func volumeLineDoesNotStackWithProduct() {
    let product = OCRSpan(
      text: "OLIVE OIL", box: CGRect(x: 0.3, y: 0.55, width: 0.24, height: 0.04), confidence: 0.8)
    let volume = OCRSpan(
      text: "16.9 FL OZ", box: CGRect(x: 0.31, y: 0.49, width: 0.2, height: 0.035), confidence: 0.7)
    let labels = ScanClustering.labels(from: [product, volume])
    #expect(labels.count == 2)
  }

  @Test func jarContainsItsLabel() {
    let jar = CGRect(x: 0.2, y: 0.2, width: 0.28, height: 0.5)
    let label = CGRect(x: 0.22, y: 0.48, width: 0.22, height: 0.1)
    #expect(ScanClustering.isPackageSized(jar))
    #expect(ScanClustering.samePackage(jar, label))
    #expect(ScanClustering.samePackage(label, jar))
    #expect(ScanClustering.isPackageSized(CGRect(x: 0.4, y: 0.4, width: 0.03, height: 0.03)) == false)
  }

  @Test func restockMatchesTwoTokenNameInsideOCR() {
    let stocked = PantryItem.stocked(name: "olive oil", brand: "Kirkland")
    let parsed = LabelText.parse(
      ocr: "KIRKLAND EXTRA VIRGIN OLIVE OIL", ocrConfidence: 0.9, store: "Costco")
    let hit = ScanStock.match(
      ocr: "KIRKLAND EXTRA VIRGIN OLIVE OIL", parsed: parsed, barcode: nil, in: [stocked])
    #expect(hit?.name == "olive oil")
  }

  @Test func restockMatchesBrandedShortName() {
    let stocked = PantryItem.stocked(name: "milk", brand: "Lucerne")
    let parsed = LabelText.parse(ocr: "LUCERNE MILK", ocrConfidence: 0.9, store: "Safeway")
    let hit = ScanStock.match(ocr: "LUCERNE MILK", parsed: parsed, barcode: nil, in: [stocked])
    #expect(hit?.name == "milk")
    #expect(hit?.brand?.lowercased() == "lucerne")
  }

  @Test func restockMatchesBarcodeAcrossUpcAndEan() {
    let stocked = PantryItem.stocked(name: "cola", barcode: "049000042311")
    let hit = ScanStock.match(ocr: "", parsed: nil, barcode: "0049000042311", in: [stocked])
    #expect(hit?.name == "cola")
  }

  @Test func growingLabelStillAgrees() {
    #expect(ScanClustering.textAgrees("KIRKLAND", "KIRKLAND OLIVE OIL"))
    #expect(ScanClustering.textAgrees("LUCERNE MILK", "KIRKLAND") == false)
    #expect(ScanClustering.textAgrees("K1RKLAND OLIVE OIL", "KIRKLAND OLIVE OIL"))
  }

  @Test func pickBestOCRPrefersClearerBrandedLine() {
    let picked = LabelText.pickBestOCR([
      ("K1RKLAND OIL", 0.51),
      ("KIRKLAND OLIVE OIL", 0.72),
    ])
    #expect(picked?.text == "KIRKLAND OLIVE OIL")
  }

  @Test func catalogQueryUsesParsedBrandNotOcrNoise() {
    let parsed = LabelText.parse(
      ocr: "K1RKLAND OLIVE OIL", ocrConfidence: 0.7, store: "Costco")
    let query = LabelText.catalogQuery(parsed: parsed, ocr: "K1RKLAND OLIVE OIL")
    #expect(query.lowercased().contains("kirkland"))
    #expect(!query.contains("K1RKLAND"))
  }

  @Test func shelfStripIsNotAPackage() {
    let jar = CGRect(x: 0.2, y: 0.2, width: 0.28, height: 0.5)
    let shelf = CGRect(x: 0.1, y: 0.4, width: 0.7, height: 0.12)
    #expect(ScanClustering.isPackageSized(jar))
    #expect(ScanClustering.isPackageSized(shelf) == false)
  }

  @Test func captionIsNotIdentityText() {
    #expect(ScanClustering.usableIdentityText("Code").isEmpty)
    #expect(ScanClustering.usableIdentityText("?").isEmpty)
    #expect(ScanClustering.usableIdentityText("KIRKLAND EXTRA VIR...").isEmpty)
    #expect(ScanClustering.usableIdentityText("KIRKLAND OLIVE OIL") == "KIRKLAND OLIVE OIL")
  }

  @Test func containsDoesNotJunkContaining() {
    #expect(LabelText.isJunk("CONTAINS: SOY"))
    #expect(!LabelText.isJunk("CONTAINING EXTRA VIRGIN OLIVE OIL"))
  }

  @Test func groceryCheckDigitRejectsGarbage() {
    #expect(BarcodeCodec.hasValidCheckDigit("4006381333931"))
    #expect(BarcodeCodec.isReliableGrocery("4006381333931"))
    #expect(BarcodeCodec.isReliableGrocery("4006381333932") == false)
    #expect(BarcodeCodec.isReliableGrocery("123456") == false)
    #expect(BarcodeCodec.isReliableGrocery("00000001") == false)
  }

  @Test func ocrHintsIncludeBrandsAndStaples() {
    #expect(ScanLexicon.ocrHints.contains("kirkland"))
    #expect(ScanLexicon.ocrHints.contains(where: { $0.contains("oil") }))
  }

  @Test func pickBestOCRPrefersKnownBrand() {
    let picked = LabelText.pickBestOCR([
      ("FLORBLIN QWEX", 0.94),
      ("KIRKLAND OLIVE OIL", 0.61),
    ])
    #expect(picked?.text == "KIRKLAND OLIVE OIL")
  }

  @Test func upceReliableOnlyWhenCheckMatches() {
    let compact = "04252614"
    if let expanded = BarcodeCodec.expandUPCE(compact),
      String(compact.last!) == String(expanded.suffix(1))
    {
      #expect(BarcodeCodec.isReliableGrocery(compact))
    } else {
      #expect(BarcodeCodec.isReliableGrocery("12345678") == false)
    }
  }

}


// MARK: - Dietary screening

@MainActor
struct DietaryScreenTests {
  private func ings(_ names: [String]) -> [RecipeIngredient] {
    names.map { RecipeIngredient(name: $0, measure: "1") }
  }

  @Test func shrimpCountsAsShellfish() {
    #expect(DietaryScreen.contains(.shellfish, in: ings(["shrimp", "garlic"])))
    #expect(DietaryScreen.contains(.shellfish, in: ings(["king prawns"])))
  }

  @Test func eggplantIsNotAnEgg() {
    #expect(!DietaryScreen.contains(.eggs, in: ings(["eggplant", "olive oil"])))
    #expect(DietaryScreen.contains(.eggs, in: ings(["eggs", "flour"])))
  }

  @Test func butternutSquashIsNotDairy() {
    #expect(!DietaryScreen.contains(.dairy, in: ings(["butternut squash"])))
    #expect(DietaryScreen.contains(.dairy, in: ings(["butter", "sugar"])))
  }

  @Test func coconutIsNotATreeNut() {
    #expect(!DietaryScreen.contains(.treeNuts, in: ings(["coconut milk"])))
    #expect(DietaryScreen.contains(.treeNuts, in: ings(["chopped walnuts"])))
  }

  @Test func nutmegIsNotANut() {
    #expect(!DietaryScreen.contains(.treeNuts, in: ings(["nutmeg", "cinnamon"])))
  }

  @Test func pluralKeywordStillMatches() {
    #expect(DietaryScreen.contains(.peanuts, in: ings(["peanut"])))
    #expect(DietaryScreen.contains(.peanuts, in: ings(["peanuts"])))
  }

  @Test func dietConflictsFlagMeatForVegetarian() {
    let conflicts = DietaryScreen.dietConflicts(
      ings(["chicken breast", "rice"]), diets: [.vegetarian])
    #expect(conflicts == [.vegetarian])
  }

  @Test func vegetarianRecipeHasNoConflict() {
    let conflicts = DietaryScreen.dietConflicts(
      ings(["tomato", "basil", "pasta"]), diets: [.vegetarian])
    #expect(conflicts.isEmpty)
  }

  @Test func pescatarianAllowsFishButNotBeef() {
    #expect(DietaryScreen.dietConflicts(ings(["salmon"]), diets: [.pescatarian]).isEmpty)
    #expect(DietaryScreen.dietConflicts(ings(["beef"]), diets: [.pescatarian]) == [.pescatarian])
  }

  @Test func conflictLabelReadsNaturally() {
    #expect(DietaryScreen.conflictLabel([.vegetarian]) == "not vegetarian")
    #expect(DietaryScreen.conflictLabel([.vegetarian, .halal]) == "not vegetarian or halal")
    #expect(DietaryScreen.conflictLabel([]) == nil)
  }

  @Test func blockedOnlyWhenSomeoneIsAllergic() {
    let profile = HouseholdProfile.shared
    profile.reset()
    #expect(!DietaryScreen.isBlocked(ings(["shrimp"]), profile: profile))
    profile.addMember(name: "Sam", allergens: [.shellfish])
    #expect(DietaryScreen.isBlocked(ings(["shrimp", "rice"]), profile: profile))
    #expect(!DietaryScreen.isBlocked(ings(["chicken", "rice"]), profile: profile))
    profile.reset()
  }

  @Test func allergenHitsNameTheAffectedPeople() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.addMember(name: "Sam", allergens: [.peanuts])
    profile.addMember(name: "Alex", allergens: [.peanuts, .gluten])
    let hits = DietaryScreen.allergenHits(ings(["peanut butter", "bread"]), profile: profile)
    let peanut = hits.first { $0.allergen == .peanuts }
    #expect(peanut != nil)
    #expect(peanut?.people.sorted() == ["Alex", "Sam"])
    #expect(profile.affectedPhrase(for: .peanuts) == "Sam and Alex")
    profile.reset()
  }
}

// MARK: - Meal plan persistence

@MainActor
struct MealPlanStoreTests {
  private func freshStore() -> MealPlanStore {
    let store = MealPlanStore.shared
    store.clear()
    return store
  }

  @Test func roundTripsThroughDisk() {
    let store = freshStore()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Mon", servings: 4))
    let loaded = store.loadAll()
    #expect(loaded.count == 1)
    #expect(loaded.first?.recipeName == "Soup")
    #expect(loaded.first?.day == "Mon")
    #expect(loaded.first?.servings == 4)
    store.clear()
  }

  @Test func oneDishPerDayReplacesOnAdd() {
    let store = freshStore()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Mon", servings: 2))
    store.add(PlannedMeal(recipeID: "2", recipeName: "Curry", day: "Mon", servings: 2))
    let monday = store.loadAll().filter { $0.day == "Mon" }
    #expect(monday.count == 1)
    #expect(monday.first?.recipeName == "Curry")
    store.clear()
  }

  @Test func listModeKeepsMultipleUndatedMeals() {
    let store = freshStore()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: nil, servings: 2))
    store.add(PlannedMeal(recipeID: "2", recipeName: "Curry", day: nil, servings: 2))
    #expect(store.loadAll().count == 2)
    store.clear()
  }

  @Test func sortsByWeekdayThenUndated() {
    let store = freshStore()
    store.add(PlannedMeal(recipeID: "3", recipeName: "Loose", day: nil, servings: 2))
    store.add(PlannedMeal(recipeID: "2", recipeName: "Wednesday", day: "Wed", servings: 2))
    store.add(PlannedMeal(recipeID: "1", recipeName: "Monday", day: "Mon", servings: 2))
    let names = store.sorted().map(\.recipeName)
    #expect(names == ["Monday", "Wednesday", "Loose"])
    store.clear()
  }

  @Test func servingsClampToSaneRange() {
    let store = freshStore()
    let meal = store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", servings: 2))
    store.setServings(99, for: meal.id)
    #expect(store.loadAll().first?.servings == 24)
    store.setServings(0, for: meal.id)
    #expect(store.loadAll().first?.servings == 1)
    store.clear()
  }
}

// MARK: - Grocery list

@MainActor
struct GroceryListTests {
  @Test func combinesSameUnitMeasures() {
    #expect(GroceryListStore.combine("2 cups", "1 cup") == "3 cups")
    #expect(GroceryListStore.combine("1 tbsp", "2 tbsp") == "3 tbsp")
  }

  @Test func listsMismatchedUnitsSideBySide() {
    let combined = GroceryListStore.combine("2 cups", "a pinch")
    #expect(combined?.contains("2 cups") == true)
    #expect(combined?.contains("pinch") == true)
  }

  @Test func combineHandlesMissingSides() {
    #expect(GroceryListStore.combine(nil, "1 cup") == "1 cup")
    #expect(GroceryListStore.combine("1 cup", "") == "1 cup")
    #expect(GroceryListStore.combine(nil, "") == nil)
  }

  @Test func linesGroupIntoSupermarketAisles() {
    let lines = [
      GroceryLine(name: "chicken breast"),
      GroceryLine(name: "spinach"),
      GroceryLine(name: "milk"),
    ]
    let groups = GroceryListStore.grouped(lines)
    let aisles = groups.map(\.aisle)
    // Produce walks before meat, which walks before dairy.
    #expect(aisles.contains(.produce))
    #expect(aisles.contains(.meatSeafood))
    #expect(aisles.contains(.dairyEggs))
    #expect(aisles.firstIndex(of: .produce)! < aisles.firstIndex(of: .meatSeafood)!)
  }

  @Test func checkedItemsSinkBelowUnchecked() {
    let lines = [
      GroceryLine(name: "apples", checked: true),
      GroceryLine(name: "bananas", checked: false),
    ]
    let sorted = GroceryListStore.sortByAisle(lines)
    #expect(sorted.first?.name == "bananas")
    #expect(sorted.last?.name == "apples")
  }

  @Test func manualAddIsIdempotentAndUnchecks() {
    let store = GroceryListStore.shared
    store.clear()
    store.addManual(name: "Paper towels")
    var lines = store.load()
    #expect(lines.count == 1)
    // Tick it, then add the same thing again: it should un-check, not duplicate.
    store.setChecked(true, id: lines[0].id)
    store.addManual(name: "paper towels")
    lines = store.load()
    #expect(lines.count == 1)
    #expect(lines[0].checked == false)
    store.clear()
  }

  @Test func removeCheckedLeavesUncheckedAlone() {
    let store = GroceryListStore.shared
    store.clear()
    store.addManual(name: "Rice")
    store.addManual(name: "Beans")
    var lines = store.load()
    store.setChecked(true, id: lines[0].id)
    store.removeChecked()
    lines = store.load()
    #expect(lines.count == 1)
    #expect(lines[0].checked == false)
    store.clear()
  }

  @Test func aisleDerivesFromIngredientName() {
    #expect(GroceryLine(name: "spinach").aisle == .produce)
    #expect(GroceryLine(name: "chicken thighs").aisle == .meatSeafood)
    #expect(GroceryLine(name: "cheddar").aisle == .dairyEggs)
  }
}

@MainActor
struct GroceryMeasureTests {
  @Test func mergesSingularAndPluralUnits() {
    #expect(GroceryListStore.combine("2 cups", "1 cup") == "3 cups")
    #expect(GroceryListStore.combine("1 cup", "2 cups") == "3 cups")
  }

  @Test func keepsSingularWhenTotalIsOne() {
    #expect(GroceryListStore.combine("0.5 cup", "0.5 cups") == "1 cup")
  }

  @Test func doesNotInventPluralsForAbbreviations() {
    let combined = GroceryListStore.combine("2 oz", "3 oz")
    #expect(combined == "5 oz")
  }

  @Test func unitlessAmountsStillAdd() {
    #expect(GroceryListStore.combine("2", "3") == "5")
  }
}

@MainActor
struct TitleScreeningTests {
  private func ings(_ names: [String]) -> [RecipeIngredient] {
    names.map { RecipeIngredient(name: $0, measure: "1") }
  }

  @Test func allergenInTitleIsCaughtWhenIngredientsOmitIt() {
    // Real case: TheMealDB's "Antiguan Breakfast (Chop Up and 'Saltfish')"
    // lists no fish among its ingredients. Screening ingredients alone would
    // clear a dish whose own name announces the allergen.
    let ingredients = ings(["egg plants", "callaloo", "pumpkin", "garlic"])
    #expect(!DietaryScreen.contains(.fish, in: ingredients))
    #expect(DietaryScreen.contains(.fish, in: ingredients, title: "Chop Up and Salt Fish"))
  }

  @Test func peanutInTitleBlocksEvenWithThinIngredients() {
    let ingredients = ings(["flour", "sugar", "butter"])
    #expect(DietaryScreen.isBlocked(ingredients, allergens: [.peanuts], title: "Peanut Butter Cookies"))
    #expect(!DietaryScreen.isBlocked(ingredients, allergens: [.peanuts], title: "Sugar Cookies"))
  }

  @Test func titleAlsoDrivesDietConflicts() {
    let ingredients = ings(["onion", "rice"])
    let conflicts = DietaryScreen.dietConflicts(ingredients, diets: [.vegetarian], title: "Beef Mandi")
    #expect(conflicts == [.vegetarian])
  }

  @Test func titleScreeningKeepsWordBoundaries() {
    let ingredients = ings(["flour"])
    // "Butternut Squash Soup" must not read as dairy via the title either.
    #expect(!DietaryScreen.contains(.dairy, in: ingredients, title: "Butternut Squash Soup"))
  }
}

struct AisleClassificationTests {
  @Test func driedFormsShelveAsSpicesNotProduce() {
    // The grocery list surfaced these: a recipe's "Ground Ginger" belongs in
    // the spice rack, not next to the fresh root.
    #expect(GroceryAisle.classify("ground ginger") == .spices)
    #expect(GroceryAisle.classify("black pepper") == .spices)
    #expect(GroceryAisle.classify("dried oregano") == .spices)
    #expect(GroceryAisle.classify("garlic powder") == .spices)
  }

  @Test func freshFormsStillShelveAsProduce() {
    #expect(GroceryAisle.classify("ginger") == .produce)
    #expect(GroceryAisle.classify("garlic") == .produce)
    #expect(GroceryAisle.classify("bell pepper") == .produce)
  }
}

/// The one test in the retired `LiveScanLockTests` worth keeping: OCR digit
/// swaps still matter, because the receipt path and the barcode fallbacks both
/// read printed text.
struct OcrBrandRecoveryTests {
  @Test func knownBrandIsFoundThroughOcrDigitSwaps() {
    #expect(LabelText.hasKnownBrand("K1RKLAND OLIVE OIL"))
    #expect(LabelText.hasKnownBrand("BE5T FOODS"))
    #expect(LabelText.hasKnownBrand("FLORBLIN QWEX") == false)
  }
}

struct OcrFoldingTests {
  @Test func foldingStripsPunctuationWithoutRegex() {
    #expect(LabelText.folded("Kirkland's Olive-Oil, 100%") == "kirkland s olive oil 100")
    #expect(LabelText.folded("   ") == "")
  }

  @Test func volumeLinesAreRecognisedWithoutRegex() {
    #expect(LabelText.isVolumeLine("16.9 FL OZ"))
    #expect(LabelText.isVolumeLine("NET WT 500 G"))
    #expect(LabelText.isVolumeLine("12 ct"))
    #expect(LabelText.isVolumeLine("EXTRA VIRGIN OLIVE OIL") == false)
    #expect(LabelText.isVolumeLine("Milk") == false)
  }
}

/// UPC-E and EAN-8 are both eight digits, and plenty of codes are a valid
/// reading of either. Which one it is decides which product you get.
struct EightDigitBarcodeTests {
  // 96385074 is the textbook EAN-8. It also happens to be a syntactically
  // valid UPC-E, which is exactly the collision that matters.
  private let ambiguous = "96385074"
  // 01234565 is the textbook UPC-E, expanding to UPC-A 012345000065.
  private let upce = "01234565"

  @Test func ean8KeepsItsOwnDigits() {
    #expect(BarcodeCodec.canonical(ambiguous, reading: .ean8) == ambiguous)
  }

  @Test func upceExpandsToThirteenDigits() {
    #expect(BarcodeCodec.canonical(upce, reading: .upce) == "0012345000065")
  }

  @Test func theSameDigitsReadTwoWaysGiveTwoProducts() {
    #expect(
      BarcodeCodec.canonical(ambiguous, reading: .ean8)
        != BarcodeCodec.canonical(ambiguous, reading: .upce))
  }

  /// With no symbology to go on, a code that validates as EAN-8 is left alone.
  /// Expanding it anyway — which is what happened before the symbology was
  /// carried through — hands back a GTIN belonging to something else.
  @Test func unknownSymbologyDoesNotInventDigits() {
    #expect(BarcodeCodec.canonical(ambiguous) == ambiguous)
  }

  @Test func expansionRejectsADisagreeingCheckDigit() {
    // Same body, wrong check digit: not a UPC-E, whatever it is.
    #expect(BarcodeCodec.expandUPCE("01234560") == nil)
    #expect(BarcodeCodec.expandUPCE(upce) == "012345000065")
  }

  @Test func bothReadingsAreAcceptedAsGrocery() {
    #expect(BarcodeCodec.isReliableGrocery(ambiguous))
    #expect(BarcodeCodec.isReliableGrocery(upce))
  }

  @Test func lookupOffersBothReadingsToTheCatalog() {
    let keys = BarcodeCodec.lookupKeys(upce)
    #expect(keys.contains(upce))
    #expect(keys.contains("0012345000065"))
  }

  @Test func nonsenseIsRejected() {
    #expect(!BarcodeCodec.isReliableGrocery("12345678"))
    #expect(!BarcodeCodec.isReliableGrocery("abc"))
  }
}

/// Nearest-neighbour recall over Vision feature prints. These exercise the
/// embedding itself, not just the policy around it — the thresholds are only
/// meaningful if the distances behave.
///
/// Vision's feature print is one of the requests the Simulator does not
/// implement, so these run on a device and skip everywhere else. The rule they
/// exercise is covered unconditionally by `VisualMatchRuleTests` below.
@MainActor
@Suite(.serialized)
struct PantryDeductionTests {
  private func dish(_ ingredients: [(String, String)], id: String = "1") -> RecipeDetail {
    RecipeDetail(
      id: id, name: "Test Dish", category: "Misc", area: "Test",
      instructions: "Cook it.", thumbnailURL: nil, youtubeURL: nil, tags: [],
      ingredients: ingredients.map { RecipeIngredient(name: $0.0, measure: $0.1) })
  }

  @Test func deductIngredientsHandlesFractions() {
    let store = PantryStore.shared
    store.clear()
    let milk = PantryItem.stocked(name: "milk", quantity: 2, unit: "cups")
    _ = store.add(milk)
    let ingredient = RecipeIngredient(name: "milk", measure: "1/2 cup")
    let result = store.deductIngredients([ingredient])
    #expect(result.deducted == ["milk"])
    let remaining = store.loadAll().first?.quantity
    #expect(remaining == 1.5)
    store.clear()
  }

  @Test func aVolumeMeasureNeverEmptiesACountedRow() {
    // Every automated add path stores a count: this is what a receipt line
    // gives you. Cooking one recipe that asks for two cups used to compute
    // max(0, 1 - 2) = 0, and a row at zero is `isOut` — it stops covering the
    // ingredient, so the shared grocery list asks for milk you just bought.
    let store = PantryStore.shared
    store.clear()
    guard let bought = PantryItem.fromReceiptLine("WHOLE MILK 3.49") else {
      Issue.record("a receipt line should become a pantry row")
      return
    }
    #expect(bought.quantity == 1)
    #expect(bought.unit == "items")
    _ = store.add(bought)
    _ = store.deductIngredients([RecipeIngredient(name: "Milk", measure: "2 cups")])
    guard let row = store.loadAll().first else {
      Issue.record("the row should still be there")
      return
    }
    #expect(row.quantity == 0.75)
    #expect(!row.isOut)
    #expect(store.normalizedNames().contains("whole milk"))
    store.clear()
  }

  @Test func crossFamilyMeasuresConvertThroughGrams() {
    // A cup of flour is 127.2 g, not "one" of anything. Same food, two unit
    // families, one honest conversion.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "flour", quantity: 500, unit: "g"))
    _ = store.deductIngredients([RecipeIngredient(name: "Flour", measure: "1 cup")])
    #expect(store.loadAll().first?.quantity == 372.8)
    store.clear()
  }

  @Test func unmeasuredIngredientsAreLeftAlone() {
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "salt", quantity: 1, unit: "items"))
    let result = store.deductIngredients([RecipeIngredient(name: "Salt", measure: "to taste")])
    #expect(result.deducted.isEmpty)
    #expect(store.loadAll().first?.quantity == 1)
    store.clear()
  }

  @Test func servingsScaleTheDeduction() {
    // Both cook screens render the mise multiplied by servings / 4. The
    // pantry has to come down by the amount the user was actually shown.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "milk", quantity: 2, unit: "cups"))
    let model = PantryModel()
    model.cooked(dish([("Milk", "1 cup")]), servings: 2, session: UUID())
    #expect(store.loadAll().first?.quantity == 1.5)
    store.clear()
  }

  @Test func oneCookIsOneDeductionHoweverManyButtonsOfferIt() {
    // The guided cook's "I cooked this" and the recipe screen's are two
    // buttons over one cook: finishing the steps, tapping done and tapping
    // Back leaves the recipe screen's button armed. Only the ticket knows.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "flour", quantity: 500, unit: "g"))
    let model = PantryModel()
    let detail = dish([("Flour", "200 g")])
    let session = UUID()
    #expect(model.cooked(detail, servings: 4, session: session))
    #expect(store.loadAll().first?.quantity == 300)
    #expect(!model.cooked(detail, servings: 4, session: session))
    #expect(store.loadAll().first?.quantity == 300)
    #expect(model.hasCooked(PantryModel.CookTicket(recipeID: detail.id, session: session)))
    store.clear()
  }

  @Test func cookItAgainDrawsThePantryDownAgain() {
    // The other half of the same root cause: the old view-local flag stayed
    // true for the life of the screen, so a genuine second cook in one
    // session could not deduct at all.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "flour", quantity: 500, unit: "g"))
    let model = PantryModel()
    let detail = dish([("Flour", "200 g")])
    #expect(model.cooked(detail, servings: 4, session: UUID()))
    #expect(model.cooked(detail, servings: 4, session: UUID()))
    #expect(store.loadAll().first?.quantity == 100)
    store.clear()
  }

  @Test func aPlannedMealsServingsSeedTheCookScreens() {
    #expect(PantryModel.cookServings(planned: 6, householdSize: 2) == 6)
    #expect(PantryModel.cookServings(planned: nil, householdSize: 2) == 2)
    // The stepper's own range, so a shared plan cannot seed a value it
    // cannot then display. The ceiling is the Plan tab's 24 — a lower clamp
    // here silently cooked and deducted half of what the plan shopped for.
    #expect(PantryModel.cookServings(planned: 30, householdSize: 2) == 24)
    #expect(PantryModel.cookServings(planned: 0, householdSize: 2) == 1)
  }

  @Test func aTopUpInAConvertibleUnitIsNotDropped() {
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "flour", quantity: 500, unit: "g"))
    let outcome = store.addOrTopUp(PantryItem.from(name: "flour", quantity: 1, unit: "lb"))
    guard case .toppedUp(let row) = outcome else {
      Issue.record("a pound of flour is addable to a gram row: \(outcome)")
      return
    }
    #expect(row.quantity == 953.59)
    #expect(row.unit == "g")
    store.clear()
  }

  @Test func countableUnitsAllAddToACountedRow() {
    // "3 cans" and "3 items" of the same thing are the same fact; only
    // weights and volumes need a conversion.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "tuna", quantity: 2, unit: "cans"))
    let outcome = store.addOrTopUp(PantryItem.stocked(name: "tuna"))
    guard case .toppedUp(let row) = outcome else {
      Issue.record("a counted top-up should land: \(outcome)")
      return
    }
    #expect(row.quantity == 3)
    #expect(row.unit == "cans")
    store.clear()
  }

  @Test func anUnaddableTopUpIsReportedRatherThanSilentlyDropped() {
    // One item of flour onto 500 g is not 501 of anything, and inventing a
    // conversion would be worse than declining one. But the shop still
    // happened: the expiry moves and the caller is told the amount did not.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "flour", quantity: 500, unit: "g"))
    #expect(store.loadAll().first?.expiryDate == nil)
    let outcome = store.addOrTopUp(PantryItem.stocked(name: "flour"))
    guard case .unmergeableUnit(let row) = outcome else {
      Issue.record("a count onto a weight cannot be added: \(outcome)")
      return
    }
    #expect(row.quantity == 500)
    #expect(row.unit == "g")
    #expect(row.expiryDate != nil)
    store.clear()
  }

  @Test func aTypedExpiryIsNotPushedLaterByAReceiptGuess() {
    // The user read the use-by off the pot and typed it. A receipt scanned
    // the next day carries `PantryShelfLife`'s twelve-day dairy guess, and a
    // guess must not move a date somebody actually read.
    let store = PantryStore.shared
    store.clear()
    guard case .added(let stored) = store.add(
      PantryItem.from(name: "yogurt", quantity: 1, unit: "items"))
    else {
      Issue.record("the row should be new")
      return
    }
    // Whole seconds: the store round-trips dates through ISO-8601, which has
    // no room for the fraction.
    let typed = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 + 86_400).rounded())
    var edited = stored
    edited.expiryDate = typed
    store.update(edited)

    let receipt = PantryItem.stocked(name: "yogurt", purchasedAt: .now)
    // The guess really is later, so this is the case that used to win.
    #expect((receipt.expiryDate ?? .distantPast) > typed)
    _ = store.addOrTopUp(receipt)
    #expect(store.loadAll().first?.expiryDate == typed)
    store.clear()
  }

  @Test func clearingTheExpiryClearsTheTypedMark() {
    // Turning expiry tracking off is not a date anyone stands behind, so the
    // shelf-life guesses are allowed back in — including the later ones.
    let store = PantryStore.shared
    store.clear()
    guard case .added(let stored) = store.add(
      PantryItem.from(name: "yogurt", quantity: 1, unit: "items"))
    else {
      Issue.record("the row should be new")
      return
    }
    var edited = stored
    edited.expiryDate = Date.now.addingTimeInterval(86_400)
    store.update(edited)
    edited.expiryDate = nil
    store.update(edited)

    let receipt = PantryItem.stocked(name: "yogurt", purchasedAt: .now)
    _ = store.addOrTopUp(receipt)
    let kept = store.loadAll().first?.expiryDate ?? .distantPast
    #expect(abs(kept.timeIntervalSince(receipt.expiryDate ?? .distantFuture)) < 1)

    // And next week's shop still pushes it out. A mark that survived the
    // clear would freeze the row on the first guess it happened to be given.
    let nextWeek = PantryItem.stocked(
      name: "yogurt", purchasedAt: Date.now.addingTimeInterval(7 * 86_400))
    _ = store.addOrTopUp(nextWeek)
    #expect((store.loadAll().first?.expiryDate ?? .distantPast) > kept)
    store.clear()
  }
}

// MARK: - Sub-unit measures, the unconvertible fallback, and the expiry ledger

/// Mutates the file-backed `PantryStore.shared`, so the same rules as
/// `PantryDeductionTests`: main actor, one test at a time.
@MainActor
@Suite(.serialized)
struct PantrySubUnitDeductionTests {
  @Test func aCloveDoesNotEmptyABulb() {
    // "3 cloves of garlic" is most recipes. A bulb bought off a receipt is
    // `1 items`, and folding "cloves" into the count family subtracted three
    // from one: the row read "None left", dropped out of `normalizedNames()`,
    // and the shared grocery list asked for garlic sitting in the cupboard.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "garlic"))
    _ = store.deductIngredients([RecipeIngredient(name: "Garlic", measure: "3 cloves")])
    let row = store.loadAll().first
    #expect(row?.quantity == 0.75)
    #expect(row?.isOut == false)
    #expect(store.normalizedNames().contains("garlic"))
    store.clear()
  }

  @Test func aStickDoesNotEmptyTheButter() {
    // A stick is a quarter of the box, exactly as a clove is part of a bulb —
    // and "1 stick butter" is the standard US measure, so listing `stick`
    // among the whole-unit nouns reproduces the clove bug on the commonest
    // recipe line there is.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "butter"))
    _ = store.deductIngredients([RecipeIngredient(name: "Butter", measure: "1 stick")])
    let row = store.loadAll().first
    #expect(row?.isOut == false)
    #expect(store.normalizedNames().contains("butter"))
    store.clear()
  }

  @Test func aSliceDoesNotEmptyALoaf() {
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "bread"))
    _ = store.deductIngredients([RecipeIngredient(name: "Bread", measure: "2 slices")])
    #expect(store.loadAll().first?.quantity == 0.75)
    store.clear()
  }

  @Test func theFallbackScalesOffWhatIsLeftNotWhatWasBought() {
    // The fraction used to come off `stockCeiling`, which is the *initial*
    // amount — so a bag already down to a tenth went to zero in one cook,
    // under a comment claiming that could not happen.
    let store = PantryStore.shared
    store.clear()
    var rice = PantryItem.from(name: "rice", quantity: 1000, unit: "g")
    rice.initialQuantity = 1000
    rice.quantity = 100
    _ = store.add(rice)
    _ = store.deductIngredients([RecipeIngredient(name: "Rice", measure: "1 bag")])
    let row = store.loadAll().first
    #expect(row?.quantity == 75)
    #expect(row?.isOut == false)
    store.clear()
  }

  @Test func servingsReachTheFallbackToo() {
    // `scale` reached the convertible paths and not this one, and since every
    // automated add path stores a count, this one is the common path.
    let one = PantryStore.deduction(
      from: PantryItem.from(name: "rice", quantity: 100, unit: "g"), measure: "1 bag", scale: 1)
    let four = PantryStore.deduction(
      from: PantryItem.from(name: "rice", quantity: 100, unit: "g"), measure: "1 bag", scale: 4)
    #expect(one == 25)
    #expect(four != one)
  }

  @Test func aToggledDefaultExpiryIsNotATypedOne() {
    // The edit sheet's "Track expiry" toggle fills the field with
    // `PantryShelfLife.defaultExpiry` and saving marked the row user-set — so
    // a row whose date the user never read off a pack refused a receipt's
    // better-informed one forever, which is the false-spoilage direction.
    let store = PantryStore.shared
    store.clear()
    guard case .added(let stored) = store.add(
      PantryItem.from(name: "yogurt", quantity: 1, unit: "items"))
    else {
      Issue.record("the row should be new")
      return
    }
    var edited = stored
    edited.expiryDate = PantryShelfLife.defaultExpiry(for: "yogurt")
    store.update(edited)
    let receipt = PantryItem.stocked(
      name: "yogurt", purchasedAt: Date.now.addingTimeInterval(7 * 86_400))
    _ = store.addOrTopUp(receipt)
    let kept = store.loadAll().first?.expiryDate ?? .distantPast
    #expect(abs(kept.timeIntervalSince(receipt.expiryDate ?? .distantFuture)) < 1)
    store.clear()
  }
  @Test func aTypedDateIsStillProtectedFromAReceiptGuess() {
    // The other side of the same discriminator: loosening it must not lose
    // what Finding 12 asked for. A date that is not today's shelf-life guess
    // is a date somebody chose.
    let store = PantryStore.shared
    store.clear()
    guard case .added(let stored) = store.add(
      PantryItem.from(name: "yogurt", quantity: 1, unit: "items"))
    else {
      Issue.record("the row should be new")
      return
    }
    let typed = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 + 86_400).rounded())
    #expect(!PantryStore.isShelfLifeGuess(typed, for: "yogurt"))
    var edited = stored
    edited.expiryDate = typed
    store.update(edited)
    _ = store.addOrTopUp(PantryItem.stocked(name: "yogurt", purchasedAt: .now))
    #expect(store.loadAll().first?.expiryDate == typed)
    store.clear()
  }

  @Test func countedNounsStillAddToEachOther() {
    // The rule splits *parts* off the count family, not containers: a can is
    // still an item, or ticking tuna off the list stops topping up the row.
    #expect(PantryStore.unitFamily("cans") == PantryStore.unitFamily("items"))
    #expect(PantryStore.unitFamily("loaves") == PantryStore.unitFamily("item"))
    #expect(PantryStore.unitFamily("") == PantryStore.unitFamily("cartons"))
    #expect(PantryStore.unitFamily("cloves") != PantryStore.unitFamily("items"))
    #expect(PantryStore.unitFamily("slices") != PantryStore.unitFamily("items"))
    // Plurals fold, so a row stored in "cloves" still takes "1 clove".
    #expect(PantryStore.unitFamily("cloves") == PantryStore.unitFamily("clove"))
    #expect(
      PantryStore.deduction(
        from: PantryItem.from(name: "garlic", quantity: 10, unit: "cloves"),
        measure: "3 cloves", scale: 1) == 3)
  }

  @Test func noServingCountEmptiesARowByGuesswork() {
    // The cap, stated as the invariant: at any scale, a measure nobody could
    // convert leaves something on the row. The stepper tops out at three times
    // the recipe, where the fraction alone is still under one — the cap is
    // what makes the promise hold for the function rather than for the range
    // that happens to be reachable from today's stepper.
    for scale in [0.25, 0.5, 1, 3, 8, 100] as [Double] {
      let taken = PantryStore.deduction(
        from: PantryItem.from(name: "rice", quantity: 1, unit: "items"),
        measure: "2 cups", scale: scale)
      #expect((taken ?? 0) < 1)
    }
    // Not a blanket refusal to reach zero, though: a whole-unit measure
    // against a whole-unit row is arithmetic, not a guess. One bag of rice
    // out of one bag of rice really is none left.
    #expect(
      PantryStore.deduction(
        from: PantryItem.from(name: "rice", quantity: 1, unit: "items"),
        measure: "1 bag", scale: 1) == 1)
  }

  @Test func bothCookScreensAnswerFromOneTicket() {
    // No test could construct the two views, so the thing that made the double
    // deduction reachable — each screen deciding "already cooked" for itself —
    // is pinned where the decision now lives.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.stocked(name: "flour", quantity: 500, unit: "g"))
    let model = PantryModel()
    let detail = RecipeDetail(
      id: "9", name: "Test Dish", category: "Misc", area: "Test", instructions: "Cook it.",
      thumbnailURL: nil, youtubeURL: nil, tags: [],
      ingredients: [RecipeIngredient(name: "Flour", measure: "200 g")])
    // `RecipeDetailView`'s @State, which `GuidedCookView` takes as a @Binding.
    let session = UUID()
    #expect(model.cookButton(recipeID: detail.id, session: session).title == "I cooked this")
    // The guided cook's button fires…
    #expect(model.cooked(detail, servings: 4, session: session))
    // …and the recipe screen's, still on the stack, is spent.
    let recipeScreen = model.cookButton(recipeID: detail.id, session: session)
    #expect(recipeScreen.isDone)
    #expect(recipeScreen.title == "Drawn down from pantry")
    #expect(store.loadAll().first?.quantity == 300)
    // "Cook it again" mints a new session, which re-arms both.
    #expect(!model.cookButton(recipeID: detail.id, session: UUID()).isDone)
    store.clear()
  }

  @Test func aPlannedMealsServingsSurviveBothHops() {
    let meal = PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Mon", servings: 6)
    let handed = RecipesView.openServings(for: meal)
    let recipeScreen = PantryModel.cookServings(planned: handed, householdSize: 2)
    #expect(recipeScreen == 6)
    // `RecipeDetailView` hands its own stepper on to the guided cook rather
    // than letting it re-derive from the household size.
    #expect(PantryModel.cookServings(planned: recipeScreen, householdSize: 2) == 6)
  }

  @Test func aCheckOffTheStockDidNotTakeStaysOnTheList() {
    // The end-to-end shape of the "bought but not stocked" case: flour typed
    // as 500 g, ticked off the list as one item. The store declines the
    // amount, the line is kept, and the user is told.
    let store = PantryStore.shared
    store.clear()
    _ = store.add(PantryItem.from(name: "flour", quantity: 500, unit: "g"))
    let model = PantryModel()
    let flour = GroceryLine(name: "flour", checked: true)
    let milk = GroceryLine(name: "milk", checked: true)
    let outcomes = model.addAll([
      PantryItem.stocked(name: flour.name), PantryItem.stocked(name: milk.name),
    ])
    let result = GroceryStocking.apply(lines: [flour, milk], outcomes: outcomes)
    #expect(result.unresolved == [flour])
    #expect(result.stocked == [milk])
    #expect(result.message?.contains("Flour") == true)
    #expect(result.message?.contains("g") == true)
    // The stock really did not move, which is the fact the copy is about.
    #expect(store.loadAll().first(where: { $0.name == "flour" })?.quantity == 500)
    store.clear()
  }

  @Test func aCheckOffThatLandsSaysNothing() {
    let line = GroceryLine(name: "milk", checked: true)
    let result = GroceryStocking.apply(
      lines: [line], outcomes: [.added(PantryItem.stocked(name: "milk"))])
    #expect(result.unresolved.isEmpty)
    #expect(result.stocked == [line])
    #expect(result.message == nil)
  }
}

struct TypedSuggestionTests {
  private let known = [
    PantryStore.KnownName(name: "Chicken thighs", unit: "items"),
    PantryStore.KnownName(name: "Chickpeas", unit: "cans"),
    PantryStore.KnownName(name: "Whole milk", unit: "carton"),
  ]

  @Test func pastNamesCompleteTheTypedRow() {
    let hits = AddItemSheet.typedSuggestions(for: "chi", known: known)
    #expect(hits.map(\.name) == ["Chicken thighs", "Chickpeas"])
  }

  @Test func oneTypoStillFindsTheRow() {
    let hits = AddItemSheet.typedSuggestions(for: "chiken", known: known)
    #expect(hits.first?.name == "Chicken thighs")
  }

  @Test func anExactNameSuggestsNothing() {
    #expect(AddItemSheet.typedSuggestions(for: "Whole milk", known: known).isEmpty)
  }

  @Test func oneCharacterIsTooLittleToGuessFrom() {
    #expect(AddItemSheet.typedSuggestions(for: "w", known: known).isEmpty)
  }
}

// MARK: - Package size and description

/// The scan pipeline's new size/description fields ride the tolerant coder:
/// a field that fails to decode must cost that field, never the pantry.
struct PackageSizeTests {
  @Test func sizeAndDescriptionRoundTrip() throws {
    var item = PantryItem.from(name: "Orange juice")
    item.packageSize = "1.89 L"
    item.itemDescription = "Pulp-free orange juice from concentrate."
    let data = try JSONEncoder().encode(item)
    let back = try JSONDecoder().decode(PantryItem.self, from: data)
    #expect(back.packageSize == "1.89 L")
    #expect(back.itemDescription == "Pulp-free orange juice from concentrate.")
  }

  @Test func legacyRowsDecodeWithNilSize() throws {
    // A row written before the fields existed: no keys at all.
    let json = #"{"id":"7B0B0E9A-2E5B-4B9E-9C7D-111111111111","name":"Milk","categoryIcon":""}"#
    let item = try JSONDecoder().decode(PantryItem.self, from: Data(json.utf8))
    #expect(item.packageSize == nil)
    #expect(item.itemDescription == nil)
    #expect(item.name == "Milk")
  }

  @Test func summaryLineCarriesTheSize() {
    var item = PantryItem.from(name: "Rice", quantity: 1, unit: "bag")
    item.packageSize = "5 lb"
    #expect(item.summaryDescription.contains("5 lb"))
  }

  @Test func summaryLineOmitsAMissingSize() {
    let item = PantryItem.from(name: "Rice", quantity: 1, unit: "bag")
    // No stray separators when there is no size to show.
    #expect(!item.summaryDescription.contains("· ·"))
  }
}
