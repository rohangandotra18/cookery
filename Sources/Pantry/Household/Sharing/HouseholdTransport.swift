import Foundation

// MARK: - What travels

/// Just enough of a household member to caption a row with a name.
///
/// Deliberately *not* `HouseholdMember`: that type carries allergens, and the
/// sharing screen promises in as many words that allergies stay on the device
/// that entered them. Shipping the whole member struct would quietly make
/// that promise false.
struct HouseholdRosterEntry: Codable, Equatable, Sendable, Identifiable {
  var id: UUID = UUID()
  var displayName: String = ""
  /// When this name was last written, and by which device.
  ///
  /// Added because a roster entry without one cannot be *updated*. The merge
  /// used to append an entry only when the id was absent, so the first name a
  /// household ever saw for a person was the only one it ever saw: renaming
  /// yourself in the sharing screen changed your own phone and nothing else,
  /// permanently, because every subsequent push carried the new name and every
  /// merge discarded it as "already known".
  var stamp: SyncStamp?

  init(id: UUID = UUID(), displayName: String = "", stamp: SyncStamp? = nil) {
    self.id = id
    self.displayName = displayName
    self.stamp = stamp
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
  }

  /// Newest name wins, with a total order behind it so two phones that hold
  /// different names for one person converge on the same one rather than
  /// swapping forever.
  ///
  /// An unstamped entry loses to a stamped one — unstamped means "written by a
  /// build without stamps", which is older than anything datable — and an empty
  /// name never displaces a real one, because a phone that has not been named
  /// yet still pushes a roster entry for itself.
  static func newer(_ a: HouseholdRosterEntry, _ b: HouseholdRosterEntry)
    -> HouseholdRosterEntry
  {
    if a.displayName.isEmpty != b.displayName.isEmpty {
      return a.displayName.isEmpty ? b : a
    }
    switch (a.stamp, b.stamp) {
    case let (sa?, sb?):
      if sa != sb { return sa > sb ? a : b }
    case (_?, nil):
      return a
    case (nil, _?):
      return b
    case (nil, nil):
      break
    }
    return a.displayName >= b.displayName ? a : b
  }
}

/// Everything the household shares, and nothing else.
///
/// Allergies, diets, remembered product looks and scan history are absent on
/// purpose and that absence is the feature — see `HouseholdShareView`, which
/// states it to the user. The pantry is *not* on that list: it is shared
/// wholesale, which is what lets everyone see what is actually on the shelves
/// and lets every phone derive the same grocery list.
struct HouseholdSnapshot: Codable, Equatable, Sendable {
  var groceries: [GroceryLine] = []
  var meals: [PlannedMeal] = []
  var pantry: [PantryItem] = []
  var favourites: [Favourite] = []
  var nudges: [UrgentRequest] = []
  /// Names for `addedBy` attribution. Ids only match across devices because
  /// they came from the same shared snapshot.
  var roster: [HouseholdRosterEntry] = []

  init(
    groceries: [GroceryLine] = [], meals: [PlannedMeal] = [],
    pantry: [PantryItem] = [], favourites: [Favourite] = [],
    nudges: [UrgentRequest] = [], roster: [HouseholdRosterEntry] = []
  ) {
    self.groceries = groceries
    self.meals = meals
    self.pantry = pantry
    self.favourites = favourites
    self.nudges = nudges
    self.roster = roster
  }

  var isEmpty: Bool {
    groceries.isEmpty && meals.isEmpty && pantry.isEmpty && favourites.isEmpty
      && nudges.isEmpty && roster.isEmpty
  }

  /// Merges two snapshots row by row. Inherits idempotence and commutativity
  /// from `HouseholdMerge`, which is what lets the transport be careless about
  /// delivery order.
  static func merge(_ local: HouseholdSnapshot, _ remote: HouseholdSnapshot, now: Date = .now)
    -> HouseholdSnapshot
  {
    // Upsert, not append-if-absent. See `HouseholdRosterEntry.newer`.
    var roster = local.roster
    for entry in remote.roster {
      if let index = roster.firstIndex(where: { $0.id == entry.id }) {
        roster[index] = HouseholdRosterEntry.newer(roster[index], entry)
      } else {
        roster.append(entry)
      }
    }
    return HouseholdSnapshot(
      groceries: HouseholdMerge.merge(local: local.groceries, remote: remote.groceries, now: now),
      meals: HouseholdMerge.merge(local: local.meals, remote: remote.meals, now: now),
      pantry: HouseholdMerge.merge(local: local.pantry, remote: remote.pantry, now: now),
      favourites: HouseholdMerge.merge(
        local: local.favourites, remote: remote.favourites, now: now),
      // `UrgentRequest.merge`, not `HouseholdMerge.merge`: acknowledgements
      // are grow-only and have to be unioned rather than won. See the note
      // there — last-writer-wins would drop one of two people saying "got it".
      nudges: UrgentRequest.merge(local: local.nudges, remote: remote.nudges, now: now),
      roster: roster.sorted { $0.displayName < $1.displayName }
    )
  }

  // Tolerant decode, same rule as every other persisted model here. A snapshot
  // written by a newer build carries fields this one has never heard of; the
  // list must survive that rather than decode to nothing.
  enum CodingKeys: String, CodingKey {
    case groceries, meals, pantry, favourites, nudges, roster
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    groceries = (try? c.decode([GroceryLine].self, forKey: .groceries)) ?? []
    meals = (try? c.decode([PlannedMeal].self, forKey: .meals)) ?? []
    // Absent in snapshots written before the pantry was shared, which is
    // exactly what the tolerant decode is for: an older phone in the household
    // pushes a snapshot with no `pantry` key, and that must read as "I have
    // nothing to say about the pantry" rather than as "empty the pantry".
    // `HouseholdMerge` then leaves every local row standing, because a row the
    // remote never mentions is not a deletion.
    pantry = (try? c.decode([PantryItem].self, forKey: .pantry)) ?? []
    favourites = (try? c.decode([Favourite].self, forKey: .favourites)) ?? []
    nudges = (try? c.decode([UrgentRequest].self, forKey: .nudges)) ?? []
    roster = (try? c.decode([HouseholdRosterEntry].self, forKey: .roster)) ?? []
  }

  /// One coder for the wire, so both ends agree about `PlannedMeal.addedAt`.
  /// (The sync fields sidestep this entirely — see `SyncStamp`'s coding note.)
  static func encoded(_ snapshot: HouseholdSnapshot) -> Data? {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try? encoder.encode(snapshot)
  }

  static func decoded(_ data: Data) -> HouseholdSnapshot? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(HouseholdSnapshot.self, from: data)
  }
}

// MARK: - Who is in it

struct HouseholdParticipant: Identifiable, Equatable, Sendable {
  var id: String
  var name: String
  var isOwner: Bool = false
  var isYou: Bool = false
  /// False while an invitation is still outstanding.
  var hasAccepted: Bool = true

  var caption: String {
    if !hasAccepted { return isOwner ? "Owner · invited" : "Invited" }
    if isOwner { return isYou ? "You · owner" : "Owner" }
    return isYou ? "You" : "Sharing"
  }
}

/// A handle on an existing share, enough to hand to the system share sheet or
/// to hand back to `join`.
struct HouseholdShareTicket: Equatable, Sendable {
  var url: URL?
  var householdID: String
}

// MARK: - What can go wrong

/// Every way sharing can be unavailable, phrased for a person.
///
/// Sharing is an opt-in extra on top of an app that works entirely offline, so
/// none of these is an error the user has to act on — each is a calm state the
/// screen can sit in. In particular "not signed in to iCloud" is a sentence,
/// not a crash and not a silent no-op.
enum HouseholdSyncIssue: Equatable, Sendable {
  case notSignedIn
  case restricted
  case offline
  case notShared
  case shareRevoked
  case entitlementMissing
  case temporarilyUnavailable
  case failed(String)

  var title: String {
    switch self {
    case .notSignedIn: "Not signed in to iCloud"
    case .restricted: "iCloud is restricted"
    case .offline: "No connection"
    case .notShared: "Not sharing yet"
    case .shareRevoked: "Sharing ended"
    case .entitlementMissing: "Sharing isn't set up in this build"
    case .temporarilyUnavailable: "iCloud is busy"
    case .failed: "Couldn't sync"
    }
  }

  /// Two or three words for the Settings row's value column.
  ///
  /// `title` is a sentence — right for the card on the sharing screen, far too
  /// long for a right-aligned value beside "Sharing".
  var shortLabel: String {
    switch self {
    case .notSignedIn: "Sign in to iCloud"
    case .restricted: "Restricted"
    case .offline: "Offline"
    case .notShared: "Not shared"
    case .shareRevoked: "Ended"
    case .entitlementMissing: "Unavailable"
    case .temporarilyUnavailable: "iCloud busy"
    case .failed: "Error"
    }
  }

  var message: String {
    switch self {
    case .notSignedIn:
      "Sign in to iCloud in Settings to share your list. Cookery works exactly the same without it — nothing on this phone is lost."
    case .restricted:
      "This device's iCloud account can't use sharing. Everything else in Cookery carries on as normal."
    case .offline:
      "Your list is up to date on this phone. It'll catch up with the household when you're back online."
    case .notShared:
      "Invite someone and your grocery list and planned meals start showing up on their phone too."
    case .shareRevoked:
      "You're no longer part of this household. Your list stayed on this phone exactly as it was."
    case .entitlementMissing:
      // Says which of the two causes it is as far as the app can tell, because
      // they need different fixes and "sharing is off" told nobody anything.
      // The Simulator is stripped of iCloud entitlements outright — there is no
      // setting inside Cookery that can turn this on there.
      """
      Sharing needs iCloud, and this build has no iCloud entitlement.

      The Simulator never has one, so sharing can only be tried on a real       iPhone, signed with a team that has the iCloud.com.aptoswasthy.cookery container       registered. Everything else in Cookery works exactly the same.
      """
    case .temporarilyUnavailable:
      "iCloud isn't ready yet. Cookery will try again shortly."
    case .failed(let reason):
      reason.isEmpty ? "Something went wrong talking to iCloud. Your list is untouched." : reason
    }
  }

  /// True when trying again later is likely to work on its own.
  var isTransient: Bool {
    switch self {
    case .offline, .temporarilyUnavailable, .failed: true
    case .notSignedIn, .restricted, .notShared, .shareRevoked, .entitlementMissing: false
    }
  }
}

enum HouseholdTransportState: Equatable, Sendable {
  /// Signed in, container reachable. `sharing` is false until a share exists.
  case ready(sharing: Bool)
  case unavailable(HouseholdSyncIssue)

  var isSharing: Bool {
    if case .ready(let sharing) = self { return sharing }
    return false
  }

  var issue: HouseholdSyncIssue? {
    if case .unavailable(let issue) = self { return issue }
    return nil
  }
}

struct HouseholdTransportError: Error, Equatable {
  var issue: HouseholdSyncIssue
}

// MARK: - The transport

/// Moving the snapshot between phones. Deliberately thin: every decision that
/// can change what the user sees lives in `HouseholdMerge`, which is pure and
/// fully tested, and everything here is plumbing that cannot be exercised
/// without two signed-in devices.
protocol HouseholdTransport: Sendable {
  func state() async -> HouseholdTransportState
  /// Pushes local rows and returns whatever the household agrees on
  /// afterwards, so the caller can fold the answer straight back in.
  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot
  func pull() async throws -> HouseholdSnapshot
  func participants() async throws -> [HouseholdParticipant]
  /// Creates the share if there isn't one, and returns a handle to it.
  func makeShare() async throws -> HouseholdShareTicket
  func join(_ ticket: HouseholdShareTicket) async throws
  /// Leaves (participant) or stops (owner) the share. Local data is untouched.
  func leave() async throws
  /// Remote edits as they arrive. Finishes when the transport is torn down.
  func remoteChanges() -> AsyncStream<HouseholdSnapshot>
  /// Asks the backing service to wake this device when the household changes.
  ///
  /// Defaulted to a no-op rather than required, because it is the one thing on
  /// this protocol with no meaning off CloudKit: the loopback transport
  /// delivers changes synchronously and has nothing to subscribe to. A
  /// transport that cannot do it simply does not, and the 60-second poll in
  /// `remoteChanges` is what everything still rests on — the subscription only
  /// makes a nudge arrive sooner.
  func subscribeToChanges() async throws
}

extension HouseholdTransport {
  func subscribeToChanges() async throws {}
}

// MARK: - Loopback

/// The stand-in for iCloud used by previews and by every test in
/// `HouseholdSharingTests`. Two `LocalLoopbackTransport`s pointed at one
/// `LoopbackHouseholdCloud` behave like two phones in one household, including
/// going offline and delivering their edits out of order.
final class LoopbackHouseholdCloud: @unchecked Sendable {
  private let lock = NSLock()
  private var snapshot = HouseholdSnapshot()
  private var members: [HouseholdParticipant] = []
  private var listeners: [UUID: AsyncStream<HouseholdSnapshot>.Continuation] = [:]
  private var shared = false

  init() {}

  var isShared: Bool {
    lock.lock()
    defer { lock.unlock() }
    return shared
  }

  func current() -> HouseholdSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return snapshot
  }

  /// Server-side merge. The same pure rules run here as on each device, which
  /// is what makes delivery order irrelevant.
  @discardableResult
  func apply(_ incoming: HouseholdSnapshot, now: Date = .now) -> HouseholdSnapshot {
    lock.lock()
    snapshot = HouseholdSnapshot.merge(snapshot, incoming, now: now)
    let merged = snapshot
    let targets = Array(listeners.values)
    lock.unlock()
    for continuation in targets { continuation.yield(merged) }
    return merged
  }

  func startSharing(as participant: HouseholdParticipant) {
    lock.lock()
    defer { lock.unlock() }
    shared = true
    if !members.contains(where: { $0.id == participant.id }) { members.append(participant) }
  }

  func stopSharing(participantID: String) {
    lock.lock()
    defer { lock.unlock() }
    members.removeAll { $0.id == participantID }
    shared = !members.isEmpty
  }

  func participants() -> [HouseholdParticipant] {
    lock.lock()
    defer { lock.unlock() }
    return members
  }

  func listen() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { continuation in
      let token = UUID()
      lock.lock()
      listeners[token] = continuation
      lock.unlock()
      continuation.onTermination = { [weak self] _ in
        guard let self else { return }
        self.lock.lock()
        self.listeners[token] = nil
        self.lock.unlock()
      }
    }
  }
}

/// One simulated phone.
final class LocalLoopbackTransport: HouseholdTransport, @unchecked Sendable {
  let cloud: LoopbackHouseholdCloud
  let participant: HouseholdParticipant

  private let lock = NSLock()
  private var offline = false
  private var outbox: [HouseholdSnapshot] = []
  private var joined: Bool

  init(cloud: LoopbackHouseholdCloud, name: String, isOwner: Bool = false, joined: Bool = true) {
    self.cloud = cloud
    self.participant = HouseholdParticipant(
      id: name, name: name, isOwner: isOwner, isYou: true)
    self.joined = joined
  }

  /// While offline, pushes queue instead of landing. `deliver()` plays them
  /// back — optionally newest-first, which is the delivery order that breaks
  /// a merge whose tie-break isn't total.
  var isOffline: Bool {
    get {
      lock.lock()
      defer { lock.unlock() }
      return offline
    }
    set {
      lock.lock()
      offline = newValue
      lock.unlock()
    }
  }

  @discardableResult
  func deliver(reversed: Bool = false, now: Date = .now) -> HouseholdSnapshot {
    lock.lock()
    let queued = reversed ? outbox.reversed() : Array(outbox)
    outbox.removeAll()
    lock.unlock()
    for snapshot in queued { cloud.apply(snapshot, now: now) }
    return cloud.current()
  }

  // MARK: HouseholdTransport

  func state() async -> HouseholdTransportState {
    if isOffline { return .unavailable(.offline) }
    let inHousehold = lock.withLock { joined }
    return .ready(sharing: inHousehold && cloud.isShared)
  }

  @discardableResult
  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    let queueing = lock.withLock { () -> Bool in
      if offline { outbox.append(snapshot) }
      return offline
    }
    if queueing { return snapshot }
    return cloud.apply(snapshot)
  }

  func pull() async throws -> HouseholdSnapshot {
    if isOffline { throw HouseholdTransportError(issue: .offline) }
    return cloud.current()
  }

  func participants() async throws -> [HouseholdParticipant] {
    cloud.participants().map {
      var copy = $0
      copy.isYou = $0.id == participant.id
      return copy
    }
  }

  func makeShare() async throws -> HouseholdShareTicket {
    cloud.startSharing(as: participant)
    lock.withLock { joined = true }
    return HouseholdShareTicket(
      url: URL(string: "cookery-loopback://household"), householdID: "loopback")
  }

  func join(_ ticket: HouseholdShareTicket) async throws {
    cloud.startSharing(as: participant)
    lock.withLock { joined = true }
  }

  func leave() async throws {
    cloud.stopSharing(participantID: participant.id)
    lock.withLock { joined = false }
  }

  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    cloud.listen()
  }
}
