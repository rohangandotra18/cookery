import CloudKit
import Foundation

/// The real transport: a `CKShare` over a dedicated record zone in the user's
/// own private CloudKit database.
///
/// **Why CloudKit and not the Worker.** Cookery already talks to a Cloudflare
/// Worker, but that Worker serves a *public* recipe corpus and has no accounts,
/// no per-user storage and nothing to authenticate against. Putting a
/// household's grocery list on it would mean building an account system, and
/// would quietly break the promise the README makes — that Pantry rows stay on
/// the user's own devices. CloudKit keeps the data inside the household's own
/// iCloud, gives us system invitations and revocation for free, and leaves us
/// with no server to run and no personal data to hold.
///
/// **Why a zone-wide share.** One `CKShare` created with
/// `init(recordZoneID:)` covers everything in the zone, so adding a new kind
/// of shared row later needs no re-sharing dance and no record hierarchy with
/// a synthetic root. Participants see the zone in their *shared* database.
///
/// **Why one record per row.** Conflict resolution lives in `HouseholdMerge`,
/// not in CloudKit, and the record layout has to serve that rather than fight
/// it — see `HouseholdRecordCodec`, which owns the layout and every decision
/// that can change what the household ends up saying. This file only moves
/// `CKRecord`s: it fetches zone changes, asks the codec what to write, and
/// hands back whatever CloudKit rejected so the next pass can merge on top.
/// A write is still read-merge-save, retried when the server moved underneath
/// us, and the merge's commutativity is still what makes the retry terminate
/// instead of ping-ponging — only now it happens a row at a time.
///
/// Nothing here can be exercised in the test bundle — it needs a signed build,
/// an iCloud account and a second device — so every decision that can change
/// what the user *sees* was deliberately pushed out of this file.
final class CloudKitHouseholdTransport: HouseholdTransport, @unchecked Sendable {
  /// Matches the `com.apple.developer.icloud-container-identifiers`
  /// entitlement the integrator adds. If the entitlement is absent, every call
  /// below fails with `.missingEntitlement` / `.badContainer` and the store
  /// settles into `.entitlementMissing` — a calm explanatory state, not a crash.
  static let containerIdentifier = "iCloud.com.aptoswasthy.cookery"
  static let zoneName = "Household"
  static let subscriptionID = "household-changes-v1"
  static let payloadKey = "payload"

  /// The single record the household used to live in, before rows were given
  /// records of their own. Read once and deleted — see `retireLegacyRecord`.
  static let recordType = "HouseholdSnapshot"
  static let snapshotRecordName = "snapshot"

  /// CloudKit refuses a modify operation much larger than this. A first sync
  /// of a stocked pantry is easily several hundred rows, so the writes are
  /// chunked rather than assumed to fit.
  static let maxRecordsPerOperation = 200

  /// How often `remoteChanges()` looks for other people's edits.
  ///
  /// Polling, not push: silent pushes need an APS entitlement and a delegate
  /// in the app target, neither of which this feature owns. A minute is
  /// invisible for a shopping list two people edit in the same kitchen, and
  /// the fetch is a no-op when the change token has not moved.
  static let pollInterval: Duration = .seconds(60)

  private struct ResolvedZone: Sendable {
    var zoneID: CKRecordZone.ID
    /// True when we are a participant and the zone lives in the shared DB.
    var isParticipant: Bool
  }

  /// Exposed so the sharing screen can hand the same container to
  /// `UICloudSharingController`; CloudKit refuses a share and a container that
  /// do not match.
  let container: CKContainer
  private let lock = NSLock()
  private var resolvedZone: ResolvedZone?
  /// Every household record we know about, keyed by record name.
  ///
  /// Earns its keep three times over: it answers `pull` without refetching, it
  /// is what `HouseholdRecordCodec.diff` compares against to work out the
  /// smallest set of writes, and it carries each record's **change tag** — the
  /// thing that makes CloudKit reject a save that would clobber somebody
  /// else's edit rather than silently accept it.
  private var cachedRecords: [String: CKRecord] = [:]
  /// True once a zone shared *with* us has been resolved. Kept so that a zone
  /// which later vanishes can be told apart from one that never existed: the
  /// first is "you were removed from the household", the second is "you have
  /// not started one yet", and CloudKit reports both as `zoneNotFound`.
  ///
  /// Backed by `UserDefaults` rather than held in memory, because the
  /// distinction matters most on a cold launch: an in-memory flag is false on
  /// every launch, so a participant whose shared zone could not be found would
  /// fall through to the owner branch of `resolveZone` — and a user who once
  /// owned a solo household before joining this one would silently resolve
  /// their old private zone and merge its stale rows back in. Cleared by
  /// `forgetCaches`, since joining, leaving and switching account genuinely
  /// reset who we are; re-asserted alongside `revoked` in `transportError`,
  /// because a revocation is the one teardown that must survive relaunch.
  private var participantZoneSeen: Bool {
    get { UserDefaults.standard.bool(forKey: Self.participantZoneSeenKey) }
    set { UserDefaults.standard.set(newValue, forKey: Self.participantZoneSeenKey) }
  }
  private static let participantZoneSeenKey = "household_participant_zone_seen_v1"

  /// Clears the persisted participant marker without a transport in hand.
  ///
  /// For `HouseholdShareStore`'s own account observer: the transport's
  /// observer lives inside `remoteChanges()`, which may never have started. A
  /// different iCloud account is a different household, and inheriting the old
  /// account's "I was a participant" would report `.shareRevoked` to a user
  /// who was never in it.
  static func forgetParticipantZoneSeen() {
    UserDefaults.standard.removeObject(forKey: participantZoneSeenKey)
  }
  /// Set when the shared zone we were part of stops existing. Sticky for the
  /// life of the transport, so every later call reports `.shareRevoked`
  /// instead of quietly starting a fresh solo household in the private
  /// database. Cleared by `forgetCaches()`, i.e. by joining or by an account
  /// change.
  private var revoked = false
  /// Deliberately in memory only. A token persisted across launches would
  /// make the first fetch of a cold launch answer "nothing changed" with no
  /// payload cached to go with it, i.e. an empty list. A full fetch per launch
  /// costs one small record.
  private var changeToken: CKServerChangeToken?

  init(containerIdentifier: String = CloudKitHouseholdTransport.containerIdentifier) {
    container = CKContainer(identifier: containerIdentifier)
  }

  // MARK: - State

  func state() async -> HouseholdTransportState {
    do {
      switch try await container.accountStatus() {
      case .available: break
      case .noAccount: return .unavailable(.notSignedIn)
      case .restricted: return .unavailable(.restricted)
      case .temporarilyUnavailable: return .unavailable(.temporarilyUnavailable)
      case .couldNotDetermine: return .unavailable(.temporarilyUnavailable)
      @unknown default: return .unavailable(.temporarilyUnavailable)
      }
    } catch {
      return .unavailable(Self.issue(for: error))
    }
    do {
      let zone = try await resolveZone(creating: false)
      let share = try await fetchShare(zone)
      return .ready(sharing: share != nil)
    } catch let error as HouseholdTransportError where error.issue == .notShared {
      return .ready(sharing: false)
    } catch {
      let issue = Self.issue(for: error)
      // "No zone yet" is not a problem, it is the state before the first
      // invitation goes out.
      return issue == .notShared ? .ready(sharing: false) : .unavailable(issue)
    }
  }

  // MARK: - Snapshot traffic

  func pull() async throws -> HouseholdSnapshot {
    let zone = try await resolveZone(creating: false)
    let database = database(for: zone)
    do {
      // Drained, not sampled.
      //
      // `recordZoneChanges` pages: it sets `moreComing` when the server had
      // more to give than it sent, and the caller is expected to ask again with
      // the token it just got back. Returning after one page meant a household
      // whose changes did not fit in one — a first join, which fetches
      // everything at once, or a big shop checked off in one go — arrived one
      // page per sixty-second poll. The list was visibly incomplete and looked
      // like rows had been lost, when they were only queued behind a cursor
      // nobody was advancing.
      var more = true
      while more {
        let token = lock.withLock { changeToken }
        let changes = try await database.recordZoneChanges(inZoneWith: zone.zoneID, since: token)
        more = lock.withLock {
          for (id, result) in changes.modificationResultsByID {
            guard case .success(let modification) = result,
              Self.isHouseholdRecord(id.recordName)
            else { continue }
            cachedRecords[id.recordName] = modification.record
          }
          for deletion in changes.deletions {
            cachedRecords.removeValue(forKey: deletion.recordID.recordName)
          }
          changeToken = changes.changeToken
          // A page that does not advance the cursor cannot be followed by a
          // different one; believing `moreComing` there would spin forever.
          return changes.moreComing && changes.changeToken != token
        }
      }
      return lock.withLock { snapshotLocked() }
    } catch let error as CKError where error.code == .changeTokenExpired {
      // The server aged our cursor out. Start over from the beginning, cache
      // included — a record deleted while the cursor was stale would otherwise
      // linger here forever, since the fresh fetch only reports what exists.
      lock.withLock {
        changeToken = nil
        cachedRecords.removeAll()
      }
      return try await pull()
    } catch {
      throw transportError(error)
    }
  }

  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    // Warm the cache before working out what to write.
    //
    // Without this the first push of a launch diffs against nothing, mints
    // tagless records for rows the server already holds, and gets every single
    // one back as `serverRecordChanged`. That still converges — the retry
    // merges and saves against the tags it just learned — but it spends a
    // conflict per row on precisely the sync that carries the most of them.
    //
    // `try?` on purpose: a household with no zone yet throws `.notShared` here
    // and has nothing to warm, and a genuine failure is better reported by the
    // write below than by a read the push does not depend on.
    if lock.withLock({ changeToken == nil }) { _ = try? await pull() }
    let zone = try await resolveZone(creating: true)
    let database = database(for: zone)
    var pending = snapshot

    // Bounded, because a household where every attempt loses the race is a
    // household that should be told sync is failing rather than spun on.
    for _ in 0..<4 {
      let (merged, saving, deleting) = lock.withLock {
        () -> (HouseholdSnapshot, [CKRecord], [CKRecord.ID]) in
        // Merge onto everything we know the server holds, so the write
        // includes both sides rather than replacing theirs with ours.
        let merged = HouseholdSnapshot.merge(snapshotLocked(), pending)
        var dropped = Set<String>()
        let local = HouseholdRecordCodec.specs(for: merged, dropped: &dropped)
        let diff = HouseholdRecordCodec.diff(
          local: local, server: serverPayloadsLocked(), dropped: dropped)
        var deleting = diff.delete.map { CKRecord.ID(recordName: $0, zoneID: zone.zoneID) }
        // The household's old single-blob record goes once its contents are
        // safely on rows of their own — which they are, because `snapshotLocked`
        // folded it into `merged` above.
        if cachedRecords[Self.snapshotRecordName] != nil {
          deleting.append(
            CKRecord.ID(recordName: Self.snapshotRecordName, zoneID: zone.zoneID))
        }
        return (merged, diff.save.map { recordLocked(for: $0, in: zone.zoneID) }, deleting)
      }
      if saving.isEmpty && deleting.isEmpty { return merged }

      var contested = false
      for batch in Self.batches(saving: saving, deleting: deleting) {
        contested = try await write(batch, to: database) || contested
      }
      if !contested { return merged }
      pending = merged
    }
    throw HouseholdTransportError(
      issue: .failed("Another device kept changing the list. Try again in a moment."))
  }

  /// Writes one batch and folds the outcome back into the cache. Returns true
  /// when at least one record lost a race and the caller should merge again.
  private func write(
    _ batch: (saving: [CKRecord], deleting: [CKRecord.ID]), to database: CKDatabase
  ) async throws -> Bool {
    let results: (
      saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
      deleteResults: [CKRecord.ID: Result<Void, any Error>]
    )
    do {
      // `atomically: false` on purpose: one contested row must not strand the
      // other nineteen, which is the whole reason rows have records now.
      results = try await database.modifyRecords(
        saving: batch.saving, deleting: batch.deleting,
        savePolicy: .ifServerRecordUnchanged, atomically: false)
    } catch {
      throw transportError(error)
    }

    var contested = false
    var failure: (any Error)?
    lock.withLock {
      for (id, result) in results.saveResults {
        switch result {
        case .success(let saved):
          cachedRecords[id.recordName] = saved
        case .failure(let error):
          guard let ck = error as? CKError else {
            failure = failure ?? error
            continue
          }
          switch ck.code {
          case .serverRecordChanged:
            // Somebody wrote between our read and our write. Keep *their*
            // record — change tag and all — so the next pass merges on top of
            // it and saves against a tag CloudKit will accept.
            if let server = ck.serverRecord { cachedRecords[id.recordName] = server }
            contested = true
          case .unknownItem:
            // The record went away under us. Forget it and let the next pass
            // decide whether it should be recreated.
            cachedRecords.removeValue(forKey: id.recordName)
            contested = true
          default:
            failure = failure ?? error
          }
        }
      }
      for (id, result) in results.deleteResults {
        switch result {
        case .success:
          cachedRecords.removeValue(forKey: id.recordName)
        case .failure(let error):
          // Already gone is the outcome we wanted.
          if let ck = error as? CKError, ck.code == .unknownItem {
            cachedRecords.removeValue(forKey: id.recordName)
            continue
          }
          failure = failure ?? error
        }
      }
    }
    if let failure { throw transportError(failure) }
    return contested
  }

  /// Splits a write into operation-sized pieces. A household's first sync
  /// carries the whole pantry, which is well past what one modify accepts.
  static func batches(saving: [CKRecord], deleting: [CKRecord.ID])
    -> [(saving: [CKRecord], deleting: [CKRecord.ID])]
  {
    var out: [(saving: [CKRecord], deleting: [CKRecord.ID])] = []
    var save = saving[...]
    var delete = deleting[...]
    while !save.isEmpty || !delete.isEmpty {
      let s = save.prefix(maxRecordsPerOperation)
      save = save.dropFirst(s.count)
      let room = maxRecordsPerOperation - s.count
      let d = room > 0 ? delete.prefix(room) : delete.prefix(0)
      delete = delete.dropFirst(d.count)
      out.append((Array(s), Array(d)))
    }
    return out
  }

  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { continuation in
      let poll = Task { [weak self] in
        // Yield only when the snapshot moved. The fetch itself is a no-op
        // when the change token has not advanced, but what a yield sets off
        // is not: every store re-merges and rewrites its file, and the
        // revision bump reloads every list on screen. Without this, an idle
        // household pays five file writes and a full UI reload a minute for
        // the life of the process. The first pull always differs from `nil`,
        // so the stores are still seeded on startup.
        var lastYielded: HouseholdSnapshot?
        while !Task.isCancelled {
          guard let transport = self else { break }
          if let snapshot = try? await transport.pull(), snapshot != lastYielded {
            lastYielded = snapshot
            continuation.yield(snapshot)
          }
          do { try await Task.sleep(for: Self.pollInterval) } catch { break }
        }
        continuation.finish()
      }
      // An account switch invalidates everything we cached about the zone.
      // `nonisolated(unsafe)` because the observer token is only ever read by
      // the termination handler, on whatever thread tears the stream down.
      nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
        forName: .CKAccountChanged, object: nil, queue: nil
      ) { [weak self] _ in
        self?.forgetCaches()
      }
      continuation.onTermination = { _ in
        poll.cancel()
        NotificationCenter.default.removeObserver(observer)
      }
    }
  }

  // MARK: - Waking up

  /// Registers for a silent push whenever anything in the household zone
  /// changes.
  ///
  /// Two subscription types, because the household lives in two different
  /// databases depending on who you are. The owner's rows are in their own
  /// private database, where a zone subscription is what fits; a participant
  /// sees them projected into their shared database, where `CKQuerySubscription`
  /// is not supported at all and `CKDatabaseSubscription` is the only option.
  /// Getting this the wrong way round fails silently — the subscription saves,
  /// and no push ever arrives.
  ///
  /// The notification is deliberately **content-available and nothing else**:
  /// no alert, no badge, no sound. A shared-database subscription cannot carry
  /// field values in an alert body anyway, so the choice is between a generic
  /// "something happened" banner and waking the app to write a real sentence
  /// in the app. `HouseholdNudgeNotifier` does the second.
  ///
  /// Idempotent: saving a subscription that already exists returns the
  /// existing one, so this is safe to call on every launch and after every
  /// account change.
  func subscribeToChanges() async throws {
    let zone = try await resolveZone(creating: false)
    let info = CKSubscription.NotificationInfo()
    info.shouldSendContentAvailable = true
    // `shouldBadge` stays false on purpose. A badge on a shared list is a
    // count of other people's edits, which for a grocery list is most of them.
    let subscription: CKSubscription
    if zone.isParticipant {
      let database = CKDatabaseSubscription(subscriptionID: Self.subscriptionID)
      database.notificationInfo = info
      subscription = database
    } else {
      let zoneSubscription = CKRecordZoneSubscription(
        zoneID: zone.zoneID, subscriptionID: Self.subscriptionID)
      zoneSubscription.notificationInfo = info
      subscription = zoneSubscription
    }
    do {
      _ = try await database(for: zone).save(subscription)
    } catch let error as CKError where error.code == .serverRejectedRequest {
      // Already registered with different settings. Not worth failing a sync
      // over — the poll still covers us, only less promptly.
      return
    } catch {
      throw transportError(error)
    }
  }

  // MARK: - Sharing

  func makeShare() async throws -> HouseholdShareTicket {
    let zone = try await resolveZone(creating: true)
    guard !zone.isParticipant else {
      // Only the owner can invite. A participant re-sharing would need a
      // second share on someone else's zone, which CloudKit does not allow.
      throw HouseholdTransportError(
        issue: .failed("Only the person who started this household can invite others."))
    }
    if let existing = try await fetchShare(zone) {
      return HouseholdShareTicket(url: existing.url, householdID: zone.zoneID.zoneName)
    }
    let share = CKShare(recordZoneID: zone.zoneID)
    share[CKShare.SystemFieldKey.title] = "Our Cookery list" as NSString
    // Household sharing is private by design: no "anyone with the link".
    share.publicPermission = .none
    do {
      guard let saved = try await container.privateCloudDatabase.save(share) as? CKShare else {
        throw HouseholdTransportError(issue: .failed("iCloud didn't return the invitation."))
      }
      return HouseholdShareTicket(url: saved.url, householdID: zone.zoneID.zoneName)
    } catch {
      throw transportError(error)
    }
  }

  /// The live share, for the system invitation sheet. Nil before the first
  /// invitation and for participants.
  func currentShare() async throws -> CKShare? {
    let zone = try await resolveZone(creating: false)
    return try await fetchShare(zone)
  }

  func join(_ ticket: HouseholdShareTicket) async throws {
    guard let url = ticket.url else {
      throw HouseholdTransportError(issue: .failed("That invitation link is incomplete."))
    }
    do {
      let metadata = try await container.shareMetadata(for: url)
      _ = try await container.accept(metadata)
      forgetCaches()
    } catch {
      throw HouseholdTransportError(issue: Self.issue(for: error))
    }
  }

  /// Accepts an invitation the system handed us (the user tapped the link in
  /// Messages). Distinct from `join`, which only has a URL to work from.
  func accept(_ metadata: CKShare.Metadata) async throws {
    do {
      _ = try await container.accept(metadata)
      forgetCaches()
    } catch {
      throw HouseholdTransportError(issue: Self.issue(for: error))
    }
  }

  func participants() async throws -> [HouseholdParticipant] {
    let zone = try await resolveZone(creating: false)
    guard let share = try await fetchShare(zone) else { return [] }
    let mine = share.currentUserParticipant?.participantID
    return share.participants.map { Self.describe($0, isYou: $0.participantID == mine) }
  }

  func leave() async throws {
    let zone: ResolvedZone
    do {
      zone = try await resolveZone(creating: false)
    } catch let error as HouseholdTransportError
      where error.issue == .notShared || error.issue == .shareRevoked
    {
      // Already out — there is no share left to leave, and the rows on this
      // phone were never the share's to begin with.
      forgetCaches()
      return
    }
    do {
      if zone.isParticipant {
        // Deleting the shared zone locally removes us from the household. The
        // owner's copy is untouched, and so is ours: the rows already live in
        // `FileStore` and sharing never owned them.
        _ = try await container.sharedCloudDatabase.deleteRecordZone(withID: zone.zoneID)
      } else {
        // Owner: delete the share, keep the zone. Everyone else drops out and
        // the data stays where it is.
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
        _ = try await container.privateCloudDatabase.deleteRecord(withID: shareID)
      }
    } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
      // Already gone — someone else revoked it first. Nothing to undo.
    } catch {
      throw HouseholdTransportError(issue: Self.issue(for: error))
    }
    forgetCaches()
  }

  // MARK: - The record cache
  //
  // All three assume `lock` is held, and say so rather than taking it, because
  // `push` needs a consistent read of the cache across all three at once.

  /// The household as our cached records describe it.
  private func snapshotLocked() -> HouseholdSnapshot {
    let rows = HouseholdRecordCodec.snapshot(
      from: cachedRecords.values.compactMap(Self.spec(of:)))
    // A household that has not been migrated yet still keeps everything in one
    // blob. Fold it in rather than ignoring it: until the blob is retired it is
    // the only copy of what an older build wrote, and `push` cannot safely
    // delete it before its contents exist as rows.
    guard let legacy = cachedRecords[Self.snapshotRecordName],
      let old = Self.payload(of: legacy)
    else { return rows }
    return HouseholdSnapshot.merge(old, rows)
  }

  /// What the server holds, in the form `HouseholdRecordCodec.diff` compares
  /// against. The legacy blob is deliberately included under its own name so
  /// the diff never mistakes it for a row and never collects it — retiring it
  /// is `push`'s job, and only once its contents are elsewhere.
  private func serverPayloadsLocked() -> [String: Data] {
    var out: [String: Data] = [:]
    out.reserveCapacity(cachedRecords.count)
    for (name, record) in cachedRecords {
      guard let data = Self.payloadData(of: record) else { continue }
      out[name] = data
    }
    return out
  }

  /// The `CKRecord` to save for one row.
  ///
  /// Reuses the cached record when there is one, because its change tag is
  /// what lets CloudKit reject a save that would overwrite somebody's edit —
  /// a freshly minted record carries no tag and is accepted unconditionally.
  /// It is **copied** rather than mutated in place: the cache has to keep
  /// saying what the *server* holds until the save actually lands, or the next
  /// pass would diff against our own unsaved payload and decide there was
  /// nothing to write.
  private func recordLocked(for spec: HouseholdRecordSpec, in zoneID: CKRecordZone.ID) -> CKRecord {
    let record =
      (cachedRecords[spec.recordName]?.copy() as? CKRecord)
      ?? CKRecord(
        recordType: spec.recordType,
        recordID: CKRecord.ID(recordName: spec.recordName, zoneID: zoneID))
    Self.store(spec.payload, in: record)
    return record
  }

  /// Ours to read and ours to write. Everything else in the zone — the
  /// `CKShare` itself, anything a newer build adds — is left strictly alone.
  static func isHouseholdRecord(_ recordName: String) -> Bool {
    HouseholdRecordCodec.Kind.of(recordName: recordName) != nil
      || recordName == snapshotRecordName
  }

  private static func spec(of record: CKRecord) -> HouseholdRecordSpec? {
    guard HouseholdRecordCodec.Kind.of(recordName: record.recordID.recordName) != nil,
      let payload = payloadData(of: record)
    else { return nil }
    return HouseholdRecordSpec(
      recordName: record.recordID.recordName, recordType: record.recordType, payload: payload)
  }

  // MARK: - Zone plumbing

  private func database(for zone: ResolvedZone) -> CKDatabase {
    zone.isParticipant ? container.sharedCloudDatabase : container.privateCloudDatabase
  }

  private func forgetCaches() {
    lock.withLock {
      resolvedZone = nil
      cachedRecords.removeAll()
      changeToken = nil
      participantZoneSeen = false
      revoked = false
    }
  }

  /// Turns a thrown CloudKit error into a transport error, and — when the
  /// error means the zone itself is gone — throws the cached zone away first.
  ///
  /// The cache is the dangerous half. `resolveZone` memoises which zone this
  /// household lives in and never invalidates it, so after the owner stops
  /// sharing, a participant keeps addressing a zone that no longer exists for
  /// the whole session: `push` asks for it `creating: true`, gets the dead
  /// participant zone straight back from the cache, and so never falls through
  /// to any working path. Every local edit fails, silently, while the screen
  /// says sharing is fine.
  private func transportError(_ error: Error) -> HouseholdTransportError {
    guard let ck = error as? CKError, Self.isZoneGone(ck) else {
      return HouseholdTransportError(issue: Self.issue(for: error))
    }
    let wasParticipant = lock.withLock { resolvedZone?.isParticipant ?? participantZoneSeen }
    forgetCaches()
    if wasParticipant {
      lock.withLock {
        revoked = true
        // `forgetCaches` just cleared it, but a revocation must be remembered
        // across launches — see the note on `participantZoneSeen`. `leave()`
        // is what finally clears it.
        participantZoneSeen = true
      }
    }
    return HouseholdTransportError(issue: Self.issue(for: ck, wasParticipant: wasParticipant))
  }

  /// True when CloudKit is saying the record zone we asked about is not there.
  static func isZoneGone(_ error: CKError) -> Bool {
    switch error.code {
    case .zoneNotFound, .userDeletedZone, .permissionFailure:
      return true
    case .partialFailure:
      return (error.partialErrorsByItemID ?? [:]).values
        .compactMap { $0 as? CKError }
        .contains { isZoneGone($0) }
    default:
      return false
    }
  }

  /// Finds the household zone. A zone shared *with* us wins over one we own:
  /// accepting someone's invitation is a deliberate act, and after it their
  /// household is the one the user means.
  private func resolveZone(creating: Bool) async throws -> ResolvedZone {
    if let cached = lock.withLock({ resolvedZone }) { return cached }
    if lock.withLock({ revoked }) { throw HouseholdTransportError(issue: .shareRevoked) }

    // `allRecordZones` on the shared database throws when there is no iCloud
    // account at all; that is reported by `state()`, so that one error is
    // swallowed — the private branch below fails the same way if the guess is
    // wrong. Everything else must propagate: a timeout or rate limit read as
    // "no shared zone" would send a participant down the owner branch below,
    // where `creating: true` mints a private solo zone and the whole session
    // quietly forks the household into it. Nil means "could not look", which
    // is deliberately distinct from "looked and found nothing" — only the
    // second is evidence of anything.
    let sharedZones: [CKRecordZone]?
    do {
      sharedZones = try await container.sharedCloudDatabase.allRecordZones()
    } catch let error as CKError where error.code == .notAuthenticated {
      sharedZones = nil
    } catch {
      throw transportError(error)
    }
    if let zone = sharedZones?.first(where: { $0.zoneID.zoneName == Self.zoneName }) {
      let resolved = ResolvedZone(zoneID: zone.zoneID, isParticipant: true)
      lock.withLock {
        resolvedZone = resolved
        participantZoneSeen = true
      }
      return resolved
    }

    // We were in someone else's household and their zone has left our shared
    // database: they stopped sharing, or removed us. That is `.shareRevoked`,
    // and it must not fall through to the private branch below — creating a
    // zone of our own there would quietly start a second, solo household
    // behind a screen still offering to invite people to the first. Only an
    // actual empty listing counts: a signed-out phone (`sharedZones == nil`)
    // is `.notSignedIn`, which the private branch below reports, not a
    // revocation.
    if sharedZones != nil, lock.withLock({ participantZoneSeen }) {
      lock.withLock { revoked = true }
      throw HouseholdTransportError(issue: .shareRevoked)
    }

    let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
    do {
      _ = try await container.privateCloudDatabase.recordZone(for: zoneID)
      let resolved = ResolvedZone(zoneID: zoneID, isParticipant: false)
      lock.withLock { resolvedZone = resolved }
      return resolved
    } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
      guard creating else { throw HouseholdTransportError(issue: .notShared) }
      do {
        _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID: zoneID))
        let resolved = ResolvedZone(zoneID: zoneID, isParticipant: false)
        lock.withLock { resolvedZone = resolved }
        return resolved
      } catch {
        throw transportError(error)
      }
    } catch {
      throw transportError(error)
    }
  }

  private func fetchShare(_ zone: ResolvedZone) async throws -> CKShare? {
    let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone.zoneID)
    do {
      return try await database(for: zone).record(for: shareID) as? CKShare
    } catch let error as CKError where error.code == .unknownItem {
      return nil
    } catch {
      throw transportError(error)
    }
  }

  // MARK: - Decoding helpers

  /// The legacy single-blob record, decoded and ready to merge onto.
  ///
  /// Kept for the one household state that still needs it: an install that
  /// shared before rows had records of their own. Per-row records never come
  /// through here — an unreadable *row* costs that row and nothing else, which
  /// is `HouseholdRecordCodec.snapshot`'s job.
  ///
  /// A `nil` record means there is no household record yet — an empty
  /// household, which is the right thing to merge onto. A record we *have* but
  /// cannot read is the opposite: the household has state and we do not know
  /// what it is. Reading that as empty and saving over it replaces the whole
  /// household's list and plan with whatever this one phone happens to hold,
  /// on every participant's device — and because the record being saved is the
  /// same one that was fetched, there is no `serverRecordChanged` conflict to
  /// catch it. `pull()` already keeps its cached copy in this situation; the
  /// write path has far more to lose by guessing, so it refuses instead.
  static func remoteSnapshot(from record: CKRecord?) throws -> HouseholdSnapshot {
    guard let record else { return HouseholdSnapshot() }
    guard let snapshot = payload(of: record) else {
      throw HouseholdTransportError(
        issue: .failed(
          "Cookery couldn't read the household's shared list, so it left it alone rather than overwrite it. Updating Cookery on everyone's phone usually sorts this out."
        ))
    }
    return snapshot
  }

  /// Writes a payload into a record, end-to-end encrypted.
  ///
  /// `encryptedValues` rather than a plain field because the sharing screen
  /// tells the user in as many words that only the people they invite can open
  /// this. A plain `CKRecord` field is protected by Apple-held keys unless the
  /// user has Advanced Data Protection switched on, which is a weaker promise
  /// than the screen makes. The field is never queried or sorted on, so the
  /// usual `encryptedValues` restrictions cost nothing here — and changing it
  /// after the first release would be a schema migration with a data-loss
  /// window, so it has to be this way from the start.
  static func store(_ data: Data, in record: CKRecord) {
    record.encryptedValues[payloadKey] = data as NSData
  }

  /// The bytes a record carries, whichever field they were written to.
  static func payloadData(of record: CKRecord) -> Data? {
    // `encryptedValues` first, since that is where `push` writes. The plain
    // field is still read so a record written before the switch stays legible.
    let raw: Any? = record.encryptedValues[payloadKey] ?? record[payloadKey]
    if let value = raw as? Data { return value }
    if let value = raw as? NSData { return value as Data }
    return nil
  }

  /// The legacy single-blob record, decoded. Only `snapshotLocked` and the
  /// migration path call this; a per-row record is decoded by the codec.
  static func payload(of record: CKRecord) -> HouseholdSnapshot? {
    payloadData(of: record).flatMap(HouseholdSnapshot.decoded)
  }

  /// CloudKit only tells us a participant's name once they have accepted and
  /// only if their iCloud contact card carries one, so "Someone" is a real
  /// state rather than a fallback for bugs.
  private static func describe(_ participant: CKShare.Participant, isYou: Bool)
    -> HouseholdParticipant
  {
    let formatted = participant.userIdentity.nameComponents.map {
      PersonNameComponentsFormatter.localizedString(from: $0, style: .default)
    }
    let trimmed = formatted?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return HouseholdParticipant(
      id: participant.participantID,
      name: trimmed.isEmpty ? "Someone" : trimmed,
      isOwner: participant.role == .owner,
      isYou: isYou,
      hasAccepted: participant.acceptanceStatus == .accepted
    )
  }

  /// Turns anything CloudKit can throw into a sentence the sharing screen can
  /// sit in. Unrecognised errors become `.failed` with CloudKit's own
  /// description rather than being swallowed.
  static func issue(for error: Error, wasParticipant: Bool = false) -> HouseholdSyncIssue {
    if let transport = error as? HouseholdTransportError { return transport.issue }
    guard let ck = error as? CKError else {
      return .failed((error as NSError).localizedDescription)
    }
    switch ck.code {
    case .notAuthenticated: return .notSignedIn
    case .managedAccountRestricted: return .restricted
    case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited:
      return .offline
    case .accountTemporarilyUnavailable: return .temporarilyUnavailable
    case .missingEntitlement, .badContainer, .badDatabase: return .entitlementMissing
    // A zone that is not there means two different things. For somebody who
    // has never shared, it is simply the state before the first invitation.
    // For somebody who *was* a participant it means the owner stopped sharing
    // — `userDeletedZone` is only ever the user deleting a zone from the
    // Settings UI, so without this the revoked case reports "Ready to invite"
    // and the carefully written `.shareRevoked` copy is unreachable.
    case .zoneNotFound: return wasParticipant ? .shareRevoked : .notShared
    case .unknownItem: return .notShared
    case .userDeletedZone, .permissionFailure: return .shareRevoked
    case .quotaExceeded:
      return .failed("There isn't enough iCloud storage left to share the list.")
    case .partialFailure:
      let inner = (ck.partialErrorsByItemID ?? [:]).values.compactMap { $0 as? CKError }.first
      return inner.map { issue(for: $0, wasParticipant: wasParticipant) }
        ?? .failed(ck.localizedDescription)
    default:
      return .failed(ck.localizedDescription)
    }
  }
}
