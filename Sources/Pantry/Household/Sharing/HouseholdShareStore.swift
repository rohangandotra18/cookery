import CloudKit
import Foundation
import Observation
import UIKit

/// Owns the household sync cycle: the transport, the merge, who is in the
/// household, when it last ran and what went wrong.
///
/// **Safe when sharing is off, which is the default.** Every entry point here
/// returns immediately unless the user has opted in, so an install that never
/// touches the sharing screen behaves exactly as it did before this existed —
/// no iCloud calls, no background work, no behaviour change.
@MainActor
@Observable
final class HouseholdShareStore {
  static let shared = HouseholdShareStore()

  // MARK: - Observable state

  private(set) var state: HouseholdTransportState = .unavailable(.notShared)
  private(set) var participants: [HouseholdParticipant] = []
  private(set) var lastSyncedAt: Date?
  /// The last thing that went wrong, or nil. Kept separate from `state` so a
  /// transient failure does not erase the fact that a share exists.
  private(set) var lastIssue: HouseholdSyncIssue?
  private(set) var isSyncing = false

  /// Bumped every time a remote snapshot has been folded into the local
  /// stores. This is how a merge reaches the screen.
  ///
  /// `apply()` writes through `GroceryListStore`/`MealPlanStore` to a file,
  /// and a file is not observable: `GroceryListView.lines` and
  /// `MealPlanView.meals` are plain `@State` arrays that only reload in
  /// `.task`, `.refreshable` and their own edit handlers. Both views live in a
  /// `TabView`, so switching tabs does not re-fire `.task` either. Without
  /// something `@Observable` moving here, the other phone's milk lands on disk
  /// and never appears — the feature looks like it does nothing. The views
  /// watch this counter and reload from the store when it moves.
  private(set) var revision = 0

  /// `HouseholdMember.id` -> name, for "added by Sam" captions. Persisted so
  /// rows keep their attribution across a relaunch even before the first sync.
  private(set) var roster: [HouseholdRosterEntry] = []

  var isEnabled: Bool {
    didSet {
      guard isEnabled != oldValue else { return }
      defaults.set(isEnabled, forKey: Self.enabledKey)
      if isEnabled {
        Task { await start() }
      } else {
        stop()
      }
    }
  }

  // MARK: - Wiring

  private static let enabledKey = "household_sharing_enabled_v1"
  private static let rosterKey = "household_roster_v1"

  private let defaults: UserDefaults
  private let makeTransport: @MainActor () -> any HouseholdTransport
  private var transport: (any HouseholdTransport)?
  private var observation: Task<Void, Never>?
  private var pushInFlight: Task<Void, Never>?
  /// A sync was asked for while one was already running. Set rather than
  /// dropped — see `sync()`.
  /// The sync currently running, so a second caller can await it rather than
  /// firing a duplicate or dropping its own request. Replaces the old
  /// `isSyncing`/`needsResync` pair, which could only report "busy" and never
  /// "here is when it is done".
  private var syncTask: Task<Void, Never>?
  /// Whether a run is already queued behind the one in flight.
  private var hasQueuedSync = false
  /// Bumped per run so a finishing run can tell whether it is still the
  /// current one.
  private var syncGeneration = 0
  private var accountObserver: (any NSObjectProtocol)?
  /// Bumped every time the transport is torn down or replaced, so a sync
  /// already in the air can tell that it belongs to a household this phone has
  /// since left. See `isCurrent(_:)`.
  private var sessionID = 0

  /// The production store. `makeTransport` is a closure rather than an
  /// instance so a disabled install never constructs a `CKContainer` at all.
  ///
  /// And when it *is* enabled, the entitlement is checked first. Building a
  /// `CKContainer` without one is not an error to catch — it raises
  /// `EXC_BREAKPOINT` inside CloudKit and takes the process with it. See
  /// `CloudKitEntitlement`.
  private convenience init() {
    self.init(transport: { () -> any HouseholdTransport in
      CloudKitEntitlement.isPresent
        ? CloudKitHouseholdTransport()
        : UnentitledHouseholdTransport()
    })
  }

  /// Previews and tests inject `LocalLoopbackTransport` here.
  ///
  /// `defaults` is injectable for a reason worth stating: `isEnabled` is the
  /// one piece of this store that outlives the process, and a test that
  /// flipped the *shared* key left the production singleton switched on for
  /// the next real launch. Tests pass a volatile suite so the switch they
  /// throw is their own.
  init(
    transport: @escaping @MainActor () -> any HouseholdTransport,
    defaults: UserDefaults = .standard
  ) {
    self.defaults = defaults
    makeTransport = transport
    isEnabled = defaults.bool(forKey: Self.enabledKey)
    roster = Self.loadRoster()
    if isEnabled {
      Task { [weak self] in await self?.start() }
    }
  }

  // MARK: - Lifecycle

  private func start() async {
    guard isEnabled else { return }
    observeAccountChanges()
    let transport = transport ?? makeTransport()
    self.transport = transport
    state = await transport.state()
    // A blocking condition — not signed in, restricted, no share — is a state
    // to sit in, not a verdict. Returning here without arranging for anything
    // to run again is what makes it permanent: `refreshStatus()` only re-reads
    // `state`, so the poll loop that carries the other phone's edits would
    // never be created for the rest of the process. `refreshStatus()` and the
    // iCloud account observer both come back through here once the condition
    // clears.
    guard state.issue == nil || state.issue?.isTransient == true else { return }
    await sync()
    observeRemote(transport)
    // After the first sync, not before: subscribing needs a zone, and the
    // zone may not exist until `push` creates it. Failure is deliberately
    // swallowed — a household with no push still works, it just hears about a
    // nudge on the next poll instead of within seconds, and reporting that as
    // a sync error would be telling the user about a degradation they cannot
    // act on.
    try? await transport.subscribeToChanges()
    registerForRemotePushes()
  }

  /// Asks iOS for a device token, which is what lets CloudKit's own push
  /// service reach this app. No token is ever seen by Cookery or sent anywhere
  /// — CloudKit holds it, and the entitlement is what authorises the delivery.
  private func registerForRemotePushes() {
    UIApplication.shared.registerForRemoteNotifications()
  }

  /// A silent push arrived: the household changed, and this device was woken
  /// to find out how. Returns whether anything actually moved, which is what
  /// the background-fetch completion handler has to report back to iOS —
  /// reporting `.noData` when there was data is how a system stops waking you.
  @discardableResult
  func handleRemoteNotification() async -> Bool {
    guard isEnabled else { return false }
    let before = revision
    // A push can arrive before anything has started the transport — the app
    // was launched into the background by this very notification. `sync()` is
    // a no-op without one, so the wake-up reported `.noData` and the nudge
    // waited for the next poll or the next launch.
    if transport == nil {
      await start()
    } else {
      await sync()
    }
    return revision != before
  }

  /// Signing in to iCloud, or switching accounts, happens in Settings while
  /// Cookery is in the background. The transport's own `.CKAccountChanged`
  /// observer lives *inside* `remoteChanges()`, which is exactly the thing
  /// that never got started, so the store needs its own.
  private func observeAccountChanges() {
    guard accountObserver == nil else { return }
    accountObserver = NotificationCenter.default.addObserver(
      forName: .CKAccountChanged, object: nil, queue: nil
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.isEnabled else { return }
        // Rebuilt rather than reused: the transport caches which zone this
        // household lives in, and a different iCloud account is a different
        // household. The transport's own account observer lives inside the
        // change stream, which is torn down here along with it.
        self.observation?.cancel()
        self.observation = nil
        self.transport = nil
        // The old transport's own account observer may never have started —
        // it lives inside `remoteChanges()` — so its persisted participant
        // marker is cleared from here as well. See the note on the method.
        CloudKitHouseholdTransport.forgetParticipantZoneSeen()
        // A different iCloud account is a different household, so a push still
        // in the air for the old one must not be merged in either.
        self.sessionID &+= 1
        await self.start()
      }
    }
  }

  private func stop() {
    sessionID &+= 1
    observation?.cancel()
    observation = nil
    pushInFlight?.cancel()
    pushInFlight = nil
    if let accountObserver {
      NotificationCenter.default.removeObserver(accountObserver)
      self.accountObserver = nil
    }
    transport = nil
    participants = []
    syncTask?.cancel()
    syncTask = nil
    hasQueuedSync = false
    isSyncing = false
    state = .unavailable(.notShared)
  }

  private func observeRemote(_ transport: any HouseholdTransport) {
    observation?.cancel()
    observation = Task { [weak self] in
      for await snapshot in transport.remoteChanges() {
        if Task.isCancelled { return }
        await self?.apply(snapshot)
      }
    }
  }

  // MARK: - The cycle

  /// Pushes what this phone knows, folds back what the household knows.
  /// Safe to call from a `.task`, a pull-to-refresh, or after any edit.
  /// Pushes what this phone knows, folds back what the household knows.
  /// Safe to call from a `.task`, a pull-to-refresh, or after any edit.
  ///
  /// Two properties, and the second one is new.
  ///
  /// **No request is dropped.** A sync asked for while one is in flight gets a
  /// run of its own behind it. Returning early instead would lose it: a tick
  /// made while a slow push was parked in CloudKit stays local, and since
  /// polling only ever pulls, nothing pushes it again until the user happens to
  /// pull-to-refresh — items ticked off in the shop reaching nobody.
  ///
  /// **The caller waits for real work.** The old coalescing returned
  /// immediately, which matters to one caller and matters a lot there:
  /// `handleRemoteNotification` tells iOS whether a silent push brought
  /// anything, and answering `.noData` while the fetch it triggered was still
  /// running is how iOS learns this app is not worth waking — and throttles the
  /// pushes that carry household nudges.
  ///
  /// The chain is capped at one queued run. A third caller adds nothing rather
  /// than lengthening the queue, because a sync that has not started yet will
  /// read the same state theirs would.
  ///
  /// Awaiting this function means "the sync I asked for has finished" only when
  /// nothing was already running. When something was, it means "your request is
  /// recorded" — see the deadlock note inside.
  func sync() async {
    guard isEnabled, transport != nil else { return }
    if let inFlight = syncTask {
      // A run is already going. Record that another is wanted, and return
      // *without* awaiting it.
      //
      // Awaiting deadlocked the exact case this branch exists for. The run in
      // flight is inside a network push; the queued run cannot start until that
      // push finishes; and the caller — the shop screen, on the main actor,
      // having just ticked something off — was parked on this line, unable to
      // do the thing that would let the push complete. Both waited for each
      // other. `HouseholdSyncCycleTests` reproduces it exactly and hung the
      // whole suite.
      //
      // The request is not lost: `hasQueuedSync` plus the queued run is the
      // whole point, and callers who need to know when a sync finishes watch
      // `isSyncing` and `revision` rather than this function's return.
      guard !hasQueuedSync else { return }
      hasQueuedSync = true
      enqueue(after: inFlight)
      return
    }
    await run(after: nil)
  }

  /// Starts a run behind `previous` and does not wait for it.
  ///
  /// Goes through `run(after:)` rather than duplicating it, so the generation
  /// counter and the `isSyncing` flag are maintained in exactly one place.
  private func enqueue(after previous: Task<Void, Never>) {
    Task { [weak self] in
      await self?.run(after: previous)
    }
  }

  private func run(after previous: Task<Void, Never>?) async {
    let task = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      self.hasQueuedSync = false
      guard self.isEnabled, let transport = self.transport else { return }
      await self.runSync(transport)
    }
    syncGeneration &+= 1
    let generation = syncGeneration
    syncTask = task
    isSyncing = true
    await task.value
    // Only the run that is still the current one may clear the flags: a later
    // caller may already have queued itself behind us. `Task` is a struct, so
    // this is a generation counter rather than an identity comparison.
    guard syncGeneration == generation else { return }
    syncTask = nil
    isSyncing = false
  }

  private func runSync(_ transport: any HouseholdTransport) async {
    let session = sessionID
    do {
      let merged = try await transport.push(localSnapshot())
      guard isCurrent(session) else { return }
      await apply(merged)
      let people = (try? await transport.participants()) ?? participants
      let next = await transport.state()
      guard isCurrent(session) else { return }
      participants = people
      state = next
      lastSyncedAt = .now
      lastIssue = nil
    } catch {
      // A failed sync is never allowed to touch local rows: the phone's own
      // list is the source of truth until iCloud can be reached again.
      guard isCurrent(session) else { return }
      let issue = CloudKitHouseholdTransport.issue(for: error)
      let next = await transport.state()
      guard isCurrent(session) else { return }
      lastIssue = issue
      state = next
    }
  }

  /// Whether the sync that started in `session` is still the one this store
  /// wants. Checked after **every** suspension point in `runSync`.
  ///
  /// `push` is a whole network round-trip and this store is `@MainActor`, so
  /// the main actor is free throughout it: the user can open Household and
  /// flip sharing off mid-flight, and `stop()` runs to completion before the
  /// push resumes. Nothing cancels the sync — it is held in no task handle
  /// (`pushInFlight` is the debounce timer, not this) and the transport
  /// reached it as a parameter, so nil'ing the property does not disarm it.
  /// Without this check the reply is merged into a list the user has just
  /// detached from sharing, and since `HouseholdMerge` treats a tombstone as
  /// an ordinary edit, what lands is other members' *deletions* — against a
  /// screen that promises leaving deletes nothing.
  private func isCurrent(_ session: Int) -> Bool {
    isEnabled && sessionID == session
  }

  /// Called after a local edit. Coalesces, because ticking four items off a
  /// list in four seconds should be one push, not four.
  func noteLocalChange() {
    guard isEnabled, transport != nil else { return }
    pushInFlight?.cancel()
    pushInFlight = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      await self?.sync()
    }
  }

  /// Folds a remote snapshot into the local stores.
  ///
  /// The one place household data actually reaches the user's files, so the
  /// "nothing merges once you have opted out" rule is stated *here* rather
  /// than left as a property of the two callers.
  ///
  /// Both callers do currently hold it on their own, and it is worth writing
  /// down why, because it is not obvious and it is the kind of thing a
  /// refactor breaks silently. `runSync` re-checks `isCurrent(session)` after
  /// every suspension point. The poll looks weaker — `observeRemote` tests
  /// `Task.isCancelled` and only then calls this — but its `Task` inherits
  /// this store's `@MainActor` isolation, so the check, the call and `stop()`
  /// itself all run on the main actor with no suspension between them, and a
  /// cancellation cannot land in the gap because there is no gap. Move that
  /// loop off the main actor, or make this function await anything, and the
  /// gap appears; this guard is what keeps that from becoming a merge landing
  /// on a list the user has just detached from sharing.
  private func apply(_ snapshot: HouseholdSnapshot) async {
    guard isEnabled else { return }
    GroceryListStore.shared.applyRemote(snapshot.groceries)
    MealPlanStore.shared.applyRemote(snapshot.meals)
    PantryStore.shared.applyRemote(snapshot.pantry)
    FavouriteStore.shared.applyRemote(snapshot.favourites)
    let fresh = NudgeStore.shared.applyRemote(snapshot.nudges)
    mergeRoster(snapshot.roster)
    lastSyncedAt = .now
    // Persisting the merge is only half of it; the screens have to be told.
    revision &+= 1
    // Nudges are the one merged row type that asks for the user's attention
    // rather than waiting to be looked at, so the banner is posted here — the
    // only place a merge is known to have landed. Detached because a merge
    // must not wait on a permission prompt: `apply` is called from the poll
    // loop, and blocking it would stall every other row behind a dialog.
    if !fresh.isEmpty {
      Task { await HouseholdNudgeNotifier.present(fresh) }
    }
  }

  private func localSnapshot() -> HouseholdSnapshot {
    HouseholdSnapshot(
      groceries: GroceryListStore.shared.shareableRaw(),
      meals: MealPlanStore.shared.loadRaw(),
      pantry: PantryStore.shared.shareableRaw(),
      favourites: FavouriteStore.shared.shareableRaw(),
      nudges: NudgeStore.shared.shareableRaw(),
      roster: myRosterEntry().map { [$0] } ?? []
    )
  }

  /// Only this phone's own name goes out. Publishing the whole of
  /// `HouseholdProfile.members` would ship the names of people who never
  /// agreed to be in a shared list.
  private func myRosterEntry() -> HouseholdRosterEntry? {
    guard let id = HouseholdIdentity.currentMemberID,
      let member = HouseholdProfile.shared.members.first(where: { $0.id == id })
    else { return nil }
    let name = member.displayName
    // Re-use the stamp while the name is unchanged. A fresh `SyncStamp()` on
    // every push would change the payload every sync, `HouseholdRecordCodec`
    // would see a diff every time, and two phones would write at each other
    // forever over a name neither of them edited.
    if let known = roster.first(where: { $0.id == id }), known.displayName == name,
      known.stamp != nil
    {
      return known
    }
    let entry = HouseholdRosterEntry(id: id, displayName: name, stamp: SyncStamp())
    // Stored locally as well as pushed, so the stamp survives the next launch
    // and a rename is dated once rather than once per process.
    mergeRoster([entry])
    return entry
  }

  // MARK: - Sharing actions

  /// Creates the share if needed and returns a handle for the system
  /// invitation sheet.
  func invite() async throws -> HouseholdShareTicket {
    let transport = transport ?? makeTransport()
    self.transport = transport
    let ticket = try await transport.makeShare()
    state = await transport.state()
    participants = (try? await transport.participants()) ?? []
    return ticket
  }

  func join(_ ticket: HouseholdShareTicket) async {
    let transport = transport ?? makeTransport()
    self.transport = transport
    do {
      try await transport.join(ticket)
      isEnabled = true
      await start()
    } catch {
      lastIssue = CloudKitHouseholdTransport.issue(for: error)
    }
  }

  /// The system handed us an accepted invitation — the user tapped the link
  /// in Messages and iOS routed it to the app delegate. Turning sharing on
  /// here is the user's own act, so it does not need a second confirmation.
  func acceptShare(_ metadata: CKShare.Metadata) async {
    let transport = transport ?? makeTransport()
    self.transport = transport
    do {
      if let cloud = transport as? CloudKitHouseholdTransport {
        try await cloud.accept(metadata)
      } else {
        // Loopback (previews): the metadata is meaningless, joining is not.
        try await transport.join(
          HouseholdShareTicket(url: metadata.share.url, householdID: "Household"))
      }
      isEnabled = true
      await start()
    } catch {
      lastIssue = CloudKitHouseholdTransport.issue(for: error)
    }
  }

  /// Leaves the household. Local rows are untouched — sharing never owned
  /// them, and a person who leaves keeps the list they were looking at.
  func leave() async {
    guard let transport else {
      isEnabled = false
      return
    }
    do {
      try await transport.leave()
      lastIssue = nil
    } catch {
      lastIssue = CloudKitHouseholdTransport.issue(for: error)
    }
    isEnabled = false
  }

  /// Refreshes state and participants without pushing. Cheap enough for a
  /// screen appearing.
  func refreshStatus() async {
    guard isEnabled else {
      state = .unavailable(.notShared)
      return
    }
    let transport = transport ?? makeTransport()
    self.transport = transport
    let session = sessionID
    let freshState = await transport.state()
    let freshParticipants = (try? await transport.participants()) ?? []
    // The same rule `runSync` follows, and for the same reason — this one is
    // easier to hit, because the sharing toggle lives on the very screen whose
    // `.task` calls this. Switch sharing off while the status fetch is in the
    // air and, without this, the store comes back holding the members of a
    // household the user has just left, and rows keep their "added by …"
    // captions (`showsAttribution` reads `participants.count > 1`).
    guard isCurrent(session) else { return }
    state = freshState
    participants = freshParticipants
    // The user may have gone to Settings, signed in to iCloud and come back.
    // Whatever stopped `start()` short is gone, but nothing else would ever
    // notice: without this the poll loop stays uncreated for the life of the
    // process and the other phone's edits never arrive on their own.
    if observation == nil, state.issue == nil || state.issue?.isTransient == true {
      await start()
    }
  }

  // MARK: - System share sheet

  /// The live `CKShare` and its container, for `UICloudSharingController`.
  /// Nil on the loopback transport (previews, tests) and before the first
  /// invitation exists — the screen shows the invite button instead.
  func cloudShare() async -> (share: CKShare, container: CKContainer)? {
    guard let cloud = transport as? CloudKitHouseholdTransport else { return nil }
    guard let share = try? await cloud.currentShare() else { return nil }
    return (share, cloud.container)
  }

  // MARK: - Attribution

  /// True when a row's author is worth naming. One person in the house means
  /// every row says "you", which is noise.
  ///
  /// Counts *named* people rather than seats. The household size creates blank
  /// rows, so `members.count` is now "how many people live here" rather than
  /// "how many people we can name" — and captioning a list with names nobody
  /// has typed yet puts "Added by Someone" on every line.
  var showsAttribution: Bool {
    HouseholdProfile.shared.namedMembers.count > 1 || roster.count > 1 || participants.count > 1
  }

  /// The name to caption a row with, or nil when the row predates sharing,
  /// was added by this phone, or belongs to someone we have no name for.
  func attribution(for memberID: UUID?) -> String? {
    guard showsAttribution, let memberID else { return nil }
    if memberID == HouseholdIdentity.currentMemberID { return nil }
    if let entry = roster.first(where: { $0.id == memberID }) { return entry.displayName }
    if let member = HouseholdProfile.shared.members.first(where: { $0.id == memberID }) {
      return member.displayName
    }
    return nil
  }

  private func mergeRoster(_ incoming: [HouseholdRosterEntry]) {
    var merged = roster
    for entry in incoming where !entry.displayName.isEmpty {
      if let idx = merged.firstIndex(where: { $0.id == entry.id }) {
        // Newest name wins rather than last-delivered. A pull that arrives
        // after a local rename must not undo the rename.
        merged[idx] = HouseholdRosterEntry.newer(merged[idx], entry)
      } else {
        merged.append(entry)
      }
    }
    guard merged != roster else { return }
    roster = merged.sorted { $0.displayName < $1.displayName }
    Self.saveRoster(roster)
  }

  private static func loadRoster() -> [HouseholdRosterEntry] {
    guard let data = FileStore.read(key: rosterKey),
      let entries = try? JSONDecoder().decode([HouseholdRosterEntry].self, from: data)
    else { return [] }
    return entries
  }

  private static func saveRoster(_ entries: [HouseholdRosterEntry]) {
    if let data = try? JSONEncoder().encode(entries) {
      FileStore.write(data, key: rosterKey)
    }
  }
}
