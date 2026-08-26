import Foundation
import Observation

/// A recipe kept on this device in full.
///
/// Not a bookmark. The whole `RecipeDetail` is written to disk — ingredients,
/// method, times — because the point is a recipe that opens instantly and still
/// works in a kitchen with no signal, and a bookmark holding an id is worth
/// nothing the moment the Worker is unreachable.
struct SavedRecipe: Codable, Identifiable, Equatable, Sendable {
  var detail: RecipeDetail
  /// When the copy on disk was last refreshed from the server.
  var savedAt: Date
  /// Set when the user stars it, cleared when they un-star it. A recipe kept
  /// only because it is on the plan has this nil, which is what lets `prune`
  /// tell the two apart.
  var favouritedAt: Date?
  /// Last time this recipe was put on the meal plan. Kept so a dish that comes
  /// off the plan can be dropped in age order rather than arbitrarily.
  var scheduledAt: Date?

  var id: String { detail.id }
  var isFavourite: Bool { favouritedAt != nil }

  init(
    detail: RecipeDetail, savedAt: Date = .now, favouritedAt: Date? = nil,
    scheduledAt: Date? = nil
  ) {
    self.detail = detail
    self.savedAt = savedAt
    self.favouritedAt = favouritedAt
    self.scheduledAt = scheduledAt
  }

  static func == (lhs: SavedRecipe, rhs: SavedRecipe) -> Bool {
    lhs.detail.id == rhs.detail.id && lhs.favouritedAt == rhs.favouritedAt
      && lhs.scheduledAt == rhs.scheduledAt && lhs.savedAt == rhs.savedAt
  }
}

/// Recipes the user favourited or scheduled, held on the device.
///
/// **Why this is not the same thing as `RecipeCache`.** The cache is a speed
/// trick with a lifetime — it may drop anything at any time. This is a promise:
/// a recipe the user starred, or one they put on this week's plan, is theirs
/// until they say otherwise, and it survives an empty cache, an offline
/// kitchen, and the Worker changing the corpus underneath it.
///
/// **Deliberately device-local.** `Favourite` (the pantry kind) is a household
/// row that syncs through CloudKit, because the person in the shop needs to
/// know what someone else likes. A saved recipe is not that: it is this
/// person's copy of a document, and pushing several kilobytes of method text
/// per recipe through a shared CloudKit zone buys nobody anything.
@MainActor
@Observable
final class SavedRecipeStore {
  static let shared = SavedRecipeStore()

  private let key = "saved_recipes_v1"

  /// The whole set, in memory. Small by construction — favourites plus a
  /// week's plan — and read on nearly every recipe screen, so it is loaded once
  /// rather than off disk per lookup.
  ///
  /// Private, and that is enough for the views: `@Observable` instruments every
  /// stored property whatever its access level, so a body that calls
  /// `favourites()` or `isFavourite(_:)` registers a dependency on this
  /// dictionary and redraws when a star is tapped.
  private var byID: [String: SavedRecipe] = [:]

  private init() {
    byID = Self.read(key: key)
  }

  // MARK: - Reading

  /// Everything saved: favourites first, newest first within each group.
  func all() -> [SavedRecipe] {
    byID.values.sorted { a, b in
      if a.isFavourite != b.isFavourite { return a.isFavourite }
      return (a.favouritedAt ?? a.scheduledAt ?? a.savedAt)
        > (b.favouritedAt ?? b.scheduledAt ?? b.savedAt)
    }
  }

  func favourites() -> [SavedRecipe] {
    all().filter(\.isFavourite)
  }

  /// The saved copy of a recipe, if there is one. This is what makes a starred
  /// recipe open with no spinner and no network.
  func detail(id: String) -> RecipeDetail? {
    byID[id]?.detail
  }

  func isFavourite(_ id: String) -> Bool {
    byID[id]?.isFavourite ?? false
  }

  var favouriteCount: Int {
    byID.values.count(where: \.isFavourite)
  }

  // MARK: - Mutation

  /// Stars or un-stars a recipe, saving the full detail on the way in.
  /// Returns the state it left it in, so a button can drive itself from one
  /// call.
  @discardableResult
  func toggleFavourite(_ detail: RecipeDetail) -> Bool {
    guard !detail.id.isEmpty else { return false }
    var row = byID[detail.id] ?? SavedRecipe(detail: detail)
    let starred = row.isFavourite
    row.favouritedAt = starred ? nil : .now
    // The detail is refreshed even when un-starring: the row may still be kept
    // for a planned meal, and the newer copy is the better one to keep.
    row.detail = detail
    row.savedAt = .now
    byID[detail.id] = row
    // Un-starring a recipe that nothing else holds should not leave it behind
    // taking up space and showing in "Saved".
    if starred, row.scheduledAt == nil { byID[detail.id] = nil }
    persist()
    return !starred
  }

  /// Keeps a copy because the recipe is on the meal plan.
  ///
  /// Idempotent, and it never touches `favouritedAt` — scheduling a dish must
  /// not silently star it, and un-scheduling must not un-star it.
  func keepScheduled(_ detail: RecipeDetail) {
    guard !detail.id.isEmpty else { return }
    var row = byID[detail.id] ?? SavedRecipe(detail: detail)
    row.detail = detail
    row.savedAt = .now
    row.scheduledAt = .now
    byID[detail.id] = row
    persist()
  }

  /// Replaces the stored copy with a newer one, leaving the star and the plan
  /// alone.
  ///
  /// Nothing else can do this without a side effect: `toggleFavourite` flips
  /// the star and `keepScheduled` sets `scheduledAt`, which would strand an
  /// un-starred recipe in "Saved" for ever, because `toggleFavourite` only
  /// deletes a row when `scheduledAt` is nil.
  ///
  /// It exists because a saved recipe is a promise rather than a cache, so
  /// nothing expires it — which also means a recipe saved before the corpus
  /// knew its yield keeps answering `servings == nil`, and every amount on the
  /// screen goes on being scaled from four. `RecipeService` refetches those in
  /// the background and hands the newer copy here. Only an existing row is
  /// touched: this must never add a recipe nobody saved.
  func refresh(_ detail: RecipeDetail) {
    guard !detail.id.isEmpty, var row = byID[detail.id] else { return }
    row.detail = detail
    row.savedAt = .now
    byID[detail.id] = row
    persist()
  }

  /// Drops copies that are neither starred nor on the plan any more.
  ///
  /// Called with the plan's recipe ids rather than reading the plan itself, so
  /// this type stays testable without a meal plan on disk.
  func prune(plannedIDs: Set<String>) {
    let before = byID.count
    byID = byID.filter { id, row in
      row.isFavourite || plannedIDs.contains(id)
    }
    guard byID.count != before else { return }
    persist()
  }

  /// Forgets everything. For "reset everything" and for tests.
  func clear() {
    byID = [:]
    FileStore.clear(key: key)
  }

  // MARK: - Disk

  private func persist() {
    let rows = Array(byID.values)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(rows) else { return }
    FileStore.write(data, key: key)
  }

  /// Element-wise decode. One recipe whose stored shape no longer parses — a
  /// field added, a corpus row reshaped — must not take the user's whole
  /// collection of saved recipes with it.
  private static func read(key: String) -> [String: SavedRecipe] {
    guard let data = FileStore.read(key: key) else { return [:] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let rows = try? decoder.decode([Lenient<SavedRecipe>].self, from: data) else {
      return [:]
    }
    var out: [String: SavedRecipe] = [:]
    for row in rows.compactMap(\.value) where !row.detail.id.isEmpty {
      out[row.detail.id] = row
    }
    return out
  }
}
