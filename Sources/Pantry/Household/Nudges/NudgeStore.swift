import Foundation

/// Persists the household's urgent requests.
///
/// Same shape as the other synced stores, with one addition: **expiry is a
/// deletion**. An `UrgentRequest` that has outlived `expiresAt` is tombstoned
/// on the next write rather than merely hidden, so the removal reaches the
/// other phones and the record eventually leaves CloudKit. Hiding it locally
/// and leaving the row alone would keep every nudge the household ever raised
/// on the server forever, and each phone would rediscover them.
@MainActor
final class NudgeStore {
  static let shared = NudgeStore()

  private let key = "household_nudges_v1"

  private init() {}

  // MARK: - Persistence

  /// Live nudges, newest first. Tombstoned and expired rows are both hidden.
  func load(now: Date = .now) -> [UrgentRequest] {
    HouseholdMerge.alive(loadRaw())
      .filter { !$0.isExpired(at: now) }
      .sorted { $0.createdAt > $1.createdAt }
  }

  func loadRaw() -> [UrgentRequest] {
    guard let data = FileStore.read(key: key),
      let rows = try? JSONDecoder().decode([UrgentRequest].self, from: data)
    else { return [] }
    return rows
  }

  func shareableRaw() -> [UrgentRequest] { loadRaw() }

  func clear() {
    FileStore.clear(key: key)
  }

  private func write(_ rows: [UrgentRequest], now: Date = .now) {
    let swept = Self.sweep(rows, now: now)
    if let data = try? JSONEncoder().encode(swept) {
      FileStore.write(data, key: key)
    }
  }

  /// Tombstones anything past its expiry, then collects tombstones past the
  /// grace period. Pure and static so the rule is testable without a file.
  static func sweep(_ rows: [UrgentRequest], now: Date = .now) -> [UrgentRequest] {
    rows.compactMap { row in
      if let deletedAt = row.deletedAt {
        return now.timeIntervalSince(deletedAt) > HouseholdMerge.tombstoneGrace ? nil : row
      }
      guard row.isExpired(at: now) else { return row }
      // Dated at the expiry rather than at `now`, so two phones sweeping the
      // same row minutes apart write the same tombstone instead of taking
      // turns being the newer writer.
      var stone = row
      stone.deletedAt = row.expiresAt
      stone.stamp = SyncStamp(updatedAt: row.expiresAt)
      return stone
    }
  }

  // MARK: - Reading

  /// Live nudges for one dish.
  func nudges(forMeal mealID: UUID, now: Date = .now) -> [UrgentRequest] {
    load(now: now).filter { $0.mealID == mealID }
  }

  /// Live nudges nobody on this phone has answered yet — what the banner shows.
  ///
  /// Resolved through `answeringIdentity`, the same way `acknowledge` writes
  /// it. If these two ever disagree about who "you" are, the banner never
  /// clears and the tap looks broken.
  func unanswered(now: Date = .now) -> [UrgentRequest] {
    let me = HouseholdIdentity.answeringIdentity
    return load(now: now).filter { !$0.isAcknowledged(by: me) }
  }

  // MARK: - Mutation

  /// Raises a nudge, or refreshes the one that is already open for this dish
  /// and this item.
  ///
  /// Refreshing rather than adding is what stops two people asking for
  /// coriander producing two notifications for one jar. It also resets the
  /// clock and clears the acknowledgements: somebody asking again is saying
  /// the last answer did not happen.
  @discardableResult
  func raise(
    needing name: String, brand: String? = nil, for meal: PlannedMeal?, note: String? = nil,
    now: Date = .now
  ) -> UrgentRequest? {
    let fresh = UrgentRequest(needing: name, brand: brand, for: meal, note: note, now: now)
    guard fresh.mergeKey != nil else { return nil }
    var rows = loadRaw()

    if let index = rows.firstIndex(where: { $0.mergeKey == fresh.mergeKey }) {
      var updated = rows[index]
      updated.deletedAt = nil
      updated.displayName = fresh.displayName
      updated.mealName = fresh.mealName
      updated.note = fresh.note
      updated.createdAt = now
      updated.expiresAt = fresh.expiresAt
      updated.acknowledgedBy = []
      updated = HouseholdMerge.stamped(updated, at: now)
      rows[index] = updated
      write(rows, now: now)
      notifyHousehold()
      return updated
    }

    let stamped = HouseholdMerge.stamped(fresh, at: now)
    rows.append(stamped)
    write(rows, now: now)
    notifyHousehold()
    return stamped
  }

  /// "I've got it." Additive, never subtractive — see `UrgentRequest.merge`.
  func acknowledge(id: UUID, by member: UUID = HouseholdIdentity.answeringIdentity) {
    var rows = loadRaw()
    guard let index = rows.firstIndex(where: { $0.id == id && $0.deletedAt == nil }),
      !rows[index].acknowledgedBy.contains(member)
    else { return }
    rows[index].acknowledgedBy.append(member)
    rows[index].acknowledgedBy.sort { SyncStamp.compare($0, $1) == .orderedAscending }
    // `author: nil` because answering is not asking: the row legitimately
    // carries no `addedBy` when its raiser never picked a name, and letting
    // `stamped` default it would caption the request — and its notifications
    // on every other phone — with the name of whoever offered to get it.
    rows[index] = HouseholdMerge.stamped(rows[index], author: nil)
    write(rows)
    notifyHousehold()
  }

  /// Clears a nudge for everybody — the thing has been bought, or was a
  /// mistake. Tombstoned, like every other removal here.
  func resolve(id: UUID) {
    var rows = loadRaw()
    guard let index = rows.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
    rows[index] = HouseholdMerge.tombstone(rows[index])
    write(rows)
    notifyHousehold()
  }

  // MARK: - Sharing

  /// Folds the household's nudges into this phone's, and reports the ones that
  /// are **new to this device** so the caller can put them on screen.
  ///
  /// Returning them rather than notifying from here keeps this store free of
  /// UserNotifications: what a merge means for the user is a decision for
  /// `HouseholdNudgeNotifier`, which knows whether the app is in front.
  @discardableResult
  func applyRemote(_ remote: [UrgentRequest], now: Date = .now) -> [UrgentRequest] {
    let local = loadRaw()
    // When we last saw each row, not merely whether we did. A re-ask keeps the
    // row's id — `raise` reuses it so two people asking for coriander produce
    // one nudge — so an id we have seen before is not proof we have heard this
    // request. Only `createdAt` moving forward is.
    let seen = Dictionary(local.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { first, _ in
      first
    })
    let merged = UrgentRequest.merge(local: local, remote: remote, now: now)
    write(merged, now: now)
    let me = HouseholdIdentity.currentMemberID
    return merged.filter { row in
      // Ours coming back through the sync is not news, and neither is one that
      // has expired, been withdrawn, or that this phone has already answered.
      // An authorless row is *not* ours, though: `addedBy` is nil whenever the
      // sender skipped the optional identity step, and if this phone skipped
      // it too, `nil != nil` would silently drop every remote nudge — the
      // `seen` check below is what actually filters our own echoes, because
      // `raise` always writes locally before anything syncs.
      guard row.deletedAt == nil, !row.isExpired(at: now),
        row.addedBy == nil || row.addedBy != me,
        !row.isAcknowledged(by: HouseholdIdentity.answeringIdentity)
      else { return false }
      guard let lastSeen = seen[row.id] else { return true }
      return row.createdAt > lastSeen
    }
  }

  private func notifyHousehold() {
    HouseholdShareStore.shared.noteLocalChange()
  }
}
