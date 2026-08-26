import Foundation

/// The recipe cache: what the app has already fetched, kept across launches.
///
/// **Not the same promise as `SavedRecipeStore`.** That is the user's own copy
/// of recipes they starred or planned, and it is kept until they say
/// otherwise. This is a speed trick with an expiry date and a size cap, and it
/// is allowed to drop anything at any moment.
///
/// It exists because the old cache was two dictionaries on `RecipeService` that
/// died with the process. Every cold launch re-fetched every listing and every
/// detail — a category listing is ~30 KB and a full ranking pass wants dozens
/// of details, so opening Cook on a train cost either a long wait or nothing at
/// all.
///
/// Writes are coalesced. Ranking fills the cache in a burst of dozens of
/// entries; encoding the whole file per entry would spend more time in
/// `JSONEncoder` than in the network. Instead a mutation marks the file dirty
/// and one flush follows a beat later — plus an explicit `flush()` when the app
/// leaves the foreground, which is the moment a dropped write would actually
/// cost something.
@MainActor
final class RecipeCache {
  static let shared = RecipeCache()

  /// How long a fetched recipe body is trusted. Recipes are not news: the
  /// corpus is static between reseeds, and a fortnight-old method is the same
  /// method. Long enough that a returning user pays nothing.
  static let detailLifetime: TimeInterval = 14 * 24 * 60 * 60
  /// Listings expire sooner. A reseed adds rows, and a stale listing is how a
  /// new recipe stays invisible for a fortnight.
  static let listingLifetime: TimeInterval = 24 * 60 * 60
  /// Cap on cached bodies.
  ///
  /// It bounds two things, and the second is the one that decides the number.
  /// Disk, obviously — a recipe body is a couple of kilobytes of method text.
  /// And the **decode at first use**: this file is read and decoded
  /// synchronously the first time anything touches the cache, on the main
  /// actor, so the cap is also a cap on how long that takes. Five hundred is
  /// roughly a megabyte and tens of milliseconds, once per launch, against a
  /// ranking pass that wants seventy bodies and a browse that wants a few
  /// hundred more. Raising it much past this would want the load moving off
  /// the main actor first.
  static let detailCapacity = 500
  /// Cap on cached listings. Keys include every debounced search string and
  /// every pantry item ever seeded from, and most of those are never read
  /// again — without a bound the file grows for as long as the app is used,
  /// and it is decoded synchronously on the main actor at first touch. A
  /// listing has no `usedAt`, so eviction drops the oldest by `fetchedAt`.
  static let listingCapacity = 64
  /// How long an expired listing is kept for `staleListing(_:)` before the
  /// launch sweep drops it. A week covers a holiday without signal; beyond
  /// that the row is stale enough that an empty tab is the honest answer.
  static let listingKeepHorizon: TimeInterval = 7 * 24 * 60 * 60

  private let detailsKey = "recipe_details_cache_v1"
  private let listingsKey = "recipe_listings_cache_v1"

  private struct CachedDetail: Codable {
    var detail: RecipeDetail
    var fetchedAt: Date
    /// Touched on every read, so eviction drops what the user is not using
    /// rather than what they happened to look at first.
    var usedAt: Date
  }

  private struct CachedListing: Codable {
    var summaries: [RecipeSummary]
    var fetchedAt: Date
  }

  private var details: [String: CachedDetail] = [:]
  private var listings: [String: CachedListing] = [:]
  private var detailsDirty = false
  private var listingsDirty = false
  private var flushTask: Task<Void, Never>?

  private init() {
    details = Self.readDetails(key: detailsKey)
    listings = Self.readListings(key: listingsKey)
    // Listings past the keep horizon are of no use even to the stale
    // fallback; sweeping them here is what stops rows that are never read
    // again — old search strings, renamed pantry items — living forever.
    let horizon = Date.now.addingTimeInterval(-Self.listingKeepHorizon)
    let kept = listings.filter { $0.value.fetchedAt > horizon }
    if kept.count != listings.count {
      listings = kept
      // The shrink rides along with the next flush; nothing here is urgent
      // enough to earn a disk write of its own at launch.
      listingsDirty = true
    }
  }

  // MARK: - Details

  func detail(id: String, now: Date = .now) -> RecipeDetail? {
    guard var row = details[id] else { return nil }
    guard now.timeIntervalSince(row.fetchedAt) <= Self.detailLifetime else {
      details[id] = nil
      detailsDirty = true
      scheduleFlush()
      return nil
    }
    row.usedAt = now
    details[id] = row
    // A touch alone does not earn a disk write; it rides along with the next
    // real one. Losing a `usedAt` bump costs an eviction ordering, nothing more.
    return row.detail
  }

  func store(_ detail: RecipeDetail, now: Date = .now) {
    guard !detail.id.isEmpty else { return }
    details[detail.id] = CachedDetail(detail: detail, fetchedAt: now, usedAt: now)
    detailsDirty = true
    evictIfNeeded()
    scheduleFlush()
  }

  func store(_ batch: [RecipeDetail], now: Date = .now) {
    guard !batch.isEmpty else { return }
    for detail in batch where !detail.id.isEmpty {
      details[detail.id] = CachedDetail(detail: detail, fetchedAt: now, usedAt: now)
    }
    detailsDirty = true
    evictIfNeeded()
    scheduleFlush()
  }

  // MARK: - Listings

  func listing(_ key: String, now: Date = .now) -> [RecipeSummary]? {
    guard let row = listings[key] else { return nil }
    guard now.timeIntervalSince(row.fetchedAt) <= Self.listingLifetime else {
      // Kept, not deleted: `staleListing(_:)` serves this exact row when the
      // refetch fails. A success overwrites it via `store(listing:for:)`, and
      // the launch sweep drops it once it passes `listingKeepHorizon`.
      return nil
    }
    return row.summaries
  }

  /// A listing kept past its expiry, for when the network cannot be reached.
  ///
  /// Yesterday's category list is a far better answer than an empty Cook tab,
  /// so an expired listing is not deleted eagerly — it is only skipped by
  /// `listing(_:)` while a fresh one is obtainable.
  func staleListing(_ key: String) -> [RecipeSummary]? {
    listings[key]?.summaries
  }

  func store(listing summaries: [RecipeSummary], for key: String, now: Date = .now) {
    listings[key] = CachedListing(summaries: summaries, fetchedAt: now)
    if listings.count > Self.listingCapacity {
      let ordered = listings.sorted { $0.value.fetchedAt < $1.value.fetchedAt }
      for (key, _) in ordered.prefix(listings.count - Self.listingCapacity) {
        listings[key] = nil
      }
    }
    listingsDirty = true
    scheduleFlush()
  }

  // MARK: - Housekeeping

  func clear() {
    flushTask?.cancel()
    flushTask = nil
    details = [:]
    listings = [:]
    detailsDirty = false
    listingsDirty = false
    FileStore.clear(key: detailsKey)
    FileStore.clear(key: listingsKey)
  }

  private func evictIfNeeded() {
    guard details.count > Self.detailCapacity else { return }
    let ordered = details.sorted { $0.value.usedAt < $1.value.usedAt }
    for (id, _) in ordered.prefix(details.count - Self.detailCapacity) {
      details[id] = nil
    }
  }

  /// One pending flush at a time. A burst of stores collapses into a single
  /// encode-and-write two seconds after the last of them.
  private func scheduleFlush() {
    guard flushTask == nil else { return }
    flushTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      self?.flushTask = nil
      self?.flush()
    }
  }

  /// Writes whatever is dirty, now. Called on the way to the background, where
  /// a two-second wait may never come.
  func flush() {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    if detailsDirty {
      detailsDirty = false
      if let data = try? encoder.encode(Array(details.values)) {
        FileStore.write(data, key: detailsKey)
      }
    }
    if listingsDirty {
      listingsDirty = false
      let rows = listings.map { StoredListing(key: $0.key, listing: $0.value) }
      if let data = try? encoder.encode(rows) {
        FileStore.write(data, key: listingsKey)
      }
    }
  }

  private struct StoredListing: Codable {
    var key: String
    var listing: CachedListing
  }

  // MARK: - Disk

  private static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  private static func readDetails(key: String) -> [String: CachedDetail] {
    guard let data = FileStore.read(key: key),
      let rows = try? decoder().decode([Lenient<CachedDetail>].self, from: data)
    else { return [:] }
    var out: [String: CachedDetail] = [:]
    for row in rows.compactMap(\.value) where !row.detail.id.isEmpty {
      out[row.detail.id] = row
    }
    return out
  }

  private static func readListings(key: String) -> [String: CachedListing] {
    guard let data = FileStore.read(key: key),
      let rows = try? decoder().decode([Lenient<StoredListing>].self, from: data)
    else { return [:] }
    var out: [String: CachedListing] = [:]
    for row in rows.compactMap(\.value) {
      out[row.key] = row.listing
    }
    return out
  }
}
