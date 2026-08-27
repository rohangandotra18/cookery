import Foundation

@MainActor
final class RecipeService {
  static let shared = RecipeService()
  private init() {}

  /// Recipe source. The Cookery Cloudflare Worker mirrors TheMealDB's JSON shape
  /// exactly, backed by D1, and adds Gutenberg, Wikibooks and all-recipes
  /// corpora.
  ///
  /// Deploy:  cd server/worker && npx wrangler deploy
  private let base = RecipeService.workerBase

  /// Its own session rather than `URLSession.shared`.
  ///
  /// Two settings that matter in a kitchen. `waitsForConnectivity` off with a
  /// short timeout means a phone with one bar fails fast and falls through to
  /// what is on disk, instead of holding a spinner for sixty seconds — the
  /// caches below can nearly always answer. And the URL cache is sized to hold
  /// a session's listings so a repeat request inside its freshness window never
  /// leaves the device at all.
  private let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = 25
    config.waitsForConnectivity = false
    config.requestCachePolicy = .useProtocolCachePolicy
    config.urlCache = URLCache(
      memoryCapacity: 8 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024, diskPath: "cookery-recipes")
    return URLSession(configuration: config)
  }()

  /// The deployed Cookery Worker. Its root serves /filter.php, /lookup.php,
  /// /search.php, and /categories.php in TheMealDB's exact shape.
  ///
  /// Fall back to "https://www.themealdb.com/api/json/v1/1" if the Worker is
  /// ever unavailable — the response shapes are identical.
  static let workerBase = "https://cookery-recipes.ceo-0ee.workers.dev"

  /// How many detail requests may be in flight at once when the batch endpoint
  /// is not available. Enough to hide latency, few enough to stay a polite
  /// client and to keep a phone's radio out of a stall.
  static let detailConcurrency = 8

  /// How many ids one batch request asks for. Bounded so a URL stays a
  /// reasonable length and one failure costs one slice rather than everything.
  static let batchSize = 40

  /// What may appear unescaped in a query *value*. `.urlQueryAllowed` is the
  /// wrong set for that: it permits the characters that structure a query
  /// string — `&`, `=`, `+` — so "mac & cheese" reached the Worker as `s=mac`
  /// plus a bogus parameter, and a `+` came back out of `URLSearchParams` as a
  /// space.
  private static let queryValueAllowed: CharacterSet = {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+")
    return allowed
  }()

  /// Whether the Worker understands `/lookup.php?ids=`.
  ///
  /// Probed once and then remembered, because an older deployment answers
  /// `{"meals":null}` to an unknown parameter — harmlessly, but there is no
  /// point paying for that round trip twice. `nil` means "not yet asked".
  private var supportsBatchLookup: Bool?

  /// A GET that treats an error status as an error.
  ///
  /// The Worker answers failures with a JSON body — `{"error":...}` — that the
  /// lenient response types happily decode as "no meals". Without this check a
  /// transient 500 while browsing became a *fresh, empty* cached listing served
  /// for the next 24 hours, and the stale-listing fallback never ran because
  /// nothing threw. Throwing here routes every caller into its catch block,
  /// where yesterday's data is.
  private func fetch(_ url: URL) async throws -> Data {
    let (data, response) = try await session.data(from: url)
    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      throw URLError(.badServerResponse)
    }
    return data
  }

  // MARK: - Listings

  func meals(in category: String) async throws -> [RecipeSummary] {
    let key = "cat:\(category.lowercased())"
    if let cached = RecipeCache.shared.listing(key) { return cached }
    guard
      let encoded = category.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
      let url = URL(string: "\(base)/filter.php?c=\(encoded)")
    else { throw URLError(.badURL) }
    do {
      let data = try await fetch(url)
      let resp = try JSONDecoder().decode(MealListResponse.self, from: data)
      let result = resp.meals ?? []
      RecipeCache.shared.store(listing: result, for: key)
      return result
    } catch {
      // Yesterday's list beats an empty Cook tab.
      if let stale = RecipeCache.shared.staleListing(key) { return stale }
      throw error
    }
  }

  func meals(usingIngredient ingredient: String) async -> [RecipeSummary] {
    let key = "ing:\(ingredient.lowercased())"
    if let cached = RecipeCache.shared.listing(key) { return cached }
    let slug = ingredient.replacingOccurrences(of: " ", with: "_")
    guard
      let encoded = slug.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
      let url = URL(string: "\(base)/filter.php?i=\(encoded)")
    else { return [] }
    do {
      let data = try await fetch(url)
      let resp = try JSONDecoder().decode(MealListResponse.self, from: data)
      let result = resp.meals ?? []
      RecipeCache.shared.store(listing: result, for: key)
      return result
    } catch {
      return RecipeCache.shared.staleListing(key) ?? []
    }
  }

  func search(query: String) async -> [RecipeSummary] {
    (try? await searchThrowing(query: query)) ?? []
  }

  /// The throwing spelling, for callers that need "unreachable" kept apart
  /// from "found nothing": both used to come back as `[]`, and the picker's
  /// empty state blamed the household's allergies for a dead connection.
  func searchThrowing(query: String) async throws -> [RecipeSummary] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = "search:\(trimmed.lowercased())"
    if let cached = RecipeCache.shared.listing(key) { return cached }
    guard !trimmed.isEmpty,
      let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
      let url = URL(string: "\(base)/search.php?s=\(encoded)")
    else { return [] }
    do {
      let data = try await fetch(url)
      let resp = try JSONDecoder().decode(MealDetailResponse.self, from: data)
      // Search returns whole meals. Banking the details as well as the
      // summaries means opening a search hit costs nothing — the old code threw
      // the bodies away and fetched each one again a tap later.
      let details = (resp.meals ?? []).map(RecipeDetail.init(from:)).filter { !$0.id.isEmpty }
      RecipeCache.shared.store(details)
      let result = details.map {
        RecipeSummary(id: $0.id, name: $0.name, thumbnailURL: $0.thumbnailURL)
      }
      RecipeCache.shared.store(listing: result, for: key)
      return result
    } catch {
      if let stale = RecipeCache.shared.staleListing(key) { return stale }
      throw error
    }
  }

  // MARK: - Details

  /// One recipe.
  ///
  /// Answered from the user's saved copy first, then the cache, then the
  /// network — in that order, because a starred recipe should open with no
  /// spinner even on a phone in aeroplane mode.
  func detail(id: String) async throws -> RecipeDetail {
    if let saved = savedCopy(id: id) { return saved }
    if let cached = RecipeCache.shared.detail(id: id) { return cached }
    let detail = try await lookup(id: id)
    RecipeCache.shared.store(detail)
    return detail
  }

  /// The saved copy, and the yield it may be missing.
  ///
  /// A saved recipe is a promise, not a cache: nothing expires it and nothing
  /// refreshes it. So a recipe starred or planned before the corpus knew its
  /// yield answers `servings == nil` for ever, and `baseServings` goes on
  /// saying four — a recipe for two, doubled, stays broken for exactly the
  /// recipes the user cares most about. Cached rows self-heal after a
  /// fortnight; these never did.
  ///
  /// The saved copy is still what is returned, immediately, because that is
  /// what the store is FOR. The refetch happens behind it and lands in the
  /// cache, which is read in front of a yield-less saved copy from here on.
  private func savedCopy(id: String) -> RecipeDetail? {
    guard let saved = SavedRecipeStore.shared.detail(id: id) else { return nil }
    guard saved.servings == nil else { return saved }
    if let refreshed = RecipeCache.shared.detail(id: id), refreshed.servings != nil {
      return refreshed
    }
    refreshYield(id: id)
    return saved
  }

  /// Ids already refetched for a yield this session.
  ///
  /// Plenty of sources genuinely never state one, and those must not be asked
  /// again every time the recipe is opened. The id goes in before the request
  /// goes out, so a failed attempt does not retry either — the next launch is
  /// soon enough.
  private var yieldRefetched: Set<String> = []

  /// Refetches a saved recipe that has no yield, in the background.
  ///
  /// Never blocks the caller and never fails it: the saved copy is what an
  /// offline kitchen has, and it has to keep opening whatever the network is
  /// doing.
  private func refreshYield(id: String) {
    guard !id.isEmpty, yieldRefetched.insert(id).inserted else { return }
    Task {
      guard let fresh = try? await self.lookup(id: id), fresh.servings != nil else { return }
      RecipeCache.shared.store(fresh)
      // And the saved copy itself, or the healing lasts only as long as the
      // cache entry and the recipe goes back to being scaled from four.
      SavedRecipeStore.shared.refresh(fresh)
    }
  }

  /// One recipe off the network, with no cache in front of it.
  private func lookup(id: String) async throws -> RecipeDetail {
    guard let url = URL(string: "\(base)/lookup.php?i=\(id)") else { throw URLError(.badURL) }
    let data = try await fetch(url)
    let resp = try JSONDecoder().decode(MealDetailResponse.self, from: data)
    guard let raw = resp.meals?.first else { throw URLError(.badServerResponse) }
    let detail = RecipeDetail(from: raw)
    guard !detail.id.isEmpty else { throw URLError(.badServerResponse) }
    return detail
  }

  /// Many recipes, as few round trips as possible.
  ///
  /// This is the hot path and it used to be a `for` loop with an `await` in it.
  /// Ranking a pantry wants dozens of recipe bodies; at roughly a quarter of a
  /// second each, serially, Cook took the better part of twenty seconds to draw
  /// its first row, every time it was opened.
  ///
  /// Now: what is already on the device costs nothing, the rest goes out in
  /// batches of `batchSize` through one request each, and if the Worker is an
  /// older deployment that does not know `ids=`, the fallback is a bounded
  /// parallel fan-out rather than a queue. Returned in the order asked for,
  /// which matters because that order is the ranking's candidate order.
  func details(ids: [String]) async -> [RecipeDetail] {
    var resolved: [String: RecipeDetail] = [:]
    var missing: [String] = []
    var seen = Set<String>()
    for id in ids where !id.isEmpty && seen.insert(id).inserted {
      if let saved = savedCopy(id: id) {
        resolved[id] = saved
      } else if let cached = RecipeCache.shared.detail(id: id) {
        resolved[id] = cached
      } else {
        missing.append(id)
      }
    }

    if !missing.isEmpty {
      let fetched = await fetchMissing(missing)
      RecipeCache.shared.store(fetched)
      for detail in fetched { resolved[detail.id] = detail }
    }

    return ids.compactMap { resolved[$0] }
  }

  /// Batch first, one-by-one as a fallback.
  private func fetchMissing(_ ids: [String]) async -> [RecipeDetail] {
    if supportsBatchLookup != false {
      let slices = stride(from: 0, to: ids.count, by: Self.batchSize).map {
        Array(ids[$0..<min($0 + Self.batchSize, ids.count)])
      }
      // Probe on the first slice alone. Fanning every slice out at once against
      // a Worker that does not support batching would waste a request per
      // slice before anything learned that.
      guard let probe = slices.first else { return [] }
      guard let first = await batchLookup(probe) else {
        // The request itself failed. A timeout in a dead spot says nothing
        // about what the Worker supports, so the question stays open and only
        // this call falls back — latching false here cost a whole session of
        // one-request-per-recipe over one bar of signal at launch.
        return await parallelLookup(ids)
      }
      // A decoded empty answer is ambiguous while support is still unknown:
      // either the Worker predates `ids=`, or a reseed dropped every probed id
      // from the corpus — `warmSavedRecipes` at launch asks for exactly the
      // ids a reseed orphans. The singles fallback settles it: a recipe found
      // one at a time that the batch claimed not to exist proves the parameter
      // was ignored. If the singles find nothing either, the ids were simply
      // gone, and the question stays open for the next pass. Once a batch has
      // worked, an empty one just means the corpus does not hold those ids.
      if first.isEmpty, supportsBatchLookup == nil {
        let singles = await parallelLookup(ids)
        let probed = Set(probe)
        if singles.contains(where: { probed.contains($0.id) }) {
          supportsBatchLookup = false
        }
        return singles
      } else if first.isEmpty {
        return await parallelLookup(ids)
      } else {
        supportsBatchLookup = true
        var out = first
        if slices.count > 1 {
          let rest = await withTaskGroup(of: [RecipeDetail].self) { group in
            for slice in slices.dropFirst() {
              // A failed slice yields nothing here; its ids fall through to
              // the straggler pass below and are found one at a time.
              group.addTask { await self.batchLookup(slice) ?? [] }
            }
            var gathered: [RecipeDetail] = []
            for await batch in group { gathered.append(contentsOf: batch) }
            return gathered
          }
          out.append(contentsOf: rest)
        }
        // A batch that came back short — an id the corpus no longer holds —
        // still leaves the rest to find one at a time.
        let found = Set(out.map(\.id))
        let stragglers = ids.filter { !found.contains($0) }
        if !stragglers.isEmpty {
          out.append(contentsOf: await parallelLookup(stragglers))
        }
        return out
      }
    }
    return await parallelLookup(ids)
  }

  /// `/lookup.php?ids=a,b,c`. The two failure shapes are kept apart because
  /// the probe in `fetchMissing` reads them differently: `nil` means the
  /// request itself failed and nothing was learned about the Worker, while
  /// `[]` is a decoded `{"meals":null}` — what an older deployment answers to
  /// the unknown parameter, and also what the current one answers when none of
  /// the asked-for ids are in the corpus. The caller re-asks one at a time
  /// either way, so a wrong guess costs latency and never correctness.
  private func batchLookup(_ ids: [String]) async -> [RecipeDetail]? {
    let joined = ids.joined(separator: ",")
    guard let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
      let url = URL(string: "\(base)/lookup.php?ids=\(encoded)")
    else { return nil }
    do {
      let data = try await fetch(url)
      let resp = try JSONDecoder().decode(MealDetailResponse.self, from: data)
      return (resp.meals ?? []).map(RecipeDetail.init(from:)).filter { !$0.id.isEmpty }
    } catch {
      return nil
    }
  }

  /// Bounded fan-out: `detailConcurrency` requests in flight, refilled as each
  /// finishes. An unbounded group over 300 ids is how a phone's connection
  /// pool starts timing out requests it has not sent yet.
  private func parallelLookup(_ ids: [String]) async -> [RecipeDetail] {
    guard !ids.isEmpty else { return [] }
    return await withTaskGroup(of: RecipeDetail?.self) { group in
      var index = 0
      let window = min(Self.detailConcurrency, ids.count)
      while index < window {
        let id = ids[index]
        group.addTask { try? await self.detail(id: id) }
        index += 1
      }
      var out: [RecipeDetail] = []
      out.reserveCapacity(ids.count)
      for await result in group {
        if let result { out.append(result) }
        if index < ids.count {
          let id = ids[index]
          group.addTask { try? await self.detail(id: id) }
          index += 1
        }
      }
      return out
    }
  }

  /// The categories the legacy listing endpoint is fetched by, one
  /// `/filter.php?c=` call each. Only `allMeals` reads this — the app's
  /// browsing vocabulary is the catalogue's facets (`/v2/categories`), which
  /// mirror this list — so it is a detail of the legacy client, not a
  /// taxonomy. Order matters: it is the order `allMeals` dedups across, so a
  /// recipe in two categories is attributed to the earlier one.
  ///
  /// `Dessert` and `Baking` exist because an audit found the corpus had no
  /// bucket for either and the classifier's last resort filed 28,472
  /// desserts and 5,859 breads as vegetarian main courses — so somebody
  /// browsing Vegetarian for dinner was handed cookies. Every recipe is
  /// classified into one of these by the loaders (see
  /// scripts/recipe_category.py and classifyRecipe in the Worker), so there
  /// is no "uncategorized" bucket.
  private static let legacyCategories = [
    "Chicken", "Beef", "Seafood", "Pasta", "Vegetarian", "Vegan", "Breakfast", "Pork", "Lamb",
    "Dessert", "Baking", "Side", "Starter",
  ]

  func allMeals() async -> [RecipeSummary] {
    let batches = await withTaskGroup(of: (Int, [RecipeSummary]).self) { group in
      for (offset, cat) in Self.legacyCategories.enumerated() {
        group.addTask { (offset, (try? await self.meals(in: cat)) ?? []) }
      }
      var gathered: [(Int, [RecipeSummary])] = []
      for await batch in group { gathered.append(batch) }
      return gathered.sorted { $0.0 < $1.0 }.map(\.1)
    }
    // Sorted back into category order before dedup. A task group yields in
    // completion order, so without this the same pantry produced a differently
    // ordered list on every refresh purely because of which request finished
    // first — and the Cook list visibly reshuffled under the user's thumb.
    var seen = Set<String>()
    var all: [RecipeSummary] = []
    for batch in batches {
      for item in batch where seen.insert(item.id).inserted { all.append(item) }
    }
    return all
  }

  // MARK: - Ranking

  /// Recipes to cook from what is on the shelf, best first.
  func rankedForPantry(_ pantry: [PantryItem], limit: Int = 24) async -> [RankedRecipe] {
    let inStock = pantry.filter { !$0.isOut }
    let names = inStock.map { PantryStore.normalize($0.name) }
    guard !names.isEmpty else { return [] }

    let candidates = await candidateSummaries(inStock: inStock, limit: limit)
    guard !candidates.isEmpty else { return [] }

    let expiring = Set(
      inStock.filter {
        switch $0.expiryStatus {
        case .warning, .critical, .expired: true
        default: false
        }
      }.map { PantryStore.normalize($0.name) })

    // Household screening. Allergens are a hard filter — a recipe someone
    // reacts to must not reach Cook, the meal plan, or the grocery list.
    // Diets are recorded and badged instead, so the cook can still adapt one.
    let profile = HouseholdProfile.shared
    let allergens = profile.allAllergens
    let diets = profile.activeDiets

    // Allergen filtering removes recipes, so ask for a wider slice and stop
    // once `limit` survive — otherwise a peanut-heavy pantry returns a short
    // list. Fetching the pool is now one batched round trip rather than one
    // request per recipe, so a wide slice is affordable.
    let poolSize = allergens.isEmpty ? limit * 3 : limit * 5
    let pool = Array(candidates.prefix(poolSize))
    let details = await self.details(ids: pool.map(\.id))
    let byID = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    var ranked: [RankedRecipe] = []
    ranked.reserveCapacity(min(pool.count, limit))
    for summary in pool {
      if ranked.count >= limit { break }
      guard let detail = byID[summary.id] else {
        // Without ingredients we cannot clear it against allergies. Showing an
        // unscreened recipe to an allergic household is the one failure worth
        // avoiding, so skip it rather than render a loading row.
        if allergens.isEmpty {
          ranked.append(RankedRecipe(id: summary.id, summary: summary, haveCount: -1, totalCount: 0))
        }
        continue
      }
      if DietaryScreen.isBlocked(detail, allergens: allergens) { continue }
      let score = PantryStore.shared.matchScore(for: detail.ingredients, pantry: names)
      let essential = PantryStore.shared.essentialScore(for: detail.ingredients, pantry: names)
      let expiringUsed = detail.ingredients.count { ing in
        let recipeItem = PantryStore.normalize(ing.name)
        return expiring.contains {
          PantryStore.ingredientMatches(pantryItem: $0, recipeItem: recipeItem)
        }
      }
      ranked.append(
        RankedRecipe(
          id: summary.id,
          summary: summary,
          haveCount: score.have,
          totalCount: score.total,
          prefersExpiring: expiringUsed > 0,
          expiringUsedCount: expiringUsed,
          essentialHave: essential.have,
          essentialTotal: essential.total,
          dietConflicts: DietaryScreen.dietConflicts(detail, diets: diets),
          // Free: the body is already in hand, and `details(ids:)` reads the
          // saved copy and then the cache before it touches the network. This
          // is what puts a time on the search results and on both picker
          // paths, which had none.
          minutes: detail.minutes
        ))
    }

    return RankedRecipe.ordered(ranked)
  }

  /// The recipes worth scoring, in the order they are worth scoring in.
  ///
  /// Three changes from what this used to be. It seeds from more of the pantry
  /// than the first eight rows, it prefers the food that is about to go off
  /// when choosing which items to seed from, and it collects the per-seed
  /// results **in seed order** rather than in whichever order the network
  /// happened to answer — so the same pantry produces the same list twice
  /// running.
  private func candidateSummaries(inStock: [PantryItem], limit: Int) async -> [RecipeSummary] {
    // Food that has to be used first makes the best seed, then bigger-ticket
    // items; salt is a poor seed because half the corpus contains it.
    let seeds = Array(
      inStock
        .sorted { a, b in
          let aUrgent = a.expiryStatus.isPressing
          let bUrgent = b.expiryStatus.isPressing
          if aUrgent != bUrgent { return aUrgent }
          let aStaple = PantryStore.isCommonStaple(PantryStore.normalize(a.name))
          let bStaple = PantryStore.isCommonStaple(PantryStore.normalize(b.name))
          if aStaple != bStaple { return !aStaple }
          return a.name < b.name
        }
        .prefix(14))

    let batches = await withTaskGroup(of: (Int, [RecipeSummary]).self) { group in
      for (offset, item) in seeds.enumerated() {
        let normalized = PantryStore.normalize(item.name)
        group.addTask { (offset, await self.meals(usingIngredient: normalized)) }
      }
      var gathered: [(Int, [RecipeSummary])] = []
      for await batch in group { gathered.append(batch) }
      return gathered.sorted { $0.0 < $1.0 }.map(\.1)
    }

    // Round-robin across the seeds rather than draining the first one.
    // Concatenating meant a pantry with chicken in it produced a Cook tab that
    // was three hundred chicken dishes and nothing else, however wide the
    // pool got.
    var seen = Set<String>()
    var candidates: [RecipeSummary] = []
    var cursor = 0
    var exhausted = false
    while !exhausted {
      exhausted = true
      for batch in batches where cursor < batch.count {
        exhausted = false
        let summary = batch[cursor]
        if seen.insert(summary.id).inserted { candidates.append(summary) }
      }
      cursor += 1
      if candidates.count >= limit * 6 { break }
    }

    if candidates.count < 8 {
      for extra in await allMeals() where seen.insert(extra.id).inserted {
        candidates.append(extra)
        if candidates.count >= 40 { break }
      }
    }
    return candidates
  }

  /// Recipes matching a search term, screened for household allergies and
  /// badged with any diet conflicts. Backs the meal-plan recipe picker.
  ///
  /// Nil when the library could not be reached and no cache could answer —
  /// distinct from `[]`, which means the library answered and screening left
  /// nothing. The picker words its empty state off that difference.
  func screenedSearch(query: String, limit: Int = 30) async -> [RankedRecipe]? {
    guard let summaries = try? await searchThrowing(query: query) else { return nil }
    return await screened(summaries: summaries, limit: limit)
  }

  /// Recipes in one of the catalogue's course categories — the same
  /// vocabulary the Recipes tab filters by — screened the same way. Nil, as
  /// above, means unreachable rather than empty.
  ///
  /// One page of 100 (the server's cap) is the pool: screening trims it to
  /// `limit`, and the browse call both answers from and refills the
  /// catalogue's disk cache, so a course visited once still lists offline.
  func screenedCourse(_ slug: String, limit: Int = 30) async -> [RankedRecipe]? {
    var filter = RecipeFilter()
    filter.course = [slug]
    let recipes: [CatalogRecipe]
    do {
      recipes = try await RecipeCatalog.shared.browse(filter, limit: 100).recipes
    } catch {
      let cached = RecipeCatalog.shared.cachedFirstPage(filter)
      guard !cached.isEmpty else { return nil }
      recipes = cached
    }
    let summaries = recipes.map {
      RecipeSummary(id: $0.id, name: $0.name, thumbnailURL: $0.thumbUrl.flatMap(URL.init(string:)))
    }
    return await screened(summaries: summaries, limit: limit)
  }

  /// Shared screening + pantry scoring for picker lists.
  private func screened(summaries: [RecipeSummary], limit: Int) async -> [RankedRecipe] {
    let profile = HouseholdProfile.shared
    let allergens = profile.allAllergens
    let diets = profile.activeDiets
    let pantry = PantryStore.shared.normalizedNames()

    // Same batched fetch as ranking. This loop, too, used to `await` one
    // recipe at a time — the picker took as long to fill as Cook did.
    let pool = Array(summaries.prefix(allergens.isEmpty ? limit * 2 : limit * 4))
    let details = await self.details(ids: pool.map(\.id))
    let byID = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    var out: [RankedRecipe] = []
    out.reserveCapacity(min(pool.count, limit))
    for summary in pool {
      if out.count >= limit { break }
      guard let detail = byID[summary.id] else { continue }
      if DietaryScreen.isBlocked(detail, allergens: allergens) { continue }
      let score = PantryStore.shared.matchScore(for: detail.ingredients, pantry: pantry)
      let essential = PantryStore.shared.essentialScore(for: detail.ingredients, pantry: pantry)
      out.append(
        RankedRecipe(
          id: summary.id,
          summary: summary,
          haveCount: score.have,
          totalCount: score.total,
          essentialHave: essential.have,
          essentialTotal: essential.total,
          dietConflicts: DietaryScreen.dietConflicts(detail, diets: diets),
          // The body is already fetched to screen it, so this costs nothing.
          // It serves the Recipes tab's search and both picker paths, none of
          // which showed a time at all.
          minutes: detail.minutes
        ))
    }
    return out
  }

  // MARK: - Warming

  /// Pulls the recipes the user has committed to onto the device.
  ///
  /// Called at launch. A dish on the plan is one the user intends to cook this
  /// week, quite possibly standing in a kitchen with the phone on a shelf and
  /// one bar of signal, so its method is fetched while there is a connection to
  /// fetch it with and written where `detail(id:)` looks first.
  ///
  /// Also the moment saved copies are tidied: a recipe that is neither starred
  /// nor on the plan any more stops being kept.
  func warmSavedRecipes() async {
    let planned = MealPlanStore.shared.loadAll()
    let plannedIDs = Set(planned.map(\.recipeID).filter { !$0.isEmpty })
    SavedRecipeStore.shared.prune(plannedIDs: plannedIDs)

    let missing = plannedIDs.filter { SavedRecipeStore.shared.detail(id: $0) == nil }
    guard !missing.isEmpty else { return }
    let fetched = await details(ids: Array(missing))
    for detail in fetched {
      SavedRecipeStore.shared.keepScheduled(detail)
    }
  }
}
