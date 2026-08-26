import Foundation

/// A canonical grocery item: what a shopper calls the food, brand-free.
struct GroceryItem: Codable, Identifiable, Hashable, Sendable {
  struct Category: Codable, Hashable, Sendable {
    var slug: String
    var title: String
  }
  var id: Int
  var slug: String
  var name: String
  var aisle: String
  var category: Category?
  var defaultUnit: String
  var imageUrl: String?
  var shelfLifeDays: Int?
  var perishable: Bool

  /// The app's own aisle enum, from the server's slug. They are spelt the
  /// same on purpose (see scripts/grocery_taxonomy.py), so this is a lookup
  /// rather than a translation table that can fall out of step.
  var groceryAisle: GroceryAisle {
    GroceryAisle(rawValue: aisle) ?? .other
  }
}

/// A real package: a brand, a size and a barcode.
struct GroceryProduct: Codable, Identifiable, Hashable, Sendable {
  var gtin: String
  var brand: String
  var name: String
  var size: String?
  var sizeAmount: Double?
  var sizeUnit: String
  var imageUrl: String?

  var id: String { gtin }

  var display: String {
    let parts = [brand, name].filter { !$0.isEmpty }
    return parts.joined(separator: " ")
  }
}

/// One node of the aisle/section tree.
struct GroceryCategoryNode: Codable, Identifiable, Hashable, Sendable {
  var slug: String
  var title: String
  var aisle: String
  var icon: String
  var itemCount: Int
  var children: [GroceryCategoryNode]

  var id: String { slug }
}

/// What matching one piece of label text produced.
struct LabelMatch: Codable, Hashable, Sendable {
  var input: String
  var matched: Bool
  var confidence: Double
  /// "gtin", "product-text", "item-text", "vector" or "cache" — how it was
  /// resolved. Kept because a scan that went wrong is much easier to explain
  /// when you know which stage answered.
  var method: String?
  var item: GroceryItem?
  var gtin: String?
}

/// The grocery database: a category tree, canonical items, and the real
/// packages those items appear as.
///
/// This is what scanning matches against now. The camera's job changed from
/// "what is this jar" to "read the words on this jar", and the words are
/// resolved here — against brands and product names that exist, with a
/// barcode as the exact answer when one is legible. The pantry stores the
/// canonical item, so two people scanning the same jar get one row instead
/// of two spellings of one.
@MainActor
@Observable
final class GroceryCatalog {
  static let shared = GroceryCatalog()
  private init() {}

  private(set) var tree: [GroceryCategoryNode] = []

  private struct CategoriesResponse: Decodable { var categories: [GroceryCategoryNode] }
  private struct ItemsResponse: Decodable { var items: [GroceryItem] }
  private struct ItemResponse: Decodable {
    var item: GroceryItem?
    var products: [GroceryProduct]
  }
  private struct MatchResponse: Decodable { var matches: [LabelMatch] }
  private struct MatchBody: Encodable { var labels: [String] }
  private struct ProductResponse: Decodable {
    var gtin: String
    var item: GroceryItem?
    var brand: String
    var name: String
    var size: String?
    var imageUrl: String?
  }

  /// Search results, memoised for the session. The add-item field queries
  /// on every keystroke, and "mil", "milk", "mil" is three requests for two
  /// answers without this.
  private var searchCache: [String: [GroceryItem]] = [:]

  func loadTree(force: Bool = false) async {
    guard force || tree.isEmpty else { return }
    if let response = try? await PantryAPI.send(
      "GET", "/v2/grocery/categories", as: CategoriesResponse.self)
    {
      tree = response.categories
    }
  }

  func search(_ query: String, limit: Int = 20) async -> [GroceryItem] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard trimmed.count >= 2 else { return [] }
    if let cached = searchCache[trimmed] { return cached }
    let response: ItemsResponse? = try? await PantryAPI.send(
      "GET", "/v2/grocery/items",
      query: [
        URLQueryItem(name: "q", value: trimmed),
        URLQueryItem(name: "limit", value: String(limit)),
      ],
      as: ItemsResponse.self)
    let items = response?.items ?? []
    if !items.isEmpty { searchCache[trimmed] = items }
    return items
  }

  func items(in categorySlug: String, limit: Int = 60) async -> [GroceryItem] {
    let response: ItemsResponse? = try? await PantryAPI.send(
      "GET", "/v2/grocery/items",
      query: [
        URLQueryItem(name: "category", value: categorySlug),
        URLQueryItem(name: "limit", value: String(limit)),
      ],
      as: ItemsResponse.self)
    return response?.items ?? []
  }

  func item(_ slugOrId: String) async -> (item: GroceryItem, products: [GroceryProduct])? {
    guard let response: ItemResponse = try? await PantryAPI.send(
      "GET", "/v2/grocery/items/\(slugOrId)", as: ItemResponse.self),
      let item = response.item
    else { return nil }
    return (item, response.products)
  }

  /// A barcode straight to a catalogue item. The one exact answer available.
  func product(gtin: String) async -> (item: GroceryItem?, product: GroceryProduct)? {
    guard let response: ProductResponse = try? await PantryAPI.send(
      "GET", "/v2/grocery/product",
      query: [URLQueryItem(name: "gtin", value: gtin)], as: ProductResponse.self)
    else { return nil }
    return (
      response.item,
      GroceryProduct(
        gtin: response.gtin, brand: response.brand, name: response.name,
        size: response.size, sizeAmount: nil, sizeUnit: "", imageUrl: response.imageUrl)
    )
  }

  /// Resolve label text — words read off a package — to catalogue items.
  ///
  /// The shelf scan already does this on the server as part of `/scan`. This
  /// is for the paths that have text without a photo: a barcode screen that
  /// only got the printed digits, a receipt row the user retyped, the
  /// "correct this item" flow on the review screen.
  func match(labels: [String]) async -> [LabelMatch] {
    guard !labels.isEmpty else { return [] }
    let response: MatchResponse? = try? await PantryAPI.send(
      "POST", "/v2/grocery/match", body: MatchBody(labels: labels), as: MatchResponse.self)
    return response?.matches ?? []
  }

  func match(label: String) async -> LabelMatch? {
    await match(labels: [label]).first
  }
}
