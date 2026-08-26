import Foundation

/// A row that two phones can both edit.
///
/// The three sync fields are all Optional and all tolerantly decoded on the
/// concrete types, for the reason spelled out at length in `PantryItem`: the
/// stores decode through `try?` and fall back to empty, so a field that fails
/// to decode does not throw anything the user sees — it silently erases their
/// list. A legacy row written before sharing existed has no stamp, no
/// tombstone and no author, and must merge sensibly anyway.
protocol HouseholdSyncable: Identifiable, Equatable, Sendable where ID == UUID {
  var id: UUID { get }
  /// When and where this row was last written. Nil on rows that predate sharing.
  var stamp: SyncStamp? { get set }
  /// Non-nil once the row is deleted. The row itself stays around as a
  /// tombstone until `HouseholdMerge.tombstoneGrace` has passed.
  var deletedAt: Date? { get set }
  /// `HouseholdMember.id` of whoever created the row, when known.
  var addedBy: UUID? { get set }

  /// Secondary identity, used when two phones created the same logical row
  /// independently and so gave it two different `id`s. Nil means "identity is
  /// the id and nothing else".
  var mergeKey: String? { get }

  /// Last-resort ordering when two versions of a row carry byte-identical
  /// stamps but different content. Only reachable when the same device wrote
  /// the same row twice inside one clock tick, but the order still has to be
  /// total or the two phones can disagree forever.
  var syncTieBreak: String { get }
}

/// The household merge. This — not CloudKit — is the feature: CloudKit only
/// moves bytes, these rules decide what the shared list actually says.
///
/// Every operation here is deliberately **pure**, takes `now` as a parameter,
/// and is defined over plain arrays, so the entire conflict-resolution surface
/// is unit-testable without an iCloud account, a network, or a second phone.
enum HouseholdMerge {
  /// How long a deleted row keeps its tombstone.
  ///
  /// Tombstones cannot be collected eagerly. If phone A forgets that "milk"
  /// was deleted while phone B is still offline holding the pre-delete row,
  /// B's next push re-adds it — the deletion un-happens. Thirty days is the
  /// bet that no household member's phone stays offline longer than a month;
  /// the cost of being wrong is one resurrected grocery line, and the cost of
  /// never collecting is a file that grows forever.
  static let tombstoneGrace: TimeInterval = 30 * 24 * 60 * 60

  // MARK: - Merge

  /// Merges two versions of the same list into the one both devices will agree
  /// on. Idempotent (`merge(merge(a, b), b) == merge(a, b)`) and commutative
  /// (`merge(a, b) == merge(b, a)`), which together are what "eventually
  /// consistent" concretely means for this feature.
  static func merge<T: HouseholdSyncable>(
    local: [T], remote: [T], now: Date = .now
  ) -> [T] {
    // 1. Same row id on both sides: last writer wins.
    var byID: [UUID: T] = [:]
    for row in local + remote {
      byID[row.id] = byID[row.id].map { winner($0, row) } ?? row
    }

    // 2. Different ids, same logical row. Two people typing "milk" on two
    //    phones before they have ever synced produce two ids for one item;
    //    without this step the household ends up buying milk twice.
    var groups: [String: [T]] = [:]
    var unkeyed: [T] = []
    for row in byID.values {
      if let key = row.mergeKey, !key.isEmpty {
        groups[key, default: []].append(row)
      } else {
        unkeyed.append(row)
      }
    }
    // `winner` is a maximum over a total order, so folding a group in any
    // order lands on the same row — which is what makes step 2 commutative.
    var merged = unkeyed
    for group in groups.values {
      guard var best = group.first else { continue }
      for row in group.dropFirst() { best = winner(best, row) }
      merged.append(best)
    }

    // 3. Collect tombstones that have outlived the grace period.
    merged.removeAll { row in
      guard let deletedAt = row.deletedAt else { return false }
      return now.timeIntervalSince(deletedAt) > tombstoneGrace
    }

    // 4. Canonical order, so `merge(a, b)` and `merge(b, a)` are equal as
    //    arrays and not merely as sets. Display order is applied on read
    //    (`GroceryListStore.sortByAisle`, `MealPlanStore.sort`), so imposing a
    //    storage order here costs nothing and makes the property testable.
    merged.sort { a, b in
      let ka = a.mergeKey ?? "", kb = b.mergeKey ?? ""
      if ka != kb { return ka < kb }
      return SyncStamp.compare(a.id, b.id) == .orderedAscending
    }
    return merged
  }

  /// Which of two versions of a row supersedes the other. Total, and
  /// independent of the order the two arguments arrive in.
  static func winner<T: HouseholdSyncable>(_ a: T, _ b: T) -> T {
    let sa = orderingStamp(a)
    let sb = orderingStamp(b)
    if let sa, let sb {
      // A delete is just another edit here. That is the whole tombstone rule:
      // it beats an older edit and loses to a newer one, with no special case.
      if sa != sb { return sa > sb ? a : b }
    } else if sa != nil {
      // A stamped row beats an unstamped one: unstamped means "written before
      // this build existed", which is older than anything we can date.
      return a
    } else if sb != nil {
      return b
    }
    if a.syncTieBreak != b.syncTieBreak {
      return a.syncTieBreak > b.syncTieBreak ? a : b
    }
    return SyncStamp.compare(a.id, b.id) == .orderedDescending ? a : b
  }

  /// The stamp to order by. A tombstone written without one still knows *when*
  /// it was deleted, and dating it beats treating it as prehistoric — that
  /// would let any stamped edit resurrect it.
  private static func orderingStamp<T: HouseholdSyncable>(_ row: T) -> SyncStamp? {
    if let stamp = row.stamp { return stamp }
    if let deletedAt = row.deletedAt {
      return SyncStamp(updatedAt: deletedAt, deviceID: SyncStamp.unknownDevice)
    }
    return nil
  }

  // MARK: - Tombstones

  /// Rows the user should actually see: everything that is not a tombstone.
  static func alive<T: HouseholdSyncable>(_ rows: [T]) -> [T] {
    rows.filter { $0.deletedAt == nil }
  }

  static func tombstones<T: HouseholdSyncable>(_ rows: [T]) -> [T] {
    rows.filter { $0.deletedAt != nil }
  }

  /// Turns a row into a tombstone. Deliberately keeps the row's identifying
  /// fields (name, day) — `mergeKey` is what lets the tombstone shadow the
  /// same item created independently on another phone.
  static func tombstone<T: HouseholdSyncable>(_ row: T, at now: Date = .now) -> T {
    var copy = row
    copy.deletedAt = now
    copy.stamp = SyncStamp(updatedAt: now)
    return copy
  }

  /// Stamps a row as just written by this device. Leaves `addedBy` alone once
  /// set, so editing someone else's row does not steal the attribution.
  ///
  /// That guard is not enough on its own: a row whose author never picked a
  /// name carries nil legitimately, and the default `author` would hand it to
  /// the first person to touch it. Call sites that *edit* rather than create —
  /// ticking a line, acknowledging a nudge — pass `author: nil` so an
  /// authorless row stays authorless.
  static func stamped<T: HouseholdSyncable>(
    _ row: T, at now: Date = .now, author: UUID? = HouseholdIdentity.currentMemberID
  ) -> T {
    var copy = row
    copy.stamp = SyncStamp(updatedAt: now)
    if copy.addedBy == nil { copy.addedBy = author }
    return copy
  }
}
