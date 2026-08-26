import Foundation

/// One shared row as it travels: a name, a type, and the row's own JSON.
///
/// Deliberately not a `CKRecord`. Everything that decides *what the household
/// ends up saying* lives in this file and is a pure function over these, so it
/// can be tested without an iCloud account, a network or a second phone —
/// which is the same rule `HouseholdMerge` follows and the reason
/// `CloudKitHouseholdTransport` is allowed to be untestable.
struct HouseholdRecordSpec: Equatable, Sendable {
  var recordName: String
  var recordType: String
  var payload: Data
}

/// Turns a `HouseholdSnapshot` into one record per row, and back.
///
/// **Why one record per row rather than one blob.** The snapshot used to
/// travel as a single JSON payload in a single record. That was right when the
/// household shared a shopping list and a week of meals, and stopped being
/// right when it started sharing the pantry:
///
/// - A `CKRecord` field holds 1MB. A stocked pantry is hundreds of rows with
///   brands, barcodes and photo URLs, and the whole household has to fit in
///   that one field alongside the list and the plan.
/// - Every write was read-merge-write of *everything*. A receipt scan
///   registering twenty items rewrote the entire household twenty times, each
///   one racing every other phone.
/// - A blob has no per-row granularity, so nothing downstream can ever say
///   "this item changed" — which is what a notification needs to say.
///
/// **Why the row is still JSON inside the record**, rather than exploded into
/// native `CKRecord` fields. Field-level storage would let CloudKit merge
/// fields, and CloudKit merging fields is precisely what this feature must not
/// do: `HouseholdMerge` decides who wins, by `SyncStamp`, as a whole row. Below
/// that, exploding means hand-mapping every property in both directions (a new
/// way to silently drop a field on every model change) and a CloudKit schema
/// that has to be promoted from development to production field by field.
/// Keeping the row as JSON reuses the tolerant coders the models already have.
enum HouseholdRecordCodec {
  /// Which list a record belongs to.
  ///
  /// The raw value is the CloudKit record type, so renaming a case is a schema
  /// migration and reads like one.
  enum Kind: String, CaseIterable, Sendable {
    case grocery = "GroceryLine"
    case meal = "PlannedMeal"
    case pantry = "PantryItem"
    case favourite = "Favourite"
    case nudge = "UrgentRequest"
    case member = "Member"

    /// Record names are unique per **zone**, not per record type, so the kind
    /// has to be part of the name. Without it two rows of different kinds that
    /// happened to draw the same UUID would be one record, and the second
    /// write would silently replace the first with a payload of the wrong
    /// shape.
    var namePrefix: String {
      switch self {
      case .grocery: "g_"
      case .meal: "m_"
      case .pantry: "p_"
      case .favourite: "f_"
      case .nudge: "u_"
      case .member: "r_"
      }
    }

    func recordName(for id: UUID) -> String { namePrefix + id.uuidString }

    static func of(recordName: String) -> Kind? {
      allCases.first { recordName.hasPrefix($0.namePrefix) }
    }
  }

  /// A `CKRecord` field holds 1MB. One row is a few hundred bytes; the ceiling
  /// exists so a pathological row fails with a sentence rather than with a
  /// CloudKit error nobody can read.
  static let maxPayloadBytes = 900_000

  // MARK: - Coders
  //
  // One pair, shared by both directions, because the two ends have to agree
  // byte for byte. `.iso8601` matches what the old whole-snapshot coder used,
  // so a row written by either build reads the same. The sub-second fields
  // that `.iso8601` would round away — `SyncStamp.updatedAt` and every
  // `deletedAt` — are written as raw `Double`s by the models themselves and
  // are not affected; see the coding notes on `SyncStamp` and `PantryItem`.
  //
  // `.sortedKeys` is not cosmetic: `diff` decides whether to write a record by
  // comparing payload bytes, so encoding has to be deterministic or every sync
  // would rewrite every row.

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  static func encode<T: Encodable>(_ row: T) -> Data? {
    try? encoder.encode(row)
  }

  static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
    try? decoder.decode(type, from: data)
  }

  // MARK: - Snapshot to records

  /// Every row of `snapshot` as a record, tombstones included.
  ///
  /// Tombstones are rows like any other here. A deleted row is *not* a deleted
  /// record: the record has to stay so the deletion can reach the phones that
  /// have not heard about it yet. Records are only ever removed once the
  /// tombstone has outlived `HouseholdMerge.tombstoneGrace` and stopped being
  /// part of the snapshot at all — see `diff`.
  static func specs(for snapshot: HouseholdSnapshot) -> [HouseholdRecordSpec] {
    var dropped = Set<String>()
    return specs(for: snapshot, dropped: &dropped)
  }

  /// As above, but also reports the record names of rows that could not
  /// travel. `dropped` is not bookkeeping: `diff` deletes any recognised
  /// server record the local specs no longer carry, on the assumption that
  /// "no longer carried" means "tombstone collected" — and a row that failed
  /// to encode or outgrew the cap is still alive locally, so reading its
  /// absence as a collection would hard-delete its server record with no
  /// tombstone to tell the other phones why.
  static func specs(for snapshot: HouseholdSnapshot, dropped: inout Set<String>)
    -> [HouseholdRecordSpec]
  {
    var out: [HouseholdRecordSpec] = []
    out.reserveCapacity(
      snapshot.groceries.count + snapshot.meals.count + snapshot.pantry.count
        + snapshot.favourites.count + snapshot.nudges.count + snapshot.roster.count)
    func add<T: Encodable>(_ row: T, id: UUID, kind: Kind) {
      append(row, id: id, kind: kind, to: &out, dropped: &dropped)
    }
    for row in snapshot.groceries { add(row, id: row.id, kind: .grocery) }
    for row in snapshot.meals { add(row, id: row.id, kind: .meal) }
    for row in snapshot.pantry { add(row, id: row.id, kind: .pantry) }
    for row in snapshot.favourites { add(row, id: row.id, kind: .favourite) }
    for row in snapshot.nudges { add(row, id: row.id, kind: .nudge) }
    for row in snapshot.roster { add(row, id: row.id, kind: .member) }
    return out
  }

  private static func append<T: Encodable>(
    _ row: T, id: UUID, kind: Kind, to out: inout [HouseholdRecordSpec],
    dropped: inout Set<String>
  ) {
    // A row that will not encode is dropped rather than thrown. The
    // alternative is failing the whole push over one bad row, which would
    // strand every *other* edit in the household indefinitely. Its name is
    // recorded so `diff` knows the row still exists — see `specs` above.
    guard let payload = encode(row), payload.count <= maxPayloadBytes else {
      dropped.insert(kind.recordName(for: id))
      return
    }
    out.append(
      HouseholdRecordSpec(
        recordName: kind.recordName(for: id), recordType: kind.rawValue, payload: payload))
  }

  // MARK: - Records to snapshot

  /// Rebuilds a snapshot from whatever records we hold.
  ///
  /// Unreadable rows are skipped, not fatal — the same tolerance the stores
  /// apply on disk, and for the same reason: one row written by a build this
  /// one has never met must not cost the household everything else.
  static func snapshot(from specs: [HouseholdRecordSpec]) -> HouseholdSnapshot {
    var out = HouseholdSnapshot()
    for spec in specs {
      // The record's own type is authoritative; the name prefix is the
      // fallback for a record fetched without one.
      let kind = Kind(rawValue: spec.recordType) ?? Kind.of(recordName: spec.recordName)
      switch kind {
      case .grocery:
        if let row = decode(GroceryLine.self, from: spec.payload) { out.groceries.append(row) }
      case .meal:
        if let row = decode(PlannedMeal.self, from: spec.payload) { out.meals.append(row) }
      case .pantry:
        if let row = decode(PantryItem.self, from: spec.payload) { out.pantry.append(row) }
      case .favourite:
        if let row = decode(Favourite.self, from: spec.payload) { out.favourites.append(row) }
      case .nudge:
        if let row = decode(UrgentRequest.self, from: spec.payload) { out.nudges.append(row) }
      case .member:
        if let row = decode(HouseholdRosterEntry.self, from: spec.payload) {
          out.roster.append(row)
        }
      case nil:
        // A record type this build has never heard of. A newer build in the
        // household added it; leaving it alone is the only safe answer.
        continue
      }
    }
    return out
  }

  // MARK: - Diff

  /// What a push has to change on the server.
  struct Diff: Equatable, Sendable {
    /// Records whose payload differs from the server's, plus records the
    /// server has never seen.
    var save: [HouseholdRecordSpec] = []
    /// Record names to remove outright. Only ever collected tombstones.
    var delete: [String] = []

    var isEmpty: Bool { save.isEmpty && delete.isEmpty }
  }

  /// Compares the rows this phone holds against the payloads the server last
  /// gave us, and reports the smallest set of writes that makes them agree.
  ///
  /// Two rules earn their place:
  ///
  /// **Unchanged rows are not rewritten.** Re-saving a byte-identical record
  /// still bumps its change tag, which makes every *other* phone's next fetch
  /// report it as modified — so a household of two phones that both push on a
  /// timer would hand each other the whole pantry forever, and never go quiet.
  ///
  /// **Deletion is only for rows the snapshot has stopped carrying**, which
  /// after `HouseholdMerge` means tombstones that outlived the grace period. A
  /// row the user deleted a minute ago is still in the snapshot, as a
  /// tombstone, and must stay on the server — deleting its record instead
  /// would leave nothing to tell the other phones, and the next one to push
  /// would put the row straight back.
  ///
  /// `dropped` names rows still alive locally whose payload could not be
  /// encoded (see `specs`). They are treated as seen: their absence from
  /// `local` says nothing about tombstones, and deleting their server records
  /// would make the row silently vanish from every other phone while this one
  /// still shows it.
  static func diff(
    local: [HouseholdRecordSpec], server: [String: Data], dropped: Set<String> = []
  ) -> Diff {
    var diff = Diff()
    var seen = dropped
    seen.reserveCapacity(dropped.count + local.count)
    for spec in local {
      seen.insert(spec.recordName)
      if server[spec.recordName] != spec.payload { diff.save.append(spec) }
    }
    for name in server.keys where !seen.contains(name) {
      // Only records this build recognises. A record type a newer build added
      // is not ours to collect, and deleting it would quietly undo whatever
      // feature put it there.
      guard Kind.of(recordName: name) != nil else { continue }
      diff.delete.append(name)
    }
    diff.save.sort { $0.recordName < $1.recordName }
    diff.delete.sort()
    return diff
  }
}
