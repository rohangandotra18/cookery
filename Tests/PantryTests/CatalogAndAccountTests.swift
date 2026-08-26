import Foundation
import Testing

@testable import Cookery

// MARK: - The categorical recipe database

struct RecipeFilterTests {
  @Test func anEmptyFilterStillAsksForASort() {
    let filter = RecipeFilter()
    #expect(filter.isEmpty)
    #expect(filter.activeCount == 0)
    #expect(filter.queryItems.map(\.name) == ["sort"])
    #expect(filter.queryItems.first?.value == "best")
  }

  @Test func facetsCompose() {
    var filter = RecipeFilter()
    filter.diet = ["vegan", "gluten-free"]
    filter.cuisine = ["thai"]
    filter.maxMinutes = 30

    let items = Dictionary(
      uniqueKeysWithValues: filter.queryItems.map { ($0.name, $0.value ?? "") })
    // Sorted within a facet, so two filters that mean the same thing produce
    // the same query and share a cached page.
    #expect(items["diet"] == "gluten-free,vegan")
    #expect(items["cuisine"] == "thai")
    #expect(items["maxMinutes"] == "30")
    #expect(filter.activeCount == 4)
  }

  @Test func togglingAddsThenRemoves() {
    let base = RecipeFilter()
    let added = base.toggling("course", "pasta")
    #expect(added.course == ["pasta"])
    #expect(added.toggling("course", "pasta").course.isEmpty)
  }

  @Test func togglingAnUnknownFacetChangesNothing() {
    let base = RecipeFilter()
    #expect(base.toggling("nonsense", "x") == base)
  }

  @Test func theCacheKeyIsOrderIndependent() {
    var a = RecipeFilter()
    a.diet = ["vegan", "dairy-free"]
    var b = RecipeFilter()
    b.diet = ["dairy-free", "vegan"]
    #expect(a.cacheKey == b.cacheKey)
  }

  @Test func differentFiltersDoNotShareACacheKey() {
    var a = RecipeFilter()
    a.course = ["beef"]
    var b = RecipeFilter()
    b.course = ["pork"]
    #expect(a.cacheKey != b.cacheKey)
  }

  @Test func everySortHasATitleAndARawValue() {
    for sort in RecipeFilter.Sort.allCases {
      #expect(!sort.title.isEmpty)
      #expect(!sort.rawValue.isEmpty)
    }
  }
}

struct CatalogRecipeTests {
  private func recipe(minutes: Int?, origin: String = "corpus") -> CatalogRecipe {
    CatalogRecipe(
      id: "r1", name: "Test", thumbUrl: nil, course: "Pasta", cuisine: "Italian",
      minutes: minutes, servings: 4, ingredientCount: 6, rating: 4.2, ratingCount: 11,
      score: 3.9, origin: origin, source: "test")
  }

  @Test func timeLabelReadsAsAPersonWouldSayIt() {
    #expect(recipe(minutes: 25).timeLabel == "25 min")
    #expect(recipe(minutes: 60).timeLabel == "1 hr")
    #expect(recipe(minutes: 95).timeLabel == "1 hr 35 min")
    #expect(recipe(minutes: nil).timeLabel == nil)
    #expect(recipe(minutes: 0).timeLabel == nil)
  }

  @Test func aSharedRecipeKnowsItIsShared() {
    #expect(recipe(minutes: 20, origin: "social").isShared)
    #expect(!recipe(minutes: 20).isShared)
  }

  @Test func aListingRowDecodesFromTheServersShape() throws {
    let json = """
      {"id":"s_abc","name":"Chana masala","thumbUrl":null,"course":"Vegetarian",
       "cuisine":"Indian","minutes":30,"servings":null,"ingredientCount":8,
       "rating":4.5,"ratingCount":22,"score":4.1,"origin":"social","source":"https://x"}
      """
    let decoded = try JSONDecoder().decode(CatalogRecipe.self, from: Data(json.utf8))
    #expect(decoded.name == "Chana masala")
    #expect(decoded.thumbUrl == nil)
    #expect(decoded.servings == nil)
    #expect(decoded.isShared)
  }
}

struct CatalogFacetTests {
  @Test func theFacetListDecodesFromTheServersShape() throws {
    // What `/v2/categories` sends. The Plan picker's category strip and the
    // filter sheet are both built from this, so a shape drift here blanks
    // the app's whole browsing vocabulary.
    let json = """
      {"facet":"course","categories":[
        {"slug":"chicken","title":"Chicken","icon":"bird","count":812},
        {"slug":"dessert","title":"Dessert","icon":"birthday.cake","count":28472}]}
      """
    let decoded = try JSONDecoder().decode(CatalogFacet.self, from: Data(json.utf8))
    #expect(decoded.facet == "course")
    #expect(decoded.categories.map(\.slug) == ["chicken", "dessert"])
    #expect(decoded.categories.first?.title == "Chicken")
    #expect(decoded.categories.last?.count == 28472)
  }

  @Test func facetsSurviveADiskRoundTrip() throws {
    // The catalogue keeps the last facet list on disk so a cold offline
    // launch still has a vocabulary to browse by.
    let facets = [
      CatalogFacet(
        facet: "course",
        categories: [
          CatalogCategory(slug: "pasta", title: "Pasta", icon: "fork.knife.circle", count: 3)
        ])
    ]
    let data = try JSONEncoder().encode(facets)
    let decoded = try JSONDecoder().decode([CatalogFacet].self, from: data)
    #expect(decoded == facets)
  }

  @Test func everyFacetAxisHasAHumanTitle() {
    // The six axes as the server names them; `title` is what a person sees
    // on the filter sheet's section headers.
    for facet in ["course", "cuisine", "diet", "method", "time", "occasion"] {
      #expect(!CatalogFacet(facet: facet, categories: []).title.isEmpty)
    }
    #expect(CatalogFacet(facet: "course", categories: []).title == "Dish")
  }
}

// MARK: - The two planning tiers

struct PlanTierTests {
  private func household(_ mode: PlanMode, _ role: HouseholdRole) -> Household {
    Household(
      id: "h", name: "Home", planMode: mode, role: role, inviteCode: nil,
      permission: nil, members: [])
  }

  @Test func aFlatHouseholdLetsEverybodyEdit() {
    #expect(household(.flat, .admin).canEditPlanDirectly)
    #expect(household(.flat, .reviewer).canEditPlanDirectly)
  }

  @Test func aManagedHouseholdOnlyLetsAdminsEdit() {
    #expect(household(.managed, .admin).canEditPlanDirectly)
    #expect(!household(.managed, .reviewer).canEditPlanDirectly)
  }

  @Test func rolesAreNamedForTheModeTheyAreIn() {
    // "Reviewer" is the API's word and means nothing to a person. In a
    // managed household the honest words are parent and child; in a flat one
    // there is only one kind of member.
    #expect(HouseholdRole.admin.title(in: .managed) == "Parent")
    #expect(HouseholdRole.reviewer.title(in: .managed) == "Child")
    #expect(HouseholdRole.admin.title(in: .flat) == "Member")
    #expect(HouseholdRole.reviewer.title(in: .flat) == "Member")
  }

  @Test func bothModesExplainThemselves() {
    for mode in PlanMode.allCases {
      #expect(!mode.title.isEmpty)
      #expect(!mode.explanation.isEmpty)
      #expect(!mode.icon.isEmpty)
    }
  }

  @Test func dayKeysAreCalendarIndependent() {
    // A device on a Japanese or Buddhist calendar formats "yyyy" as its own
    // era unless the formatter pins one, and the plan's date keys then stop
    // lining up with everybody else's.
    var components = DateComponents()
    components.year = 2026
    components.month = 9
    components.day = 1
    let date = Calendar(identifier: .gregorian).date(from: components)!
    #expect(HouseholdPlanStore.dayString(date) == "2026-09-01")
  }

  @Test func aProposalKnowsWhatKindItIs() throws {
    let json = """
      {"id":"pp_1","action":"remove","day":"2026-09-01","slot":"dinner","recipeId":"r1",
       "title":"Pad thai","thumbUrl":null,"minutes":12,"servings":null,"note":"too spicy",
       "status":"pending","proposedBy":{"userId":"u_2","name":"Sam"},"createdAt":100,
       "decidedAt":null,"decisionNote":""}
      """
    let proposal = try JSONDecoder().decode(PlanProposal.self, from: Data(json.utf8))
    #expect(proposal.isRemoval)
    #expect(proposal.isPending)
    #expect(proposal.proposedBy.name == "Sam")
  }
}

// MARK: - Accounts

struct AccountTests {
  private func account(name: String, email: String, verified: Bool = true) -> PantryAccount {
    PantryAccount(
      id: "u_1", email: email, emailVerified: verified, name: name, avatarUrl: nil,
      hasPassword: true, createdAt: 0)
  }

  @Test func aNamelessAccountFallsBackToTheAddressLocalPart() {
    #expect(account(name: "", email: "sam@example.com").displayName == "sam")
    #expect(account(name: "   ", email: "sam@example.com").displayName == "sam")
    #expect(account(name: "Sam Riley", email: "sam@example.com").displayName == "Sam Riley")
  }

  @Test func theAPIBaseMatchesTheRecipeService() async {
    // `PantryAPI` spells the host out rather than reading it from
    // `RecipeService`, which is main-actor isolated. This is what keeps the
    // two from drifting apart.
    let recipeBase = await MainActor.run { RecipeService.workerBase }
    #expect(PantryAPI.base == recipeBase)
  }

  @Test func aServerErrorKeepsItsOwnWording() {
    let error = PantryAPI.APIError.server(status: 403, message: "confirm your email address first")
    #expect(error.errorDescription == "confirm your email address first")
  }

  @Test func aVerificationRefusalIsItsOwnCase() {
    let error = PantryAPI.APIError.needsVerification("confirm your email address first")
    if case .needsVerification = error {
      #expect(error.errorDescription == "confirm your email address first")
    } else {
      Issue.record("expected .needsVerification")
    }
  }
}

// MARK: - Sharing a recipe in

struct SharedRecipeLinkTests {
  @Test func theCustomSchemeCarriesTheLink() {
    let url = URL(string: "cookery://share?url=https%3A%2F%2Fwww.tiktok.com%2F%40a%2Fvideo%2F1")!
    #expect(SharedRecipeLink.from(url)?.url == "https://www.tiktok.com/@a/video/1")
  }

  @Test func aUniversalLinkCarriesItToo() {
    let url = URL(string: "https://cookery.app/share?url=https%3A%2F%2Fsmittenkitchen.com%2Fx")!
    #expect(SharedRecipeLink.from(url)?.url == "https://smittenkitchen.com/x")
  }

  @Test func aNonHTTPTargetIsRefused() {
    // The server checks this too. Checking it here as well means a
    // `file://` inside the query never becomes a request at all.
    let url = URL(string: "cookery://share?url=file%3A%2F%2F%2Fetc%2Fpasswd")!
    #expect(SharedRecipeLink.from(url) == nil)
  }

  @Test func anUnrelatedURLIsIgnored() {
    #expect(SharedRecipeLink.from(URL(string: "https://example.com/recipes")!) == nil)
    #expect(SharedRecipeLink.from(URL(string: "cookery://share")!) == nil)
  }

  @Test func aLinkInsideACaptionIsFound() {
    // Several social apps share a post as a caption with the link buried in
    // it rather than as a public.url attachment.
    let caption = "Best weeknight dal 🌶️ full recipe https://example.com/dal see you Sunday"
    #expect(SharedRecipeLink.firstURL(in: caption)?.absoluteString == "https://example.com/dal")
    #expect(SharedRecipeLink.firstURL(in: "no link here at all") == nil)
  }
}

// MARK: - Grocery catalogue

struct GroceryCatalogTests {
  private func item(aisle: String) -> GroceryItem {
    GroceryItem(
      id: 1, slug: "whole-milk", name: "whole milk", aisle: aisle,
      category: GroceryItem.Category(slug: "milk", title: "Milk"),
      defaultUnit: "carton", imageUrl: nil, shelfLifeDays: 7, perishable: true)
  }

  @Test func theServersAisleSlugIsTheAppsEnumCase() {
    // Spelt the same on both sides on purpose — see
    // scripts/grocery_taxonomy.py. If this ever fails, the two lists have
    // drifted and every scanned item lands in "Other".
    #expect(item(aisle: "dairyEggs").groceryAisle == .dairyEggs)
    #expect(item(aisle: "meatSeafood").groceryAisle == .meatSeafood)
    #expect(item(aisle: "produce").groceryAisle == .produce)
    #expect(item(aisle: "spices").groceryAisle == .spices)
  }

  @Test func anUnknownAisleFallsBackRatherThanCrashing() {
    #expect(item(aisle: "aisle-we-added-later").groceryAisle == .other)
  }

  @Test func everyAisleCaseIsSpeltInTheTaxonomy() {
    // The other direction: every case the app knows should be a slug the
    // server could send.
    for aisle in GroceryAisle.allCases {
      #expect(item(aisle: aisle.rawValue).groceryAisle == aisle)
    }
  }

  @Test func aProductReadsAsBrandThenName() {
    let product = GroceryProduct(
      gtin: "0012345678905", brand: "Horizon Organic", name: "Organic Whole Milk",
      size: "1 gal", sizeAmount: 1, sizeUnit: "gal", imageUrl: nil)
    #expect(product.display == "Horizon Organic Organic Whole Milk")
    #expect(product.id == "0012345678905")
  }

  @Test func aBrandlessProductStillReads() {
    let product = GroceryProduct(
      gtin: "1", brand: "", name: "Whole Milk", size: nil, sizeAmount: nil,
      sizeUnit: "", imageUrl: nil)
    #expect(product.display == "Whole Milk")
  }
}

// MARK: - Scanning against the catalogue

struct ScanCatalogueTests {
  @Test func aMatchedRowCarriesItsCatalogueItemThroughToThePantry() throws {
    let json = """
      {"items":[{"name":"whole milk","labelText":"Organic Whole Milk","brand":"Horizon",
       "quantity":1,"unit":"carton","confidence":0.95,"matched":true,"itemId":42,
       "itemSlug":"whole-milk","aisle":"dairyEggs","category":"Milk",
       "matchMethod":"product-text","matchConfidence":0.97}],"model":"moondream","ms":800}
      """
    let result = try #require(ScanService.decodeResult(Data(json.utf8)))
    let item = try #require(result.items.first)
    #expect(item.name == "Whole milk")
    #expect(item.catalogItemID == 42)
    #expect(item.labelText == "Organic Whole Milk")
    #expect(item.categoryIcon == GroceryAisle.dairyEggs.icon)
    #expect(result.confident.contains(item.id))
  }

  @Test func anUnmatchedRowIsNeverPreTicked() {
    // The words were read clearly and still named no product anybody sells.
    // That is exactly the row a person should look at before it enters
    // their pantry, whatever the reading confidence says.
    let json = """
      {"items":[{"name":"green glass bottle","labelText":"green glass bottle",
       "quantity":1,"confidence":0.95,"matched":false}],"model":"moondream"}
      """
    let result = ScanService.decodeResult(Data(json.utf8))
    #expect(result?.items.count == 1)
    #expect(result?.confident.isEmpty == true)
    #expect(result?.items.first?.catalogItemID == nil)
  }

  @Test func aRowFromAnOlderDeploymentStillWorks() {
    // No `matched`, no `labelText` — the shape a build deployed before the
    // catalogue existed sends. It must still tick on confidence alone.
    let json = """
      {"items":[{"name":"whole milk","quantity":2,"unit":"carton","confidence":0.9}]}
      """
    let result = ScanService.decodeResult(Data(json.utf8))
    #expect(result?.items.first?.name == "Whole milk")
    #expect(result?.confident.count == 1)
  }

  @Test func catalogueFieldsSurviveAPantryItemRoundTrip() throws {
    var item = PantryItem.stocked(name: "Whole milk", quantity: 1, unit: "carton")
    item.catalogItemID = 42
    item.labelText = "Organic Whole Milk"
    let data = try JSONEncoder().encode(item)
    let decoded = try JSONDecoder().decode(PantryItem.self, from: data)
    #expect(decoded.catalogItemID == 42)
    #expect(decoded.labelText == "Organic Whole Milk")
  }

  @Test func aRowSavedBeforeTheseFieldsExistedStillDecodes() throws {
    // `PantryStore._load` decodes through `try?` and falls back to an empty
    // pantry, so a new field that fails to decode silently erases somebody's
    // food. This is the guard on that.
    let json = """
      {"id":"7A0F6C4E-0000-4000-8000-000000000001","name":"Whole milk",
       "addedAt":800000000,"categoryIcon":"refrigerator.fill","quantity":1}
      """
    let decoded = try JSONDecoder().decode(PantryItem.self, from: Data(json.utf8))
    #expect(decoded.name == "Whole milk")
    #expect(decoded.catalogItemID == nil)
    #expect(decoded.labelText == nil)
  }
}
