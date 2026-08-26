import Foundation

/// Persists the household's favourites.
///
/// Same shape as `GroceryListStore` and `MealPlanStore`, and deliberately so:
/// `load()` hides tombstones, `loadRaw()` is for sync and the store's own
/// mutations, and removal writes a tombstone rather than dropping the row —
/// a hard delete is invisible to the rest of the household, so the next phone
/// to push simply puts the favourite back.
///
/// Nothing here is held back from the push. Favourites are visible to the
/// whole household by design: knowing what someone likes is the entire point,
/// because the person in the shop is usually not the person who wants it.
@MainActor
final class FavouriteStore {
  static let shared = FavouriteStore()

  private let key = "household_favourites_v1"

  private init() {}

  // MARK: - Persistence

  /// Favourites as the user sees them: tombstones filtered out, newest first.
  func load() -> [Favourite] {
    HouseholdMerge.alive(loadRaw()).sorted { $0.createdAt > $1.createdAt }
  }

  /// Everything on disk, tombstones included.
  func loadRaw() -> [Favourite] {
    guard let data = FileStore.read(key: key),
      let rows = try? JSONDecoder().decode([Favourite].self, from: data)
    else { return [] }
    return rows
  }

  /// What this phone tells the household. Everything, tombstones included —
  /// see the note on the type.
  func shareableRaw() -> [Favourite] { loadRaw() }

  func clear() {
    FileStore.clear(key: key)
  }

  private func write(_ rows: [Favourite]) {
    // Collect expired tombstones on the way out so the file cannot grow
    // without bound. Same grace period the merge uses, for the same reason.
    let now = Date.now
    let kept = rows.filter { row in
      guard let deletedAt = row.deletedAt else { return true }
      return now.timeIntervalSince(deletedAt) <= HouseholdMerge.tombstoneGrace
    }
    if let data = try? JSONEncoder().encode(kept) {
      FileStore.write(data, key: key)
    }
  }

  // MARK: - Reading

  /// Everyone's favourites for one product.
  func favourites(forKey itemKey: String) -> [Favourite] {
    guard !itemKey.isEmpty else { return [] }
    return HouseholdMerge.alive(loadRaw()).filter { $0.itemKey == itemKey }
  }

  /// Whether this phone's user has favourited the product.
  ///
  /// Scoped to `member` rather than to the household: the star on a row means
  /// "mine", so someone else's favourite must not light it up. What the rest
  /// of the household likes is shown as attribution, not as your own state.
  ///
  /// `answeringIdentity` so this works before the optional identity step, and
  /// matches how `toggle` writes. Rows from older builds carry no author at
  /// all; they still read as "mine" while no identity has been picked — the
  /// reading they were written under — but never light up for a named member,
  /// exactly as before authors were always stamped.
  func isFavourite(
    _ itemKey: String, of member: UUID? = HouseholdIdentity.answeringIdentity
  ) -> Bool {
    favourites(forKey: itemKey).contains {
      $0.addedBy == member || ($0.addedBy == nil && HouseholdIdentity.currentMemberID == nil)
    }
  }

  func isFavourite(_ item: PantryItem) -> Bool {
    isFavourite(Favourite.key(for: item))
  }

  // MARK: - Mutation

  /// Adds or removes this phone's favourite for a product. Returns the state
  /// it left it in, so a button can drive itself from one call.
  @discardableResult
  func toggle(name: String, brand: String? = nil) -> Bool {
    let itemKey = Favourite.key(name: name, brand: brand)
    guard !itemKey.isEmpty else { return false }
    let me = HouseholdIdentity.answeringIdentity
    var rows = loadRaw()

    // Reviving a tombstone rather than adding a second row, for the same
    // reason `PantryStore` does: the other phones already hold this id, and a
    // fresh one would merge as a new favourite while the tombstone went on
    // shadowing nothing. An authorless row — written by an older build, back
    // when `addedBy` could be nil — counts as this phone's own for the same
    // continuity: minting a second row beside it would leave a favourite the
    // star can never clear.
    if let idx = rows.firstIndex(where: { $0.itemKey == itemKey && $0.addedBy == me })
      ?? rows.firstIndex(where: { $0.itemKey == itemKey && $0.addedBy == nil })
    {
      let wasAlive = rows[idx].deletedAt == nil
      if wasAlive {
        rows[idx] = HouseholdMerge.tombstone(rows[idx])
      } else {
        rows[idx].deletedAt = nil
        rows[idx].createdAt = .now
        rows[idx].displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // `author: nil` keeps a legacy authorless row authorless: claiming it
        // would change its `mergeKey`, and the other phones' copies under the
        // old key would merge back in as a second favourite.
        rows[idx] = HouseholdMerge.stamped(rows[idx], author: nil)
      }
      write(rows)
      notifyHousehold()
      return !wasAlive
    }

    rows.append(HouseholdMerge.stamped(Favourite(name: name, brand: brand, addedBy: me)))
    write(rows)
    notifyHousehold()
    return true
  }

  @discardableResult
  func toggle(_ item: PantryItem) -> Bool {
    toggle(name: item.name, brand: item.brand)
  }

  /// Removes one favourite by id, whoever it belongs to. For a swipe on the
  /// household list — the app lets anyone tidy, the same call the nudge
  /// feature makes, and CloudKit could not enforce otherwise anyway.
  func remove(id: UUID) {
    var rows = loadRaw()
    guard let idx = rows.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
    rows[idx] = HouseholdMerge.tombstone(rows[idx])
    write(rows)
    notifyHousehold()
  }

  // MARK: - Sharing

  /// Folds the household's favourites into this phone's. Returns the visible
  /// list after the merge so the caller can refresh in one step.
  ///
  /// No `notifyHousehold()`, deliberately: notifying on a merge turns every
  /// pull into a push two seconds later, and two phones doing that to each
  /// other never go quiet.
  @discardableResult
  func applyRemote(_ remote: [Favourite], now: Date = .now) -> [Favourite] {
    let merged = HouseholdMerge.merge(local: loadRaw(), remote: remote, now: now)
    write(merged)
    return HouseholdMerge.alive(merged)
  }

  private func notifyHousehold() {
    HouseholdShareStore.shared.noteLocalChange()
  }
}
