import Foundation

/// How a cook time is written, in one place.
///
/// It used to live on `CatalogRecipe` alone, which is why only one list in the
/// app ever showed a time: every other list carries a different type, and none
/// of them had a spelling of their own to fall back on.
enum RecipeTime {
  static func label(_ minutes: Int?) -> String? {
    guard let minutes, minutes > 0 else { return nil }
    if minutes < 60 { return "\(minutes) min" }
    let hours = minutes / 60
    let rest = minutes % 60
    return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
  }
}

// MARK: - Wire types

/// One recipe as a listing row. Everything a card shows and nothing more —
/// a category page is hundreds of these, and the body of a recipe is
/// kilobytes that would be thrown away.
struct CatalogRecipe: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var name: String
  var thumbUrl: String?
  var course: String
  var cuisine: String
  var minutes: Int?
  var servings: Int?
  var ingredientCount: Int
  var rating: Double?
  var ratingCount: Int
  var score: Double
  var origin: String
  var source: String
  /// The recipe's video, when the source had one.
  ///
  /// Optional, and that is the whole safety story for the pages already
  /// written to disk. `RecipeSummary` had to hand-write a decoder because its
  /// thumbnail arrives as `""` and an *optional* `URL` routed through
  /// `decodeIfPresent` still throws on an empty string, failing the whole
  /// array. Nothing of the sort can happen here: this is a `String?`, the
  /// synthesized decoder reads it with `decodeIfPresent`, and a cached page
  /// written before this field existed simply has no key and decodes to nil.
  /// The Worker sends null rather than `""` for the same reason — see
  /// `summary()` in `server/worker/src/recipes.js`.
  var youtubeUrl: String?

  /// True when there is a video to watch. Empty strings are not videos: the
  /// column is `''` for most of the corpus, and older Workers send it through.
  var hasVideo: Bool { !(youtubeUrl ?? "").isEmpty }

  /// True for a recipe somebody shared in from a link rather than one from
  /// the seeded corpus. The card marks these, because "my sister sent this"
  /// is a different kind of trust from "it came with the app".
  var isShared: Bool { origin == "social" }

  var timeLabel: String? { RecipeTime.label(minutes) }
}

struct CatalogCategory: Codable, Identifiable, Hashable, Sendable {
  var slug: String
  var title: String
  var icon: String
  var count: Int

  var id: String { slug }
}

struct CatalogFacet: Codable, Identifiable, Hashable, Sendable {
  var facet: String
  var categories: [CatalogCategory]

  var id: String { facet }

  var title: String {
    switch facet {
    case "course": "Dish"
    case "cuisine": "Cuisine"
    case "diet": "Diet"
    case "method": "How it's made"
    case "time": "Time"
    case "occasion": "Occasion"
    default: facet.capitalized
    }
  }
}

struct CatalogIngredient: Codable, Hashable, Sendable {
  var position: Int
  var name: String
  var measure: String
  var itemId: Int?
}

struct CatalogAspectTally: Codable, Hashable, Sendable {
  var aspect: String
  var liked: Int
  var disliked: Int
}

struct MyRating: Codable, Hashable, Sendable {
  var score: Int
  var liked: [String]
  var disliked: [String]
  var note: String
  var wouldCookAgain: Bool?
  var updatedAt: Int
}

struct CatalogRecipeDetail: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var name: String
  var thumbUrl: String?
  var course: String
  var cuisine: String
  var minutes: Int?
  var servings: Int?
  var ingredientCount: Int
  var rating: Double?
  var ratingCount: Int
  var score: Double
  var origin: String
  var source: String
  var instructions: String
  var youtubeUrl: String?
  var tags: [String]
  var visibility: String
  var submittedBy: String?
  var createdAt: Int
  var facets: [String: [CatalogFacetValue]]
  var ingredients: [CatalogIngredient]
  var aspects: [CatalogAspectTally]
  var myRating: MyRating?
}

struct CatalogFacetValue: Codable, Hashable, Sendable {
  var slug: String
  var title: String
}

/// What the user has narrowed the catalogue to.
///
/// Every facet is a set rather than a single value, because the API ORs
/// within a facet and ANDs across them: "vegan or vegetarian, Indian or
/// Thai, under 30 minutes" is one query.
struct RecipeFilter: Equatable, Hashable, Sendable {
  var course: Set<String> = []
  var cuisine: Set<String> = []
  var diet: Set<String> = []
  var method: Set<String> = []
  var time: Set<String> = []
  var occasion: Set<String> = []
  var maxMinutes: Int?
  var maxIngredients: Int?
  var ingredients: Set<String> = []
  var sort: Sort = .best

  enum Sort: String, CaseIterable, Sendable {
    case best, popular, quick, simple, new, name

    var title: String {
      switch self {
      case .best: "Best rated"
      case .popular: "Most rated"
      case .quick: "Quickest"
      case .simple: "Fewest ingredients"
      case .new: "Newest"
      case .name: "A to Z"
      }
    }
  }

  var isEmpty: Bool {
    course.isEmpty && cuisine.isEmpty && diet.isEmpty && method.isEmpty
      && time.isEmpty && occasion.isEmpty && ingredients.isEmpty
      && maxMinutes == nil && maxIngredients == nil
  }

  var activeCount: Int {
    course.count + cuisine.count + diet.count + method.count + time.count
      + occasion.count + ingredients.count
      + (maxMinutes == nil ? 0 : 1) + (maxIngredients == nil ? 0 : 1)
  }

  subscript(facet: String) -> Set<String> {
    get {
      switch facet {
      case "course": course
      case "cuisine": cuisine
      case "diet": diet
      case "method": method
      case "time": time
      case "occasion": occasion
      default: []
      }
    }
    set {
      switch facet {
      case "course": course = newValue
      case "cuisine": cuisine = newValue
      case "diet": diet = newValue
      case "method": method = newValue
      case "time": time = newValue
      case "occasion": occasion = newValue
      default: break
      }
    }
  }

  func toggling(_ facet: String, _ slug: String) -> RecipeFilter {
    var copy = self
    var values = copy[facet]
    if values.contains(slug) { values.remove(slug) } else { values.insert(slug) }
    copy[facet] = values
    return copy
  }

  var queryItems: [URLQueryItem] {
    var items: [URLQueryItem] = []
    for facet in ["course", "cuisine", "diet", "method", "time", "occasion"] {
      let values = self[facet]
      if !values.isEmpty {
        items.append(URLQueryItem(name: facet, value: values.sorted().joined(separator: ",")))
      }
    }
    if !ingredients.isEmpty {
      items.append(URLQueryItem(name: "ingredient", value: ingredients.sorted().joined(separator: ",")))
    }
    if let maxMinutes { items.append(URLQueryItem(name: "maxMinutes", value: String(maxMinutes))) }
    if let maxIngredients {
      items.append(URLQueryItem(name: "maxIngredients", value: String(maxIngredients)))
    }
    items.append(URLQueryItem(name: "sort", value: sort.rawValue))
    return items
  }

  /// A stable cache key. The query items are already sorted within each
  /// facet, so two filters that mean the same thing produce the same key
  /// and share a cached page.
  var cacheKey: String {
    queryItems.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
  }
}

// MARK: - The client

/// The recipe database, as the app talks to it.
///
/// This replaced a set of calls shaped like TheMealDB's — one category
/// axis, no filters that compose, no sort, and a page-2 that cost as much
/// as page 40. What it gains:
///
///   * Facets that compose. Six axes, ORed within and ANDed across.
///   * Sorts that mean something, including a Wilson-bounded "best rated"
///     that a single five-star rating cannot game.
///   * Keyset paging. The cursor names the last row rather than counting
///     from the start, so scrolling stays flat instead of getting slower.
///
/// Listings are cached in memory per (filter, cursor) for the session, and
/// the first page of each filter is also written to disk, so a cold launch
/// in a kitchen with no signal still has something to show.
@MainActor
@Observable
final class RecipeCatalog {
  static let shared = RecipeCatalog()
  private init() {}

  private(set) var facets: [CatalogFacet] = RecipeCatalog.loadDiskFacets()
  private(set) var isLoadingFacets = false

  /// The one facet fetch of the session. Kept so concurrent callers await
  /// the same request instead of the second one proceeding with an empty
  /// list — the Plan picker builds its category strip from `facets`, and
  /// "still fetching" must not read as "no categories".
  private var facetsFetch: Task<Void, Never>?

  /// One page of results plus where the next one starts.
  struct Page: Sendable {
    var recipes: [CatalogRecipe]
    var nextCursor: String?
  }

  private struct BrowseResponse: Decodable {
    var recipes: [CatalogRecipe]
    var nextCursor: String?
  }
  private struct FacetsResponse: Decodable { var facets: [CatalogFacet] }

  private var pageCache: [String: Page] = [:]

  /// First pages, on disk, for a cold launch with no signal.
  ///
  /// A separate store from `RecipeCache` rather than a new column in it:
  /// that cache holds TheMealDB-shaped summaries with its own eviction and
  /// its own tests, and widening it to hold a second row shape would put
  /// two formats in one file for no gain. This one is small, keyed by the
  /// filter, and capped.
  private static let diskKey = "catalog_pages_v1"
  private static let diskCapacity = 24
  private var diskPages: [String: [CatalogRecipe]] = RecipeCatalog.loadDiskPages()

  private static func loadDiskPages() -> [String: [CatalogRecipe]] {
    guard let data = FileStore.read(key: diskKey),
          let decoded = try? JSONDecoder().decode([String: [CatalogRecipe]].self, from: data)
    else { return [:] }
    return decoded
  }

  private func rememberOnDisk(_ recipes: [CatalogRecipe], for key: String) {
    guard !recipes.isEmpty else { return }
    diskPages[key] = Array(recipes.prefix(40))
    if diskPages.count > Self.diskCapacity {
      // No access times kept: a page is 40 short rows, and an arbitrary
      // eviction here costs one refetch. Tracking recency would cost a
      // write on every read.
      for key in diskPages.keys.shuffled().prefix(diskPages.count - Self.diskCapacity) {
        diskPages[key] = nil
      }
    }
    if let data = try? JSONEncoder().encode(diskPages) {
      FileStore.writeAsync(data, key: Self.diskKey)
    }
  }

  // MARK: Categories

  /// The last facet list the server sent, on disk. The facets are the app's
  /// browsing vocabulary — the filter sheet's sections and the Plan picker's
  /// category strip — and a vocabulary that vanishes because the launch
  /// happened in a kitchen with no signal leaves both with nothing to offer.
  private static let facetsDiskKey = "catalog_facets_v1"

  private static func loadDiskFacets() -> [CatalogFacet] {
    guard let data = FileStore.read(key: facetsDiskKey),
          let decoded = try? JSONDecoder().decode([CatalogFacet].self, from: data)
    else { return [] }
    return decoded
  }

  /// The facet list, fetched once per session.
  ///
  /// It changes only when somebody reseeds the corpus, and every screen
  /// that shows a filter row needs it, so later calls inside a session are
  /// answered from memory rather than from the network. Until the fetch
  /// lands, `facets` holds the last list the server ever sent (from disk),
  /// so an offline launch still has the vocabulary. Only a fetch that fails
  /// with nothing on disk either is retried on the next call.
  func loadFacets(force: Bool = false) async {
    if force { facetsFetch = nil }
    let task: Task<Void, Never>
    if let running = facetsFetch {
      task = running
    } else {
      task = Task {
        isLoadingFacets = true
        defer { isLoadingFacets = false }
        // An empty facet list is never written over a real one: the server
        // answering `{"facets":[]}` would be a reseed gone wrong, and
        // blanking the app's whole browsing vocabulary over it helps nobody.
        if let response = try? await PantryAPI.send(
          "GET", "/v2/categories", as: FacetsResponse.self),
          !response.facets.isEmpty
        {
          facets = response.facets
          if let data = try? JSONEncoder().encode(response.facets) {
            FileStore.writeAsync(data, key: Self.facetsDiskKey)
          }
        }
      }
      facetsFetch = task
    }
    await task.value
    // A fetch that failed with nothing on disk either leaves the question
    // open, so the next call retries rather than remembering a blank
    // vocabulary for the whole session.
    if facets.isEmpty, facetsFetch == task { facetsFetch = nil }
  }

  func categories(in facet: String) -> [CatalogCategory] {
    facets.first { $0.facet == facet }?.categories ?? []
  }

  func title(of facet: String, slug: String) -> String {
    categories(in: facet).first { $0.slug == slug }?.title ?? slug.capitalized
  }

  // MARK: Browsing

  func browse(_ filter: RecipeFilter, cursor: String? = nil, limit: Int = 40) async throws -> Page {
    let key = "\(filter.cacheKey)|\(cursor ?? "")|\(limit)"
    if let cached = pageCache[key] { return cached }

    var query = filter.queryItems
    query.append(URLQueryItem(name: "limit", value: String(limit)))
    if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }

    let response: BrowseResponse = try await PantryAPI.send(
      "GET", "/v2/recipes", query: query, token: AccountStore.shared.sessionToken,
      as: BrowseResponse.self)
    let page = Page(recipes: response.recipes, nextCursor: response.nextCursor)
    pageCache[key] = page
    if cursor == nil { rememberOnDisk(page.recipes, for: filter.cacheKey) }
    return page
  }

  /// The last first page seen for this filter, from disk. Empty when this
  /// filter has never been loaded on this device.
  func cachedFirstPage(_ filter: RecipeFilter) -> [CatalogRecipe] {
    diskPages[filter.cacheKey] ?? []
  }

  // MARK: Detail

  func detail(_ id: String) async throws -> CatalogRecipeDetail {
    // Never cached across sessions: the body carries `myRating`, which is
    // per-person and changes the moment they rate it.
    try await PantryAPI.send(
      "GET", "/v2/recipes/\(id)", token: AccountStore.shared.sessionToken,
      as: CatalogRecipeDetail.self)
  }

  /// Drop the memory cache. Called after a rating or an import, both of
  /// which change what a listing should say.
  func invalidate() {
    pageCache.removeAll()
  }
}
