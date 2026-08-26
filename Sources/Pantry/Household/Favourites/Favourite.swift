import Foundation

/// Something one person in the household wants kept in stock.
///
/// **Not a flag on `PantryItem`.** The whole point of a favourite is to name a
/// thing that is *not* on the shelf — that is the signal to whoever is
/// shopping. A flag on the pantry row would vanish the moment the last packet
/// was eaten, which is exactly when it needs to be visible.
///
/// **Keyed on the product, not on a row id.** `itemKey` is built by
/// `PantryStore.identityKey`, the same function the pantry uses to decide
/// whether two rows are the same item, so a favourite and a pantry row agree
/// about "the same thing" by construction. Pointing at a `PantryItem.id`
/// instead would break every time the item was finished and re-bought.
///
/// **Whose favourite it is, is part of its identity.** Two people favouriting
/// the same crisps are two favourites, not one — see `mergeKey`.
struct Favourite: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  /// The product, normalized. Deliberately the pantry's own identity key: a
  /// key that disagreed with the pantry's dedup rule would make the row split
  /// on every sync and re-merge on every add, forever.
  var itemKey: String = ""
  /// What to put on screen. `itemKey` is normalized past readability —
  /// "Large Onions" comes out of it as "onion" — so the name the person
  /// actually typed has to be carried alongside.
  var displayName: String = ""
  var createdAt: Date = .now

  // MARK: - Household sync
  //
  // Optional and tolerantly decoded, same rule as every other synced row: the
  // store falls back to `[]`, so a field that fails to decode does not throw
  // anything the user sees — it silently empties their favourites.

  var stamp: SyncStamp?
  /// Set when the favourite is removed; the row lingers as a tombstone so the
  /// removal can reach the other phones instead of being undone by them.
  var deletedAt: Date?
  /// `HouseholdMember.id` of whose favourite this is — or the install's own
  /// `DeviceIdentity` when nobody has picked a name in the sharing screen.
  ///
  /// Doubles as attribution and as ownership, because for a favourite they are
  /// the same fact and two fields could disagree. The device fallback is what
  /// keeps two identity-less phones in one household from being one person —
  /// see `mergeKey`. Nil only on rows written by builds before the fallback.
  var addedBy: UUID?

  init(
    id: UUID = UUID(),
    itemKey: String = "",
    displayName: String = "",
    createdAt: Date = .now,
    stamp: SyncStamp? = nil,
    deletedAt: Date? = nil,
    addedBy: UUID? = nil
  ) {
    self.id = id
    self.itemKey = itemKey
    self.displayName = displayName
    self.createdAt = createdAt
    self.stamp = stamp
    self.deletedAt = deletedAt
    self.addedBy = addedBy
  }

  /// Builds a favourite for a product name, normalizing the key the same way
  /// the pantry would.
  ///
  /// `answeringIdentity`, not `currentMemberID`: picking a name is optional,
  /// and a household of two phones that both skipped it must not have their
  /// favourites share an owner. The device id keeps them apart, the same way
  /// the nudge acknowledgement path already does.
  init(name: String, brand: String? = nil, addedBy: UUID? = HouseholdIdentity.answeringIdentity) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.init(
      itemKey: Favourite.key(name: trimmed, brand: brand),
      displayName: trimmed,
      addedBy: addedBy)
  }

  /// The key a favourite for this product would carry. Routed through
  /// `PantryStore.identityKey` rather than reimplemented, so the two can never
  /// drift apart.
  static func key(name: String, brand: String? = nil) -> String {
    PantryStore.identityKey(PantryItem(name: name, categoryIcon: "", brand: brand))
  }

  static func key(for item: PantryItem) -> String {
    PantryStore.identityKey(item)
  }

  // Tolerant decode with `deletedAt` as raw seconds, for the reason spelled
  // out on `GroceryLine`: a tombstone that fails to round-trip through
  // whichever coder happens to be in play stops being a tombstone, and the
  // removal un-happens on every phone in the household.
  enum CodingKeys: String, CodingKey {
    case id, itemKey, displayName, createdAt, stamp, addedBy
    case deletedAtSeconds = "deletedAt"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    itemKey = (try? c.decode(String.self, forKey: .itemKey)) ?? ""
    displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
    createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? .now
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
    deletedAt = (try? c.decodeIfPresent(Double.self, forKey: .deletedAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
    addedBy = try? c.decodeIfPresent(UUID.self, forKey: .addedBy)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(itemKey, forKey: .itemKey)
    try c.encode(displayName, forKey: .displayName)
    try c.encode(createdAt, forKey: .createdAt)
    try c.encodeIfPresent(stamp, forKey: .stamp)
    try c.encodeIfPresent(deletedAt?.timeIntervalSinceReferenceDate, forKey: .deletedAtSeconds)
    try c.encodeIfPresent(addedBy, forKey: .addedBy)
  }
}

extension Favourite: HouseholdSyncable {
  /// Person **and** product, because two people favouriting the same snack are
  /// two favourites. Keying on the product alone would let one person's
  /// removal delete the other person's, and the household would quietly stop
  /// buying something somebody still wants.
  ///
  /// New rows always carry an owner — the device's own id when nobody picked
  /// a name — precisely so two identity-less phones do not land on this
  /// branch and collapse each other's favourites into one row. The nil branch
  /// remains for rows written by older builds; collapsing *those* onto one
  /// shared owner is the tolerable reading, because a build with no authors
  /// could never tell two people apart anyway.
  var mergeKey: String? {
    guard !itemKey.isEmpty else { return nil }
    return (addedBy?.uuidString ?? "-") + "|" + itemKey
  }

  var syncTieBreak: String { "\(itemKey)|\(displayName)" }
}
