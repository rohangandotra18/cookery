import Foundation

/// Persistence for the user's meal plan, mirroring `PantryStore`'s shape:
/// a lock around `FileStore`-backed JSON, with every mutation reloading,
/// editing and saving the whole (small) collection.
///
/// Since household sharing landed, deletions are written as tombstones rather
/// than removed outright, and every mutation carries a `SyncStamp`. Neither is
/// visible through the existing API: `loadAll()` and `sorted()` return exactly
/// what they always did.
final class MealPlanStore: @unchecked Sendable {
  static let shared = MealPlanStore()

  private let lock = NSLock()
  private let key = "meal_plan_v1"

  private init() {}

  /// The plan as the user sees it.
  func loadAll() -> [PlannedMeal] {
    lock.lock()
    defer { lock.unlock() }
    return HouseholdMerge.alive(_load())
  }

  /// Everything on disk, tombstones included. For sync only.
  func loadRaw() -> [PlannedMeal] {
    lock.lock()
    defer { lock.unlock() }
    return _load()
  }

  /// Meals in `.byDay` order, then anything without a day, then by add time.
  func sorted() -> [PlannedMeal] {
    Self.sort(loadAll())
  }

  static func sort(_ meals: [PlannedMeal]) -> [PlannedMeal] {
    let order = Dictionary(
      uniqueKeysWithValues: MealPlanBuilder.days.enumerated().map { ($0.element, $0.offset) })
    return meals.sorted { a, b in
      switch (a.day, b.day) {
      case let (x?, y?):
        let ax = order[x] ?? Int.max
        let by = order[y] ?? Int.max
        if ax != by { return ax < by }
        return a.addedAt < b.addedAt
      case (_?, nil): return true
      case (nil, _?): return false
      default: return a.addedAt < b.addedAt
      }
    }
  }

  @discardableResult
  func add(_ meal: PlannedMeal) -> PlannedMeal {
    lock.lock()
    defer { lock.unlock() }
    var meals = _load()
    // One dish per day: assigning to an occupied day replaces it, which is
    // what tapping a filled day to swap should do. The displaced dish becomes
    // a tombstone so the swap reaches the rest of the household instead of
    // being undone by their next push.
    if let day = meal.day {
      for i in meals.indices where meals[i].day == day && meals[i].deletedAt == nil {
        meals[i] = HouseholdMerge.tombstone(meals[i])
      }
    }
    var stamped = meal
    if stamped.addedBy == nil { stamped.addedBy = HouseholdIdentity.currentMemberID }
    stamped = HouseholdMerge.stamped(stamped)
    meals.append(stamped)
    _save(meals)
    return stamped
  }

  func remove(id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    var meals = _load()
    guard let idx = meals.firstIndex(where: { $0.id == id }) else { return }
    meals[idx] = HouseholdMerge.tombstone(meals[idx])
    _save(meals)
  }

  /// Tombstones the whole plan. What "Clear plan" does — unlike `clear()`,
  /// which is a local wipe that the household never hears about.
  func removeAll() {
    lock.lock()
    defer { lock.unlock() }
    var meals = _load()
    for i in meals.indices where meals[i].deletedAt == nil {
      meals[i] = HouseholdMerge.tombstone(meals[i])
    }
    _save(meals)
  }

  func setServings(_ servings: Int, for id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    var meals = _load()
    if let idx = meals.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) {
      meals[idx].servings = max(1, min(24, servings))
      // A servings tweak is an edit: it must not claim an authorless meal.
      meals[idx] = HouseholdMerge.stamped(meals[idx], author: nil)
      _save(meals)
    }
  }

  /// Replaces the whole plan. Used by "Build this week".
  func replaceAll(_ meals: [PlannedMeal]) {
    lock.lock()
    defer { lock.unlock() }
    let keep = Set(meals.map(\.id))
    var next = _load()
      .filter { !keep.contains($0.id) }
      .map { $0.deletedAt == nil ? HouseholdMerge.tombstone($0) : $0 }
    next.append(
      contentsOf: meals.map { meal -> PlannedMeal in
        var copy = meal
        if copy.addedBy == nil { copy.addedBy = HouseholdIdentity.currentMemberID }
        return HouseholdMerge.stamped(copy)
      })
    _save(next)
  }

  /// Local wipe, tombstones and all. Used by "reset everything" and by tests;
  /// it deliberately tells the household nothing, because there is nothing
  /// left on this device to tell them about.
  func clear() {
    lock.lock()
    defer { lock.unlock() }
    FileStore.clear(key: key)
  }

  // MARK: - Sharing

  /// Folds a household snapshot into the local plan, returning the visible
  /// plan afterwards.
  @discardableResult
  func applyRemote(_ remote: [PlannedMeal], now: Date = .now) -> [PlannedMeal] {
    lock.lock()
    defer { lock.unlock() }
    let merged = HouseholdMerge.merge(local: _load(), remote: remote, now: now)
    _save(merged)
    return HouseholdMerge.alive(merged)
  }

  // MARK: - Disk

  private func _load() -> [PlannedMeal] {
    guard let data = FileStore.read(key: key) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode([PlannedMeal].self, from: data)) ?? []
  }

  private func _save(_ meals: [PlannedMeal]) {
    // Expired tombstones are dropped on the way out, so the file stays the
    // size of the plan plus a month of edits rather than growing forever.
    let now = Date.now
    let kept = meals.filter { meal in
      guard let deletedAt = meal.deletedAt else { return true }
      return now.timeIntervalSince(deletedAt) <= HouseholdMerge.tombstoneGrace
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(kept) {
      FileStore.write(data, key: key)
    }
  }
}
