import Foundation

/// "We need coriander for tonight's curry."
///
/// **A record, not just a push.** Silent pushes are low priority and iOS drops
/// or coalesces them freely, so a nudge that existed only as a notification
/// would be lost exactly when the network was worst. As a row it survives a
/// missed push: the next foreground sync finds it and the screen shows it,
/// late rather than never. It also gives `acknowledgedBy` somewhere to live,
/// which is what turns "three people buy coriander" into "Dana's got it".
///
/// **Anyone can raise one.** That was a deliberate call, and CloudKit could
/// not enforce the alternative anyway — every participant holds `.readWrite`
/// on the zone, so restricting it to whoever planned the meal would be an app
/// convention, not a boundary.
struct UrgentRequest: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  /// The dish this is for. Nil for a nudge about the shopping in general.
  var mealID: UUID?
  /// Carried rather than looked up, so a notification can say what it is for
  /// without the receiving phone having to resolve a recipe first — which it
  /// may not be able to do offline, which is when this matters most.
  var mealName: String = ""
  /// The product, keyed the way the pantry keys it. See `Favourite.itemKey`.
  var itemKey: String = ""
  var displayName: String = ""
  var note: String?
  var createdAt: Date = .now
  /// When this stops being worth anyone's attention. A nudge about Tuesday's
  /// dinner is noise on Thursday, and an urgent thing that is never urgent
  /// again teaches people to ignore the ones that are.
  var expiresAt: Date = .now.addingTimeInterval(UrgentRequest.defaultLifetime)
  /// Members who have said they are on it.
  ///
  /// Grow-only, and kept sorted — see `merge`, which unions rather than
  /// picking a winner, and the note there about why the order matters.
  var acknowledgedBy: [UUID] = []

  // MARK: - Household sync

  var stamp: SyncStamp?
  var deletedAt: Date?
  /// Who is asking.
  var addedBy: UUID?

  static let defaultLifetime: TimeInterval = 24 * 60 * 60

  init(
    id: UUID = UUID(),
    mealID: UUID? = nil,
    mealName: String = "",
    itemKey: String = "",
    displayName: String = "",
    note: String? = nil,
    createdAt: Date = .now,
    expiresAt: Date? = nil,
    acknowledgedBy: [UUID] = [],
    stamp: SyncStamp? = nil,
    deletedAt: Date? = nil,
    addedBy: UUID? = nil
  ) {
    self.id = id
    self.mealID = mealID
    self.mealName = mealName
    self.itemKey = itemKey
    self.displayName = displayName
    self.note = note
    self.createdAt = createdAt
    self.expiresAt = expiresAt ?? createdAt.addingTimeInterval(Self.defaultLifetime)
    self.acknowledgedBy = acknowledgedBy
    self.stamp = stamp
    self.deletedAt = deletedAt
    self.addedBy = addedBy
  }

  init(
    needing name: String,
    brand: String? = nil,
    for meal: PlannedMeal?,
    note: String? = nil,
    from author: UUID? = HouseholdIdentity.currentMemberID,
    now: Date = .now
  ) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.init(
      mealID: meal?.id,
      mealName: meal?.recipeName ?? "",
      itemKey: Favourite.key(name: trimmed, brand: brand),
      displayName: trimmed,
      note: note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
      createdAt: now,
      expiresAt: now.addingTimeInterval(Self.defaultLifetime),
      addedBy: author)
  }

  // MARK: - Reading

  func isExpired(at now: Date = .now) -> Bool { now >= expiresAt }

  func isAcknowledged(by member: UUID?) -> Bool {
    guard let member else { return false }
    return acknowledgedBy.contains(member)
  }

  /// The sentence a notification shows. Built on the receiving device from the
  /// record, not carried in the push: a CloudKit zone subscription cannot put
  /// field values in an alert body, and generating it here is both richer and
  /// more private than anything the payload could have said.
  func alertBody(from author: String?) -> String {
    let who = author.map { "\($0) needs" } ?? "Someone needs"
    var line = mealName.isEmpty ? "\(who) \(displayName)." : "\(who) \(displayName) for \(mealName)."
    if let note, !note.isEmpty { line += " \(note)" }
    return line
  }

  // MARK: - Merge

  /// Merges two lists of nudges, unioning acknowledgements.
  ///
  /// `HouseholdMerge` alone is not enough here, and this is the one row type
  /// where that is true. Acknowledgement is **grow-only** — nobody un-says "I
  /// have got it" — so the union of two versions is always the right answer
  /// and never needs an ordering. Last-writer-wins would instead drop one of
  /// two acknowledgements made in the same sync window, and the person whose
  /// tap was discarded would be told about the coriander all over again.
  ///
  /// The union runs *before* `HouseholdMerge` so it survives whichever version
  /// of the row wins on `stamp`, and the result is sorted so two devices
  /// encode byte-identical payloads — otherwise `HouseholdRecordCodec.diff`
  /// would see a change every sync and the two would write at each other
  /// forever.
  /// **Grow-only, but only within one ask.** That qualifier is the whole of
  /// this method's difficulty.
  ///
  /// `NudgeStore.raise` re-asks by reusing the row — same `id`, fresh
  /// `createdAt`, `acknowledgedBy` emptied — because the other phones already
  /// hold that id and a new one would merge as a second nudge alongside a
  /// tombstone shadowing nothing. But an unconditional union then folds the
  /// server's copy of last week's `[sam]` straight back over the emptied list,
  /// `applyRemote` sees Sam has already answered, `unanswered()` filters the
  /// row out, and Sam is never told a second time. Asking again silently did
  /// nothing.
  ///
  /// So the union is scoped to the newest `createdAt` per id: answers to a
  /// superseded ask are dropped, answers to the current one still cannot be
  /// un-said. Both `max` and `formUnion` are order-independent, so this is
  /// still commutative and idempotent, which is what the sync depends on.
  ///
  /// The union is *keyed* by `mergeKey`, though, not by id. Two phones that
  /// notice the same missing thing before ever syncing raise it under two
  /// different ids, and `HouseholdMerge`'s step 2 collapses that pair to one
  /// winner — an answer recorded against the losing id would vanish with it,
  /// and the person who said "I've got it" would be asked all over again on
  /// every phone. Rows sharing a mergeKey under different ids are always
  /// independent concurrent asks (`raise` re-asks by reusing the id), so
  /// folding their answers together never resurrects a superseded one — the
  /// per-id `latestAsk` filter above has already dropped those.
  static func merge(local: [UrgentRequest], remote: [UrgentRequest], now: Date = .now)
    -> [UrgentRequest]
  {
    var latestAsk: [UUID: Date] = [:]
    for row in local + remote {
      latestAsk[row.id] = max(latestAsk[row.id] ?? .distantPast, row.createdAt)
    }
    var acknowledgements: [String: Set<UUID>] = [:]
    for row in local + remote where row.createdAt >= (latestAsk[row.id] ?? .distantPast) {
      acknowledgements[row.mergeKey ?? row.id.uuidString, default: []]
        .formUnion(row.acknowledgedBy)
    }
    var merged = HouseholdMerge.merge(local: local, remote: remote, now: now)
    for index in merged.indices {
      guard let union = acknowledgements[merged[index].mergeKey ?? merged[index].id.uuidString]
      else { continue }
      merged[index].acknowledgedBy = union.sorted {
        SyncStamp.compare($0, $1) == .orderedAscending
      }
    }
    return merged
  }

  // MARK: - Coding

  // Every date here is written as raw seconds, not just `deletedAt`.
  //
  // `NudgeStore.sweep` dates an expiry tombstone at `row.expiresAt` precisely
  // so two phones sweeping the same row minutes apart agree. That only holds
  // if they agree about `expiresAt` to the bit: the store encodes with the
  // default date strategy and the codec with `.iso8601`, which has no
  // sub-second component, so a row that had been through CloudKit and one that
  // had not would round to different instants — and the two phones would take
  // turns writing a "newer" tombstone at each other forever.
  enum CodingKeys: String, CodingKey {
    case id, mealID, mealName, itemKey, displayName, note
    case acknowledgedBy, stamp, addedBy
    case createdAtSeconds = "createdAt"
    case expiresAtSeconds = "expiresAt"
    case deletedAtSeconds = "deletedAt"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    mealID = try? c.decodeIfPresent(UUID.self, forKey: .mealID)
    mealName = (try? c.decode(String.self, forKey: .mealName)) ?? ""
    itemKey = (try? c.decode(String.self, forKey: .itemKey)) ?? ""
    displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
    note = try? c.decodeIfPresent(String.self, forKey: .note)
    let created =
      (try? c.decodeIfPresent(Double.self, forKey: .createdAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) } ?? .now
    createdAt = created
    expiresAt =
      (try? c.decodeIfPresent(Double.self, forKey: .expiresAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
      ?? created.addingTimeInterval(Self.defaultLifetime)
    acknowledgedBy = (try? c.decode([UUID].self, forKey: .acknowledgedBy)) ?? []
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
    deletedAt = (try? c.decodeIfPresent(Double.self, forKey: .deletedAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
    addedBy = try? c.decodeIfPresent(UUID.self, forKey: .addedBy)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encodeIfPresent(mealID, forKey: .mealID)
    try c.encode(mealName, forKey: .mealName)
    try c.encode(itemKey, forKey: .itemKey)
    try c.encode(displayName, forKey: .displayName)
    try c.encodeIfPresent(note, forKey: .note)
    try c.encode(createdAt.timeIntervalSinceReferenceDate, forKey: .createdAtSeconds)
    try c.encode(expiresAt.timeIntervalSinceReferenceDate, forKey: .expiresAtSeconds)
    try c.encode(acknowledgedBy, forKey: .acknowledgedBy)
    try c.encodeIfPresent(stamp, forKey: .stamp)
    try c.encodeIfPresent(deletedAt?.timeIntervalSinceReferenceDate, forKey: .deletedAtSeconds)
    try c.encodeIfPresent(addedBy, forKey: .addedBy)
  }
}

extension UrgentRequest: HouseholdSyncable {
  /// Dish and product, so asking twice for the same thing updates one nudge
  /// rather than laying a second beside it. Two people asking for coriander
  /// for the same curry want one answer between them, not two notifications.
  ///
  /// Deliberately **not** scoped by author, unlike `Favourite.mergeKey`: a
  /// favourite is a statement about a person, a nudge is a statement about the
  /// shopping.
  var mergeKey: String? {
    guard !itemKey.isEmpty else { return nil }
    return (mealID?.uuidString ?? "-") + "|" + itemKey
  }

  var syncTieBreak: String {
    "\(itemKey)|\(displayName)|\(note ?? "")|\(acknowledgedBy.count)"
  }
}
