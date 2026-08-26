import Foundation

/// When a shared row last changed, and which install changed it.
///
/// Every merge decision in `HouseholdMerge` reduces to comparing two of these,
/// so the order defined here has to be **total** — for any two distinct stamps
/// exactly one is greater. A partial order (say, "newer wins, ties are a
/// coin toss") is the classic way a shared list ends up permanently different
/// on two phones: phone A merges (edit1, edit2) and keeps edit1, phone B merges
/// the same pair in the other arrival order and keeps edit2, and neither ever
/// learns it disagrees because both believe they are already converged.
///
/// So: newer `updatedAt` wins, and on an exact timestamp tie the larger
/// `deviceID` wins. Device IDs are distinct per install, so the only remaining
/// tie is a stamp compared with itself.
struct SyncStamp: Codable, Equatable, Sendable, Comparable {
  var updatedAt: Date
  var deviceID: UUID

  init(updatedAt: Date = .now, deviceID: UUID = DeviceIdentity.current) {
    self.updatedAt = updatedAt
    self.deviceID = deviceID
  }

  /// A stamp for a row whose origin is unknown — a tombstone written by a
  /// build that predates stamps, for instance. Sorts below any real device,
  /// which is the conservative reading: we know *when*, not *who*.
  static let unknownDevice = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

  static func < (lhs: SyncStamp, rhs: SyncStamp) -> Bool {
    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
    return compare(lhs.deviceID, rhs.deviceID) == .orderedAscending
  }

  /// Byte-wise UUID order. Deliberately not `uuidString` comparison: string
  /// ordering drags in Unicode collation for what is really a 16-byte number,
  /// and the whole point of this comparison is that two devices agree on it.
  static func compare(_ lhs: UUID, _ rhs: UUID) -> ComparisonResult {
    let a = withUnsafeBytes(of: lhs.uuid) { Array($0) }
    let b = withUnsafeBytes(of: rhs.uuid) { Array($0) }
    for (x, y) in zip(a, b) where x != y {
      return x < y ? .orderedAscending : .orderedDescending
    }
    return .orderedSame
  }

  // MARK: - Coding
  //
  // `updatedAt` is written as a raw `Double` rather than as a `Date`, on
  // purpose. The two stores that hold stamped rows configure their JSON coders
  // differently — `MealPlanStore` uses `.iso8601`, `GroceryListStore` uses the
  // default — and ISO-8601 has no sub-second component, so a Date field would
  // quietly round two edits made 300ms apart into a tie every time it went
  // through disk. A Double survives every coder configuration unchanged.

  enum CodingKeys: String, CodingKey {
    case seconds = "t"
    case deviceID = "d"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    // Deliberately *not* tolerant, unlike every other decode in this feature.
    // A stamp is a claim about *when*, and there is no safe default for it: an
    // absent or mistyped `t` defaulted to 0 reads as 2001-01-01, which is a
    // real, extremely old date. The row would then lose to every tombstone and
    // every stamped edit in the household — including ones it should have
    // beaten — and be silently deleted on both phones. Throwing instead makes
    // the enclosing `try? decodeIfPresent(SyncStamp.self, ...)` yield nil, and
    // an unstamped row is exactly what this is: a row we cannot date. That
    // path is already handled, by `winner`, as "written before stamps existed".
    let seconds = try c.decode(Double.self, forKey: .seconds)
    guard seconds.isFinite else {
      throw DecodingError.dataCorruptedError(
        forKey: .seconds, in: c, debugDescription: "stamp time is not a finite number")
    }
    updatedAt = Date(timeIntervalSinceReferenceDate: seconds)
    // `d` stays tolerant: losing the device only costs the tie-break, and
    // `unknownDevice` is a defined, conservative answer for it.
    deviceID = (try? c.decode(UUID.self, forKey: .deviceID)) ?? Self.unknownDevice
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(updatedAt.timeIntervalSinceReferenceDate, forKey: .seconds)
    try c.encode(deviceID, forKey: .deviceID)
  }
}

/// A UUID that identifies *this install*, stable across launches and unique
/// per phone. Not a user identifier: it exists so the merge tie-break has
/// something to order by when two edits carry the same timestamp.
///
/// Reinstalling the app mints a new one, which is harmless — the old ID simply
/// stops appearing in new stamps.
enum DeviceIdentity {
  private static let defaultsKey = "cookery_device_id_v1"

  static let current: UUID = {
    let defaults = UserDefaults.standard
    if let stored = defaults.string(forKey: defaultsKey), let id = UUID(uuidString: stored) {
      return id
    }
    let fresh = UUID()
    defaults.set(fresh.uuidString, forKey: defaultsKey)
    return fresh
  }()
}

/// Which member of `HouseholdProfile.members` is holding this phone.
///
/// Attribution ("added by Sam") needs a name to hang on a row, and the profile
/// is a list of people with no notion of which one is *you*. The user picks in
/// the sharing screen; until they do, rows are stamped with no author and
/// render with no attribution, which is exactly how every row written before
/// this feature existed renders.
enum HouseholdIdentity {
  /// Who this phone is for anything that must work *before* the user has
  /// picked a name — acknowledging a nudge, most of all.
  ///
  /// `currentMemberID` is nil until somebody chooses themselves in the sharing
  /// screen, which a solo user never does. Anything that keyed off it alone
  /// silently did nothing for them: tapping "I've got it" wrote no
  /// acknowledgement, the banner never cleared, and there was no error to see.
  /// Falling back to the install's own id keeps the meaning honest — "this
  /// device has answered" — and merges exactly the same, because the
  /// acknowledgement set does not care what kind of UUID it holds.
  static var answeringIdentity: UUID { currentMemberID ?? DeviceIdentity.current }

  private static let defaultsKey = "household_me_member_id_v1"

  static var currentMemberID: UUID? {
    get {
      guard let raw = UserDefaults.standard.string(forKey: defaultsKey) else { return nil }
      return UUID(uuidString: raw)
    }
    set {
      if let newValue {
        UserDefaults.standard.set(newValue.uuidString, forKey: defaultsKey)
      } else {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
      }
    }
  }
}
