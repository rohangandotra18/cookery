import Foundation
import Testing

@testable import Cookery

/// The speed cache's expiry and eviction rules.
///
/// Worth its own file because the two bugs it has already had were both
/// invisible from the outside: a cache that quietly drops what it promised to
/// keep, and a cache that quietly keeps everything, look identical to a caller
/// until the day they don't.
@MainActor
struct RecipeCacheTests {

  private func cache() -> RecipeCache {
    let cache = RecipeCache.shared
    cache.clear()
    return cache
  }

  private func summary(_ id: String) -> RecipeSummary {
    RecipeSummary(id: id, name: "Dish \(id)", thumbnailURL: nil)
  }

  private func detail(_ id: String) -> RecipeDetail {
    RecipeDetail(
      id: id, name: "Dish \(id)", category: "Side", area: "",
      instructions: "Cook it.", thumbnailURL: nil, youtubeURL: nil, tags: [],
      ingredients: [RecipeIngredient(name: "Salt", measure: "a pinch")])
  }

  // MARK: - Listings

  @Test func afreshListingIsServed() {
    let cache = cache()
    defer { cache.clear() }
    let now = Date(timeIntervalSince1970: 1_000_000)
    cache.store(listing: [summary("1")], for: "cat:side", now: now)
    #expect(cache.listing("cat:side", now: now)?.map(\.id) == ["1"])
  }

  /// The bug this file exists for.
  ///
  /// `listing(_:)` used to *delete* the row when it found it expired, which
  /// silently disabled `staleListing(_:)` — the offline fallback that
  /// `RecipeService` reaches for in exactly that situation. The refetch fails,
  /// the caller asks for the stale copy, and there is nothing there, so Cook
  /// shows an empty tab on the one occasion the cache was supposed to save it.
  @Test func anExpiredListingIsWithheldButKeptForTheOfflineFallback() {
    let cache = cache()
    defer { cache.clear() }
    let stored = Date(timeIntervalSince1970: 1_000_000)
    let later = stored.addingTimeInterval(RecipeCache.listingLifetime + 60)
    cache.store(listing: [summary("1")], for: "cat:side", now: stored)

    #expect(cache.listing("cat:side", now: later) == nil, "an expired listing is not fresh")
    #expect(
      cache.staleListing("cat:side")?.map(\.id) == ["1"],
      "but it must still be there for the offline path")
  }

  /// Listing keys include every debounced search string and every pantry item
  /// ever seeded from, most of which are never read again. Unbounded, the file
  /// grows for as long as the app is used — and it is decoded synchronously on
  /// the main actor at first touch.
  @Test func listingsAreBounded() {
    let cache = cache()
    defer { cache.clear() }
    let base = Date(timeIntervalSince1970: 1_000_000)
    let overflow = RecipeCache.listingCapacity + 20
    for index in 0..<overflow {
      cache.store(
        listing: [summary("\(index)")], for: "search:\(index)",
        now: base.addingTimeInterval(Double(index)))
    }
    // The oldest go first, so the most recent capacity-worth survive.
    #expect(cache.staleListing("search:0") == nil, "the oldest key should have been evicted")
    #expect(cache.staleListing("search:\(overflow - 1)") != nil, "the newest must survive")
    let survivors = (0..<overflow).filter { cache.staleListing("search:\($0)") != nil }
    #expect(survivors.count <= RecipeCache.listingCapacity)
  }

  // MARK: - Details

  @Test func afreshDetailIsServedAndAnExpiredOneIsNot() {
    let cache = cache()
    defer { cache.clear() }
    let stored = Date(timeIntervalSince1970: 1_000_000)
    cache.store(detail("52772"), now: stored)
    #expect(cache.detail(id: "52772", now: stored)?.id == "52772")

    let later = stored.addingTimeInterval(RecipeCache.detailLifetime + 60)
    #expect(cache.detail(id: "52772", now: later) == nil)
    // A detail has no offline fallback to protect, so expiry may drop it.
    #expect(cache.detail(id: "52772", now: stored) == nil)
  }

  @Test func detailsAreBoundedAndTheLeastRecentlyUsedGoFirst() {
    let cache = cache()
    defer { cache.clear() }
    let base = Date(timeIntervalSince1970: 1_000_000)
    let overflow = RecipeCache.detailCapacity + 10
    for index in 0..<overflow {
      cache.store(detail("r\(index)"), now: base.addingTimeInterval(Double(index)))
    }
    #expect(cache.detail(id: "r0", now: base.addingTimeInterval(1000)) == nil)
    #expect(cache.detail(id: "r\(overflow - 1)", now: base.addingTimeInterval(1000)) != nil)
  }

  /// Reading a recipe is what keeps it. Eviction ordered by *insertion* would
  /// throw out the one the user keeps opening in favour of one they fetched
  /// once and never looked at.
  @Test func areadKeepsADetailAliveThroughEviction() {
    let cache = cache()
    defer { cache.clear() }
    let base = Date(timeIntervalSince1970: 1_000_000)
    cache.store(detail("old"), now: base)
    for index in 0..<(RecipeCache.detailCapacity - 1) {
      cache.store(detail("filler\(index)"), now: base.addingTimeInterval(Double(index + 1)))
    }
    // Touch the oldest so it is the most recently *used*, then overflow by one.
    _ = cache.detail(id: "old", now: base.addingTimeInterval(10_000))
    cache.store(detail("newest"), now: base.addingTimeInterval(10_001))

    #expect(cache.detail(id: "old", now: base.addingTimeInterval(10_002)) != nil)
  }

  // MARK: - Round trip

  @Test func aStoredDetailKeepsItsIngredients() {
    let cache = cache()
    defer { cache.clear() }
    let now = Date(timeIntervalSince1970: 1_000_000)
    cache.store(detail("1"), now: now)
    let back = cache.detail(id: "1", now: now)
    #expect(back?.ingredients.map(\.name) == ["Salt"])
    #expect(back?.instructions == "Cook it.")
  }
}
