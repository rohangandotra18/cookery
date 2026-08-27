import CloudKit
import Foundation
import Testing

@testable import Cookery

// MARK: - Fixtures

/// Anchored to the start of the run rather than to a fixed instant: the
/// loopback cloud garbage-collects tombstones against the real clock, so
/// fixtures dated in 2001 would be swept before a test could look at them.
/// Every assertion below is relative, so this stays deterministic.
private let epoch = Date()
private let phoneA = UUID(uuidString: "0000000A-0000-0000-0000-000000000000")!
private let phoneB = UUID(uuidString: "0000000B-0000-0000-0000-000000000000")!

private func at(_ seconds: TimeInterval) -> Date { epoch.addingTimeInterval(seconds) }

private func line(
  _ id: UUID, _ name: String, checked: Bool = false, measure: String? = nil,
  at seconds: TimeInterval? = nil, device: UUID = phoneA, deleted: TimeInterval? = nil,
  addedBy: UUID? = nil
) -> GroceryLine {
  GroceryLine(
    id: id,
    name: name,
    measure: measure,
    checked: checked,
    isManual: true,
    stamp: seconds.map { SyncStamp(updatedAt: at($0), deviceID: device) },
    deletedAt: deleted.map { at($0) },
    addedBy: addedBy
  )
}

private func meal(
  _ id: UUID, _ name: String, day: String?, servings: Int = 2,
  at seconds: TimeInterval? = nil, device: UUID = phoneA, deleted: TimeInterval? = nil
) -> PlannedMeal {
  PlannedMeal(
    id: id,
    recipeID: name.lowercased(),
    recipeName: name,
    day: day,
    servings: servings,
    addedAt: epoch,
    stamp: seconds.map { SyncStamp(updatedAt: at($0), deviceID: device) },
    deletedAt: deleted.map { at($0) }
  )
}

// MARK: - The stamp

struct SyncStampOrderTests {
  @Test func newerAlwaysWins() {
    let older = SyncStamp(updatedAt: at(10), deviceID: phoneB)
    let newer = SyncStamp(updatedAt: at(11), deviceID: phoneA)
    // The later edit wins even though its device sorts lower: the tie-break
    // only ever runs on an exact timestamp tie.
    #expect(newer > older)
  }

  @Test func exactTiesFallToTheLargerDevice() {
    let a = SyncStamp(updatedAt: at(10), deviceID: phoneA)
    let b = SyncStamp(updatedAt: at(10), deviceID: phoneB)
    #expect(b > a)
    #expect(!(a > b))
  }

  @Test func theOrderIsTotalAndAntisymmetric() {
    let stamps = [
      SyncStamp(updatedAt: at(10), deviceID: phoneA),
      SyncStamp(updatedAt: at(10), deviceID: phoneB),
      SyncStamp(updatedAt: at(11), deviceID: phoneA),
    ]
    for x in stamps {
      #expect(!(x < x))
      for y in stamps where x != y {
        // Exactly one direction holds for every distinct pair — that is what
        // stops two phones from disagreeing forever.
        #expect((x < y) != (y < x))
      }
    }
  }

  @Test func subSecondPrecisionSurvivesTheWire() throws {
    // Encoded as a raw Double precisely so an ISO-8601 coder cannot round two
    // edits 300ms apart into a tie.
    let stamp = SyncStamp(updatedAt: at(10.3), deviceID: phoneA)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let round = try decoder.decode(SyncStamp.self, from: encoder.encode(stamp))
    #expect(round == stamp)
    #expect(round > SyncStamp(updatedAt: at(10), deviceID: phoneB))
  }
}

// MARK: - The merge

struct HouseholdMergeTests {
  @Test func lastWriterWinsPerRow() {
    let id = UUID()
    let older = line(id, "milk", checked: false, at: 10, device: phoneA)
    let newer = line(id, "milk", checked: true, at: 20, device: phoneB)
    let merged = HouseholdMerge.merge(local: [older], remote: [newer], now: at(30))
    #expect(merged.count == 1)
    #expect(merged[0].checked)
  }

  @Test func tieBreakIsTotalAndOrderIndependent() {
    let id = UUID()
    let fromA = line(id, "milk", measure: "1 pint", at: 10, device: phoneA)
    let fromB = line(id, "milk", measure: "2 pints", at: 10, device: phoneB)
    let forwards = HouseholdMerge.merge(local: [fromA], remote: [fromB], now: at(30))
    let backwards = HouseholdMerge.merge(local: [fromB], remote: [fromA], now: at(30))
    #expect(forwards == backwards)
    #expect(forwards[0].measure == "2 pints")
  }

  @Test func mergeIsIdempotent() {
    let a = [line(UUID(), "milk", at: 10), line(UUID(), "bread", at: 12)]
    let b = [line(UUID(), "eggs", at: 11, device: phoneB)]
    let once = HouseholdMerge.merge(local: a, remote: b, now: at(30))
    let twice = HouseholdMerge.merge(local: once, remote: b, now: at(30))
    #expect(once == twice)
    #expect(HouseholdMerge.merge(local: once, remote: once, now: at(30)) == once)
  }

  @Test func mergeIsCommutative() {
    let id = UUID()
    let a = [line(id, "milk", checked: true, at: 20, device: phoneA), line(UUID(), "bread", at: 5)]
    let b = [line(id, "milk", at: 10, device: phoneB), line(UUID(), "eggs", at: 7, device: phoneB)]
    #expect(
      HouseholdMerge.merge(local: a, remote: b, now: at(30))
        == HouseholdMerge.merge(local: b, remote: a, now: at(30)))
  }

  @Test func tombstoneBeatsAnOlderEdit() {
    let id = UUID()
    let edited = line(id, "milk", checked: true, at: 10)
    let deleted = line(id, "milk", at: 20, device: phoneB, deleted: 20)
    let merged = HouseholdMerge.merge(local: [edited], remote: [deleted], now: at(30))
    #expect(HouseholdMerge.alive(merged).isEmpty)
    #expect(merged.count == 1, "the tombstone itself is kept so the delete can propagate")
  }

  @Test func tombstoneLosesToANewerEdit() {
    let id = UUID()
    let deleted = line(id, "milk", at: 10, deleted: 10)
    let edited = line(id, "milk", checked: true, at: 20, device: phoneB)
    let merged = HouseholdMerge.merge(local: [deleted], remote: [edited], now: at(30))
    #expect(HouseholdMerge.alive(merged).count == 1)
    #expect(HouseholdMerge.alive(merged)[0].checked)
  }

  @Test func aDeletedRowIsNotResurrectedByTheOtherPhonesNextPush() {
    let id = UUID()
    // Phone A deletes at t=20. Phone B never heard about it and keeps pushing
    // the row it still has from t=10.
    let deletedOnA = line(id, "milk", at: 20, deleted: 20)
    let staleOnB = line(id, "milk", at: 10, device: phoneB)
    var world = HouseholdMerge.merge(local: [deletedOnA], remote: [staleOnB], now: at(30))
    world = HouseholdMerge.merge(local: world, remote: [staleOnB], now: at(40))
    world = HouseholdMerge.merge(local: world, remote: [staleOnB], now: at(50))
    #expect(HouseholdMerge.alive(world).isEmpty)
  }

  @Test func theSameItemTypedOnTwoPhonesConvergesToOneLine() {
    // Different ids: neither phone had ever seen the other's row.
    let onA = line(UUID(), "Milk", at: 10, device: phoneA)
    let onB = line(UUID(), "milk", at: 12, device: phoneB)
    let merged = HouseholdMerge.merge(local: [onA], remote: [onB], now: at(30))
    #expect(merged.count == 1)
    #expect(merged[0].id == onB.id, "the newer of the two survives, id and all")
    #expect(
      HouseholdMerge.merge(local: [onB], remote: [onA], now: at(30)) == merged,
      "and it does so from either direction")
  }

  @Test func butternutSquashIsNotButter() {
    // The merge key is a normalized *whole* name, never a substring. Assert
    // that directly rather than inferring it from a merge that would keep two
    // rows whatever the keys were: what has to hold is that these two names
    // never collide, and that a deletion of one cannot shadow the other.
    #expect(GroceryLine(name: "butter").mergeKey != GroceryLine(name: "butternut squash").mergeKey)
    #expect(GroceryLine(name: "Butter ").mergeKey == GroceryLine(name: "butter").mergeKey)

    // A tombstone shadows a row created independently on another phone by
    // merge key, so a key that was a substring would delete the squash when
    // somebody swiped the butter away.
    let buriedButter = line(UUID(), "butter", at: 20, deleted: 20)
    let squash = line(UUID(), "butternut squash", at: 10, device: phoneB)
    let merged = HouseholdMerge.merge(local: [buriedButter], remote: [squash], now: at(30))
    #expect(HouseholdMerge.alive(merged).map(\.name) == ["butternut squash"])
  }

  @Test func checkedStateSurvivesAMerge() {
    let id = UUID()
    let tickedHere = line(id, "milk", checked: true, at: 20, device: phoneA)
    let staleThere = line(id, "milk", checked: false, at: 10, device: phoneB)
    let merged = HouseholdMerge.merge(local: [tickedHere], remote: [staleThere], now: at(30))
    #expect(merged[0].checked)
    // Carrying the tick through a recompute is `GroceryListStore.refresh`'s
    // job and is exercised against the real store in `GroceryRecomputeTests`.
    #expect(GroceryListStore.checkedKeys(merged) == [PantryStore.normalize("Milk")])
  }

  @Test func tombstonesAreCollectedAfterTheGracePeriodAndNotBefore() {
    let grace = HouseholdMerge.tombstoneGrace
    let row = line(UUID(), "milk", at: 10, deleted: 10)
    let justInside = HouseholdMerge.merge(local: [row], remote: [], now: at(10 + grace - 60))
    #expect(justInside.count == 1)
    let justPast = HouseholdMerge.merge(local: [row], remote: [], now: at(10 + grace + 60))
    #expect(justPast.isEmpty)
  }

  @Test func legacyRowsWithoutStampsMergeSensibly() {
    let id = UUID()
    let legacy = line(id, "milk")
    let stamped = line(id, "milk", checked: true, at: 10, device: phoneB)
    // Anything stamped is newer than something written before stamps existed.
    let merged = HouseholdMerge.merge(local: [legacy], remote: [stamped], now: at(30))
    #expect(merged.count == 1)
    #expect(merged[0].checked)
    #expect(HouseholdMerge.merge(local: [stamped], remote: [legacy], now: at(30)) == merged)
  }

  @Test func twoLegacyRowsStillConvergeDeterministically() {
    let a = line(UUID(), "milk", measure: "1 pint")
    let b = line(UUID(), "Milk", measure: "2 pints")
    let forwards = HouseholdMerge.merge(local: [a], remote: [b], now: at(30))
    let backwards = HouseholdMerge.merge(local: [b], remote: [a], now: at(30))
    #expect(forwards.count == 1)
    #expect(forwards == backwards)
  }

  @Test func plannedMealsMergeByDaySlot() {
    // Two phones each fill Tuesday. One dish per day is the plan screen's
    // whole model, so the loser must not survive as a row nobody can see.
    let mine = meal(UUID(), "Soup", day: "Tue", at: 10, device: phoneA)
    let theirs = meal(UUID(), "Curry", day: "Tue", at: 20, device: phoneB)
    let merged = HouseholdMerge.merge(local: [mine], remote: [theirs], now: at(30))
    #expect(merged.count == 1)
    #expect(merged[0].recipeName == "Curry")
    #expect(HouseholdMerge.merge(local: [theirs], remote: [mine], now: at(30)) == merged)
  }

  @Test func undatedMealsAreNeverCollapsed() {
    // A flat list may legitimately hold the same dish twice.
    let first = meal(UUID(), "Soup", day: nil, at: 10)
    let second = meal(UUID(), "Soup", day: nil, at: 12, device: phoneB)
    let merged = HouseholdMerge.merge(local: [first], remote: [second], now: at(30))
    #expect(merged.count == 2)
  }

  @Test func plannedMealDeletionSurvivesAStalePush() {
    let id = UUID()
    let deleted = meal(id, "Soup", day: "Wed", at: 20, deleted: 20)
    let stale = meal(id, "Soup", day: "Wed", at: 10, device: phoneB)
    let merged = HouseholdMerge.merge(local: [deleted], remote: [stale], now: at(30))
    #expect(HouseholdMerge.alive(merged).isEmpty)
  }
}

// MARK: - Tolerant decoding

struct HouseholdSnapshotDecodingTests {
  @Test func snapshotFromANewerBuildDoesNotWipeTheList() throws {
    // Unknown keys at both levels, exactly what a build one version ahead
    // would write. Every one of them must be ignored, not fatal.
    let json = """
      {
        "groceries": [
          {"id": "\(UUID().uuidString)", "name": "milk", "checked": true,
           "isManual": true, "fromRecipes": [], "sparklePriority": 9,
           "stamp": {"t": 123.5, "d": "\(phoneA.uuidString)", "region": "kitchen"}}
        ],
        "meals": [],
        "roster": [],
        "sharedShoppingCart": {"who": "knows"}
      }
      """
    let snapshot = try #require(HouseholdSnapshot.decoded(Data(json.utf8)))
    #expect(snapshot.groceries.count == 1)
    #expect(snapshot.groceries[0].name == "milk")
    #expect(snapshot.groceries[0].checked)
    #expect(snapshot.groceries[0].stamp?.deviceID == phoneA)
  }

  @Test func anUnreadableStampDoesNotCostTheRow() throws {
    let json = """
      {"groceries": [{"id": "\(UUID().uuidString)", "name": "bread",
        "stamp": "not-an-object", "deletedAt": "yesterday"}], "meals": []}
      """
    let snapshot = try #require(HouseholdSnapshot.decoded(Data(json.utf8)))
    #expect(snapshot.groceries.count == 1)
    #expect(snapshot.groceries[0].name == "bread")
    #expect(snapshot.groceries[0].stamp == nil)
    // An undecodable `deletedAt` must not read as "deleted", nor as an error.
    #expect(snapshot.groceries[0].deletedAt == nil)
  }

  @Test func aTombstoneWithAnUnreadableStampIsStillDatedByItsDeletion() throws {
    // A future build that writes `t` as an ISO string, or any partially
    // corrupt blob. Defaulting the seconds to 0 would decode this as a real
    // stamp dated 2001-01-01, and `HouseholdMerge.orderingStamp` would then
    // report that instead of falling back to `deletedAt` — so the tombstone
    // becomes prehistoric and the very next stale edit resurrects the row.
    let id = UUID()
    let json = """
      {"groceries": [{"id": "\(id.uuidString)", "name": "milk",
        "stamp": {"t": "2026-08-19T12:00:00Z", "d": "\(phoneA.uuidString)"},
        "deletedAt": \(at(20).timeIntervalSinceReferenceDate)}], "meals": []}
      """
    let snapshot = try #require(HouseholdSnapshot.decoded(Data(json.utf8)))
    let tombstone = try #require(snapshot.groceries.first)
    #expect(tombstone.stamp == nil, "a stamp we cannot read is no stamp, not the year 2001")
    #expect(tombstone.deletedAt == at(20))

    let staleEdit = line(id, "milk", checked: true, at: 10, device: phoneB)
    let merged = HouseholdMerge.merge(local: [tombstone], remote: [staleEdit], now: at(30))
    #expect(HouseholdMerge.alive(merged).isEmpty, "the deletion must still beat an older edit")
  }

  @Test func legacyRowsWithNoSyncFieldsDecode() throws {
    let json = """
      {"groceries": [{"id": "\(UUID().uuidString)", "name": "rice", "checked": false,
        "isManual": true, "fromRecipes": ["Curry"]}], "meals": [], "roster": []}
      """
    let snapshot = try #require(HouseholdSnapshot.decoded(Data(json.utf8)))
    #expect(snapshot.groceries[0].fromRecipes == ["Curry"])
    #expect(snapshot.groceries[0].stamp == nil)
  }

  @Test func tombstonesSurviveTheWireCoder() throws {
    // `PlannedMeal` is stored with an ISO-8601 date strategy; `deletedAt` is
    // written as a raw Double so that strategy cannot swallow it. If it ever
    // decodes as nil, deleted meals come back from the dead.
    let deleted = meal(UUID(), "Soup", day: "Mon", at: 10, deleted: 10.25)
    let snapshot = HouseholdSnapshot(meals: [deleted])
    let data = try #require(HouseholdSnapshot.encoded(snapshot))
    let round = try #require(HouseholdSnapshot.decoded(data))
    #expect(round.meals.count == 1)
    #expect(round.meals[0].deletedAt == at(10.25))
    #expect(round.meals[0].stamp == deleted.stamp)
  }

  @Test func groceryTombstonesSurviveTheStoreCoder() throws {
    // The grocery store uses a *different* date strategy from the wire coder.
    let deleted = line(UUID(), "milk", at: 10, deleted: 10.5)
    let data = try JSONEncoder().encode([deleted])
    let round = try JSONDecoder().decode([GroceryLine].self, from: data)
    #expect(round[0].deletedAt == at(10.5))
    #expect(round[0].stamp?.deviceID == phoneA)
  }
}

// MARK: - Two phones

struct HouseholdLoopbackTests {
  @Test func interleavedOfflineEditsConvergeFromBothDirections() async throws {
    func run(deliverAFirst: Bool) async throws -> [String] {
      let cloud = LoopbackHouseholdCloud()
      let a = LocalLoopbackTransport(cloud: cloud, name: "A", isOwner: true)
      let b = LocalLoopbackTransport(cloud: cloud, name: "B")
      _ = try await a.makeShare()
      try await b.join(HouseholdShareTicket(url: nil, householdID: "loopback"))

      // Both go offline and edit. The shared row is touched by both.
      let shared = UUID()
      a.isOffline = true
      b.isOffline = true
      _ = try await a.push(
        HouseholdSnapshot(groceries: [
          line(shared, "milk", checked: true, at: 30, device: phoneA),
          line(UUID(), "bread", at: 31, device: phoneA),
        ]))
      _ = try await b.push(
        HouseholdSnapshot(groceries: [
          line(shared, "milk", checked: false, at: 20, device: phoneB),
          line(UUID(), "eggs", at: 21, device: phoneB),
        ]))

      a.isOffline = false
      b.isOffline = false
      if deliverAFirst {
        a.deliver(now: at(60))
        b.deliver(now: at(60))
      } else {
        b.deliver(now: at(60))
        a.deliver(now: at(60))
      }
      let final = try await a.pull()
      return HouseholdMerge.alive(final.groceries).map(\.name).sorted()
    }

    let forwards = try await run(deliverAFirst: true)
    let backwards = try await run(deliverAFirst: false)
    #expect(forwards == ["bread", "eggs", "milk"])
    #expect(forwards == backwards)
  }

  @Test func outOfOrderDeliveryLandsInTheSamePlace() async throws {
    // One id shared by both runs, so the two snapshots are comparable.
    let id = UUID()
    func run(reversed: Bool) async throws -> HouseholdSnapshot {
      let cloud = LoopbackHouseholdCloud()
      let phone = LocalLoopbackTransport(cloud: cloud, name: "A", isOwner: true)
      _ = try await phone.makeShare()
      phone.isOffline = true
      _ = try await phone.push(
        HouseholdSnapshot(groceries: [line(id, "milk", measure: "1 pint", at: 10)]))
      _ = try await phone.push(
        HouseholdSnapshot(groceries: [line(id, "milk", measure: "2 pints", at: 20)]))
      phone.isOffline = false
      phone.deliver(reversed: reversed, now: at(60))
      return cloud.current()
    }
    let inOrder = try await run(reversed: false)
    let jumbled = try await run(reversed: true)
    #expect(inOrder == jumbled)
    #expect(inOrder.groceries.first?.measure == "2 pints")
  }

  @Test func aDeletionOnOnePhoneReachesTheOther() async throws {
    let cloud = LoopbackHouseholdCloud()
    let a = LocalLoopbackTransport(cloud: cloud, name: "A", isOwner: true)
    let b = LocalLoopbackTransport(cloud: cloud, name: "B")
    _ = try await a.makeShare()
    try await b.join(HouseholdShareTicket(url: nil, householdID: "loopback"))

    let id = UUID()
    _ = try await a.push(HouseholdSnapshot(groceries: [line(id, "milk", at: 10)]))
    _ = try await a.push(
      HouseholdSnapshot(groceries: [line(id, "milk", at: 20, deleted: 20)]))
    // B pushes the copy it still had from before the delete.
    _ = try await b.push(HouseholdSnapshot(groceries: [line(id, "milk", at: 10, device: phoneB)]))

    let seen = try await b.pull()
    #expect(HouseholdMerge.alive(seen.groceries).isEmpty)
  }

  @Test func anOfflinePhoneReportsItselfRatherThanFailingSilently() async throws {
    let cloud = LoopbackHouseholdCloud()
    let phone = LocalLoopbackTransport(cloud: cloud, name: "A", isOwner: true)
    phone.isOffline = true
    #expect(await phone.state() == .unavailable(.offline))
    await #expect(throws: HouseholdTransportError.self) { try await phone.pull() }
  }

  @Test func leavingDoesNotTouchWhatTheHouseholdAlreadyAgreedOn() async throws {
    let cloud = LoopbackHouseholdCloud()
    let a = LocalLoopbackTransport(cloud: cloud, name: "A", isOwner: true)
    _ = try await a.makeShare()
    _ = try await a.push(HouseholdSnapshot(groceries: [line(UUID(), "milk", at: 10)]))
    try await a.leave()
    #expect(cloud.current().groceries.count == 1)
    #expect(await a.state().isSharing == false)
  }

  @Test func everySyncIssueSaysSomethingAPersonCanRead() {
    let issues: [HouseholdSyncIssue] = [
      .notSignedIn, .restricted, .offline, .notShared, .shareRevoked,
      .entitlementMissing, .temporarilyUnavailable, .failed(""),
    ]
    for issue in issues {
      #expect(!issue.title.isEmpty)
      #expect(issue.message.count > 20, "\(issue) needs a real explanation, not a code")
    }
  }
}

// MARK: - Stores

/// Touches the file-backed singletons, so every test here is `@MainActor` and
/// synchronous — the same discipline the existing store suites rely on to stay
/// out of each other's way.
@MainActor
struct HouseholdStoreSyncTests {
  private func freshGrocery() -> GroceryListStore {
    let store = GroceryListStore.shared
    store.clear()
    return store
  }

  @Test func deletingAGroceryLineLeavesATombstoneTheUserNeverSees() {
    let store = freshGrocery()
    store.addManual(name: "Paper towels")
    let id = store.load()[0].id
    store.remove(id: id)
    #expect(store.load().isEmpty)
    let raw = store.loadRaw()
    #expect(raw.count == 1)
    #expect(raw[0].deletedAt != nil)
    store.clear()
  }

  @Test func retypingADeletedItemBringsBackTheSameRow() {
    let store = freshGrocery()
    store.addManual(name: "Rice")
    let id = store.load()[0].id
    store.remove(id: id)
    store.addManual(name: "rice")
    let visible = store.load()
    #expect(visible.count == 1)
    #expect(visible[0].id == id, "reusing the id keeps the household from ending up with two")
    #expect(store.loadRaw().count == 1)
    store.clear()
  }

  @Test func everyGroceryMutationLeavesAStamp() {
    let store = freshGrocery()
    store.addManual(name: "Beans")
    #expect(store.load()[0].stamp != nil)
    let before = store.load()[0].stamp
    store.setChecked(true, id: store.load()[0].id)
    #expect(store.load()[0].stamp != before)
    store.clear()
  }

  @Test func applyingARemoteSnapshotHidesRowsTheOtherPhoneDeleted() {
    let store = freshGrocery()
    store.addManual(name: "Milk")
    let mine = store.load()[0]
    // The other phone deleted the same item, later.
    let theirs = GroceryLine(
      id: mine.id, name: "milk", isManual: true,
      stamp: SyncStamp(updatedAt: .now.addingTimeInterval(60), deviceID: phoneB),
      deletedAt: .now.addingTimeInterval(60))
    store.applyRemote([theirs])
    #expect(store.load().isEmpty)
    store.clear()
  }

  @Test func clearingThePlanTombstonesItRatherThanWipingTheFile() {
    let store = MealPlanStore.shared
    store.clear()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Mon", servings: 2))
    store.removeAll()
    #expect(store.loadAll().isEmpty)
    #expect(store.loadRaw().count == 1)
    #expect(store.loadRaw()[0].deletedAt != nil)
    store.clear()
  }

  @Test func swappingADayTombstonesTheDishItReplaced() {
    let store = MealPlanStore.shared
    store.clear()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Mon", servings: 2))
    store.add(PlannedMeal(recipeID: "2", recipeName: "Curry", day: "Mon", servings: 2))
    #expect(store.loadAll().map(\.recipeName) == ["Curry"])
    let buried = store.loadRaw().filter { $0.deletedAt != nil }
    #expect(buried.map(\.recipeName) == ["Soup"])
    store.clear()
  }

  @Test func applyingARemoteSnapshotResolvesADoubleBookedTuesday() {
    let store = MealPlanStore.shared
    store.clear()
    store.add(PlannedMeal(recipeID: "1", recipeName: "Soup", day: "Tue", servings: 2))
    let theirs = PlannedMeal(
      recipeID: "2", recipeName: "Curry", day: "Tue", servings: 4,
      stamp: SyncStamp(updatedAt: .now.addingTimeInterval(60), deviceID: phoneB))
    store.applyRemote([theirs])
    let plan = store.loadAll()
    #expect(plan.count == 1)
    #expect(plan[0].recipeName == "Curry")
    store.clear()
  }
}

// MARK: - The recompute

private func recipe(_ id: String, _ ingredients: [(String, String)]) -> RecipeDetail {
  RecipeDetail(
    id: id, name: id, category: "", area: "", instructions: "",
    thumbnailURL: nil, youtubeURL: nil, tags: [],
    ingredients: ingredients.map { RecipeIngredient(name: $0.0, measure: $0.1) })
}

/// Deliberately obscure, so a leftover pantry item from another suite cannot
/// match it and quietly cover the line under test.
private let obscureIngredient = "szechuan peppercorns"

private let curry = recipe("curry", [(obscureIngredient, "1 tsp")])

/// Two more of the same, so a test can plan several meals and fail exactly one
/// of the fetches without the dishes colliding with each other.
private let soupIngredient = "lovage root"
private let soup = recipe("soup", [(soupIngredient, "2 sprigs")])
private let stewIngredient = "salsify"
private let stew = recipe("stew", [(stewIngredient, "3 pieces")])

/// The one the pantry-coverage tests stock, kept away from the ingredients
/// every other test watches so putting it in the pantry cannot disturb them.
private let cupboardIngredient = "asafoetida"
private let dal = recipe("dal", [(cupboardIngredient, "1 tsp")])

/// A dish with a peanut in it, plus a marker ingredient that no allergen
/// keyword touches — so a test can tell "the screen removed this dish" from
/// "the screen removed the offending ingredient only".
private let satayMarker = "galangal"
private let satay = recipe("satay", [("peanut butter", "2 tbsp"), (satayMarker, "1 thumb")])

/// The trap. "butternut" is not butter, so a dairy household still shops for
/// this one — the same false friend the README's matching section names, and
/// the reason the recompute reuses `DietaryScreen` instead of growing its own
/// keyword test.
private let squashMarker = "nigella seeds"
private let squashSoup = recipe("squash", [("butternut squash", "1 medium"), (squashMarker, "1 tsp")])

/// The half of `GroceryListStore` that decides what the user sees, driven for
/// real rather than re-implemented in the test: a plan, a recipe source and
/// the actual `refresh()`.
///
/// The recipe source returns without suspending, so each test body runs to
/// completion on the main actor exactly as the synchronous store suites do —
/// which is what keeps them from treading on each other's shared singletons.
@MainActor
@Suite(.serialized)
struct GroceryRecomputeTests {
  private func fresh() -> GroceryListStore {
    MealPlanStore.shared.clear()
    let store = GroceryListStore.shared
    store.clear()
    return store
  }

  private func planCurry() {
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "curry", recipeName: "Chicken Curry", day: "Mon", servings: 4))
  }

  @Test func aDerivedLineThatLeavesThePlanIsTombstonedNotJustForgotten() async throws {
    let store = fresh()
    planCurry()
    let first = await store.refresh(recipes: { _ in curry })
    let derived = try #require(first.first { $0.name == obscureIngredient })
    #expect(!derived.isManual)

    // The user takes Chicken Curry off the plan.
    MealPlanStore.shared.removeAll()
    let second = await store.refresh(recipes: { _ in curry })
    #expect(!second.contains { $0.name == obscureIngredient })

    // Dropping the row from the file without a tombstone tells the household
    // nothing, so the household — which still holds the row — hands it back on
    // the very next sync, and every recompute after this one drops it again.
    let buried = try #require(store.loadRaw().first { $0.id == derived.id })
    #expect(buried.deletedAt != nil)
    #expect(buried.droppedByRecompute)

    // The other phone pushes the copy it still has from before the recompute.
    var stale = derived
    stale.stamp = SyncStamp(updatedAt: .now.addingTimeInterval(-120), deviceID: phoneB)
    store.applyRemote([stale])
    #expect(!store.load().contains { $0.name == obscureIngredient })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func puttingTheMealBackPutsItsIngredientsBack() async throws {
    let store = fresh()
    planCurry()
    _ = await store.refresh(recipes: { _ in curry })
    MealPlanStore.shared.removeAll()
    _ = await store.refresh(recipes: { _ in curry })

    // A recompute drop is not a swipe. Changing your mind about Tuesday's
    // dinner must not leave its ingredients off the list for twelve hours.
    planCurry()
    let back = await store.refresh(recipes: { _ in curry })
    #expect(back.contains { $0.name == obscureIngredient })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func aSwipedLineStaysSwipedThroughARecompute() async throws {
    let store = fresh()
    planCurry()
    let first = await store.refresh(recipes: { _ in curry })
    let derived = try #require(first.first { $0.name == obscureIngredient })

    // The user swipes it away with the meal still planned: re-deriving it on
    // the next refresh would undo the swipe on every phone.
    store.remove(id: derived.id)
    let second = await store.refresh(recipes: { _ in curry })
    #expect(!second.contains { $0.name == obscureIngredient })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func onlyAUserDeletionSuppressesReDerivation() {
    let swiped = line(UUID(), "milk", at: 10, deleted: 10)
    var recomputed = line(UUID(), "bread", at: 10, deleted: 10)
    recomputed.droppedByRecompute = true
    let rows = [swiped, recomputed]

    #expect(GroceryListStore.suppressedKeys(rows, now: at(20)) == ["milk"])
    // And the swipe stops suppressing once the window is over, or next week's
    // plan asking for milk again would look like a broken recompute.
    let later = at(10 + GroceryListStore.derivedDeleteWindow + 60)
    #expect(GroceryListStore.suppressedKeys(rows, now: later).isEmpty)
  }

  @Test func aTickSurvivesTheNextRecomputeAndKeepsItsRow() async throws {
    let store = fresh()
    planCurry()
    let first = await store.refresh(recipes: { _ in curry })
    let derived = try #require(first.first { $0.name == obscureIngredient })
    store.setChecked(true, id: derived.id)

    let second = await store.refresh(recipes: { _ in curry })
    let again = try #require(second.first { $0.name == obscureIngredient })
    #expect(again.checked)
    #expect(again.id == derived.id, "a fresh id per refresh reads as a new item to every phone")
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func editsThatLandWhileTheRecipesAreLoadingAreNotOverwritten() async throws {
    let store = fresh()
    planCurry()
    let first = await store.refresh(recipes: { _ in curry })
    let derived = try #require(first.first { $0.name == obscureIngredient })

    // `refresh` is `@MainActor` and suspends once per planned meal while it
    // fetches the recipe, so other main-actor work runs in those gaps. The two
    // things most likely to land there are the household poll and a tap on a
    // row — so both run from inside the fetch, which is exactly where the real
    // ones land. (Driven from the closure rather than from a second task on
    // purpose: it puts the writes at the same point in `refresh` without
    // actually yielding the actor, which would let the other store suites
    // run and clear the singletons underneath this one.)
    let householdsRow = line(UUID(), "paprika", at: 10, device: phoneB)
    let lines = await store.refresh(recipes: { _ in
      store.addManual(name: "Ketchup")
      store.setChecked(true, id: derived.id)
      store.applyRemote([householdsRow])
      return curry
    })

    let names = lines.map(\.name)
    #expect(names.contains("Ketchup"), "the row the user typed mid-refresh must survive")
    #expect(names.contains("paprika"), "so must the row the household merge brought in")
    #expect(lines.first { $0.id == derived.id }?.checked == true, "and so must the tick")
    store.clear()
    MealPlanStore.shared.clear()
  }

  // MARK: - What a recompute is entitled to delete

  @Test func aPlanThatCouldNotBeReadDeletesNothing() async throws {
    let store = fresh()
    planCurry()
    let first = await store.refresh(recipes: { _ in curry })
    let derived = try #require(first.first { $0.name == obscureIngredient })
    store.setChecked(true, id: derived.id)
    let ticked = try #require(store.loadRaw().first { $0.id == derived.id })

    // A cold launch with no signal: `RecipeService.detailCache` is in-memory
    // only and `PlannedMeal` persists no ingredients, so every fetch returns
    // nil and the derivation is empty. That is "we could not read the plan",
    // which is not the same statement as "the plan asks for nothing" — and
    // the difference is the household's entire list.
    let offline = await store.refresh(recipes: { _ in nil })
    #expect(offline.contains { $0.name == obscureIngredient })

    let after = try #require(store.loadRaw().first { $0.id == derived.id })
    #expect(after == ticked, "the row must come through untouched: not deleted, not re-stamped")
    #expect(store.loadRaw().allSatisfy { $0.deletedAt == nil }, "and no deletion may be authored")
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func oneUnreadableMealHoldsBackTheDeletionsTheOthersWouldAuthor() async throws {
    let store = fresh()
    planCurry()
    let soupMeal = MealPlanStore.shared.add(
      PlannedMeal(recipeID: "soup", recipeName: "Leek Soup", day: "Tue", servings: 4))
    let both = await store.refresh(recipes: { id in id == "curry" ? curry : soup })
    let leek = try #require(both.first { $0.name == soupIngredient })

    // Leek Soup really does leave the plan, and a different dish joins it.
    MealPlanStore.shared.remove(id: soupMeal.id)
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "stew", recipeName: "Winter Stew", day: "Wed", servings: 4))

    // But this recompute could not read Winter Stew. A derivation with a hole
    // in it cannot tell "the plan stopped asking for lovage" from "I never got
    // to see what the plan asks for", so it is entitled to delete nothing.
    let partial = await store.refresh(recipes: { id in id == "curry" ? curry : nil })
    #expect(partial.contains { $0.id == leek.id }, "a partial read must not author deletions")
    #expect(store.loadRaw().first { $0.id == leek.id }?.deletedAt == nil)

    // And the deletion it was owed happens on the next clean read, so this is
    // a deferral rather than a licence to leave stale rows lying about.
    let clean = await store.refresh(recipes: { id in
      id == "curry" ? curry : (id == "stew" ? stew : soup)
    })
    #expect(clean.contains { $0.name == stewIngredient })
    #expect(!clean.contains { $0.id == leek.id })
    let buried = try #require(store.loadRaw().first { $0.id == leek.id })
    #expect(buried.deletedAt != nil)
    // A dish leaving the plan is true for everyone, so this deletion is one
    // the household does have to hear about.
    #expect(!buried.localOnly)
    #expect(store.shareableRaw().contains { $0.id == leek.id && $0.deletedAt != nil })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func aRowMergedInWhileTheRecipesLoadIsNotARowThatLeftThePlan() async throws {
    let store = fresh()
    planCurry()
    _ = await store.refresh(recipes: { _ in curry })

    // Phone B plans a dish and pushes the plan and the rows it derived in one
    // snapshot. `HouseholdShareStore.apply` writes both, and it lands while
    // this refresh is suspended in its fetch — so the derivation completing
    // here was made from a plan that predates the meal those rows came from.
    let theirMeal = PlannedMeal(
      recipeID: "soup", recipeName: "Leek Soup", day: "Tue", servings: 4,
      stamp: SyncStamp(updatedAt: .now, deviceID: phoneB))
    let theirRow = GroceryLine(
      name: soupIngredient, isManual: false, fromRecipes: ["Leek Soup"],
      stamp: SyncStamp(updatedAt: .now, deviceID: phoneB), addedBy: phoneB)

    let lines = await store.refresh(recipes: { _ in
      MealPlanStore.shared.applyRemote([theirMeal])
      store.applyRemote([theirRow])
      return curry
    })

    #expect(lines.contains { $0.id == theirRow.id }, "the merged row must survive the commit")
    #expect(store.loadRaw().first { $0.id == theirRow.id }?.deletedAt == nil)
    store.clear()
    MealPlanStore.shared.clear()
  }

  /// The pantry used to be per-device, so burying a line because this
  /// cupboard held the ingredient had to stay on this phone. Now that the
  /// pantry syncs, everyone shops from the same shelves and the burial is the
  /// household's business like any other.
  @Test func aPantryCoveredLineIsBuriedForTheWholeHousehold() async throws {
    let store = fresh()
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "dal", recipeName: "Tarka Dal", day: "Thu", servings: 4))

    // The other phone derived the line from the shared plan and pushed it.
    let theirs = GroceryLine(
      name: cupboardIngredient, isManual: false, fromRecipes: ["Tarka Dal"],
      stamp: SyncStamp(updatedAt: .now.addingTimeInterval(-60), deviceID: phoneB),
      addedBy: phoneB)
    store.applyRemote([theirs])
    #expect(store.load().contains { $0.id == theirs.id })

    // The pantry covers it, and the pantry is shared — so this is a fact about
    // the household's shelves, not about one cupboard.
    let stocked = PantryItem.from(name: cupboardIngredient)
    PantryStore.shared.add(stocked)
    defer { PantryStore.shared.remove(id: stocked.id) }

    _ = await store.refresh(recipes: { _ in dal })

    // Buried here: nobody in this house needs to buy it.
    #expect(!store.load().contains { $0.id == theirs.id })
    let buried = try #require(store.loadRaw().first { $0.id == theirs.id })
    #expect(buried.deletedAt != nil)
    #expect(!buried.localOnly, "the shelves it is buried against are everybody's shelves")

    // And it goes out, so the person standing in the shop stops being asked
    // for it. The tombstone travels in the same snapshot as the pantry row
    // that justifies it, so it can never land somewhere that disagrees.
    #expect(store.shareableRaw().contains { $0.id == theirs.id })

    // And once the cupboard is empty again it comes back as itself.
    PantryStore.shared.remove(id: stocked.id)
    let back = await store.refresh(recipes: { _ in dal })
    #expect(back.contains { $0.id == theirs.id })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func aDishSomebodyHereIsAllergicToIsNotShoppedFor() async throws {
    let store = fresh()
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "satay", recipeName: "Chicken Satay", day: "Wed", servings: 4))

    // Planned while nobody had a recorded allergy, so no picker screened it.
    let open = await store.refresh(recipes: { _ in satay }, allergens: [])
    let marker = try #require(open.first { $0.name == satayMarker })

    // Sam's peanut allergy goes into Settings afterwards. Settings promises
    // the list keeps allergen dishes out; before this it only ever promised.
    let screened = await store.refresh(recipes: { _ in satay }, allergens: [.peanuts])
    #expect(!screened.contains { $0.name == satayMarker })
    #expect(!screened.contains { $0.name == "peanut butter" })

    // The whole dish goes, not merely the peanut butter: shopping for the
    // other half of a dish nobody can cook is not a smaller version of the
    // right answer.
    let buried = try #require(store.loadRaw().first { $0.id == marker.id })
    #expect(buried.deletedAt != nil)
    #expect(buried.localOnly)

    // And it is a *local* burial. The household profile is not in
    // `HouseholdSnapshot`, so the other phone may have no such allergy; a
    // pushed deletion would strip their list and they would re-derive it
    // anyway, exactly as in the pantry-covered case.
    #expect(!store.shareableRaw().contains { $0.id == marker.id })

    // Nor does it suppress anything once the allergy is gone again.
    let after = await store.refresh(recipes: { _ in satay }, allergens: [])
    #expect(after.contains { $0.id == marker.id })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func anAllergenBurialWaitsForARecomputeThatCouldReadTheWholePlan() async throws {
    let store = fresh()
    // Two dishes, one shared ingredient. Chicken Satay is blocked for Sam;
    // Leek Soup is not, and still wants the same thing.
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "satay", recipeName: "Chicken Satay", day: "Wed", servings: 4))
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "shared", recipeName: "Leek Soup", day: "Thu", servings: 4))
    let shared = recipe("shared", [(satayMarker, "1 thumb")])
    let both = await store.refresh(
      recipes: { id in id == "satay" ? satay : shared }, allergens: [])
    let marker = try #require(both.first { $0.name == satayMarker })

    // Now the allergy exists, and this recompute reads the satay but not the
    // soup — a cold launch that got one request away before the signal died.
    // `allergenBlocked` is therefore a statement about half the plan. Burying
    // on the strength of it takes the ingredient off the list while a dish
    // that is still planned, and still safe, needs it.
    let partial = await store.refresh(
      recipes: { id in id == "satay" ? satay : nil }, allergens: [.peanuts])
    #expect(
      partial.contains { $0.id == marker.id },
      "a half-read plan must not bury a row the half it never read still wants")
    let untouched = try #require(store.loadRaw().first { $0.id == marker.id })
    #expect(untouched.deletedAt == nil)

    // The soup loads, and now the whole plan says the same thing: nothing safe
    // wants it. The deferred burial happens, and is still local-only.
    let whole = await store.refresh(
      recipes: { id in id == "satay" ? satay : recipe("shared", [("leek", "2")]) },
      allergens: [.peanuts])
    #expect(!whole.contains { $0.id == marker.id })
    let buried = try #require(store.loadRaw().first { $0.id == marker.id })
    #expect(buried.deletedAt != nil)
    #expect(buried.localOnly, "still nobody else's business")
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func aDishMergedInFromAnotherPhoneIsScreenedTooNotJustThePickers() async throws {
    let store = fresh()

    // The other phone plans satay and pushes the plan and the rows it derived
    // in one snapshot. Nothing on this phone screened either of them.
    let theirMeal = PlannedMeal(
      recipeID: "satay", recipeName: "Chicken Satay", day: "Wed", servings: 4,
      stamp: SyncStamp(updatedAt: .now, deviceID: phoneB))
    MealPlanStore.shared.applyRemote([theirMeal])
    let theirRow = GroceryLine(
      name: satayMarker, isManual: false, fromRecipes: ["Chicken Satay"],
      stamp: SyncStamp(updatedAt: .now, deviceID: phoneB), addedBy: phoneB)
    store.applyRemote([theirRow])
    #expect(store.load().contains { $0.id == theirRow.id })

    let lines = await store.refresh(recipes: { _ in satay }, allergens: [.peanuts])
    #expect(!lines.contains { $0.id == theirRow.id })
    #expect(store.loadRaw().first { $0.id == theirRow.id }?.localOnly == true)
    #expect(!store.shareableRaw().contains { $0.id == theirRow.id })
    store.clear()
    MealPlanStore.shared.clear()
  }

  @Test func butternutSquashIsStillShoppedForByADairyHousehold() async throws {
    let store = fresh()
    MealPlanStore.shared.add(
      PlannedMeal(recipeID: "squash", recipeName: "Squash Soup", day: "Fri", servings: 4))

    // A bare `contains` reads "butternut squash" as butter and hides a dish
    // the household can eat perfectly well — which is why the recompute calls
    // `DietaryScreen` rather than matching keywords itself.
    let lines = await store.refresh(recipes: { _ in squashSoup }, allergens: [.dairy])
    #expect(lines.contains { $0.name == squashMarker })
    #expect(lines.contains { $0.name == "butternut squash" })
    store.clear()
    MealPlanStore.shared.clear()
  }
}

// MARK: - The sync cycle

/// A transport whose first push parks until the test lets it go, so a second
/// sync can be asked for while the first is genuinely in flight.
private final class GatedTransport: HouseholdTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var parked: CheckedContinuation<Void, Never>?
  private var shouldPark = true

  var pushes: Int { lock.withLock { count } }
  var isParked: Bool { lock.withLock { parked != nil } }

  func state() async -> HouseholdTransportState { .ready(sharing: true) }

  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    let park = lock.withLock { () -> Bool in
      count += 1
      let park = shouldPark
      shouldPark = false
      return park
    }
    if park {
      await withCheckedContinuation { continuation in
        lock.withLock { parked = continuation }
      }
    }
    return snapshot
  }

  func releaseTheParkedPush() {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      let held = parked
      parked = nil
      return held
    }
    continuation?.resume()
  }

  func pull() async throws -> HouseholdSnapshot { HouseholdSnapshot() }
  func participants() async throws -> [HouseholdParticipant] { [] }
  func makeShare() async throws -> HouseholdShareTicket {
    HouseholdShareTicket(url: nil, householdID: "gated")
  }
  func join(_ ticket: HouseholdShareTicket) async throws {}
  func leave() async throws {}
  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { $0.finish() }
  }
}

/// Parks every push until the test lets it go, and answers with an *empty*
/// household — so a merge that should never have happened cannot be mistaken
/// for one that harmlessly changed nothing.
private final class ParkedPushTransport: HouseholdTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var parked: CheckedContinuation<Void, Never>?
  private var returned = 0

  var isParked: Bool { lock.withLock { parked != nil } }
  var pushesReturned: Int { lock.withLock { returned } }

  func state() async -> HouseholdTransportState { .ready(sharing: true) }

  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    await withCheckedContinuation { continuation in
      lock.withLock { parked = continuation }
    }
    lock.withLock { returned += 1 }
    return HouseholdSnapshot()
  }

  func releaseTheParkedPush() {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      let held = parked
      parked = nil
      return held
    }
    continuation?.resume()
  }

  func pull() async throws -> HouseholdSnapshot { HouseholdSnapshot() }
  func participants() async throws -> [HouseholdParticipant] { [] }
  func makeShare() async throws -> HouseholdShareTicket {
    HouseholdShareTicket(url: nil, householdID: "parked")
  }
  func join(_ ticket: HouseholdShareTicket) async throws {}
  func leave() async throws {}
  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { $0.finish() }
  }
}

/// Answers the push immediately and parks the *status* half of the cycle
/// instead — `participants()`. The push guard is already behind us by then, so
/// this is the only way to reach the second one: with the first still in
/// place, a transport that parks the push never gets that far.
private final class ParkedStatusTransport: HouseholdTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var parked: CheckedContinuation<Void, Never>?
  private var returned = 0

  var isParked: Bool { lock.withLock { parked != nil } }
  var fetchesReturned: Int { lock.withLock { returned } }

  func state() async -> HouseholdTransportState { .ready(sharing: true) }

  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    HouseholdSnapshot()
  }

  func participants() async throws -> [HouseholdParticipant] {
    await withCheckedContinuation { continuation in
      lock.withLock { parked = continuation }
    }
    lock.withLock { returned += 1 }
    return [HouseholdParticipant(id: "them", name: "Alex")]
  }

  func releaseTheParkedFetch() {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      let held = parked
      parked = nil
      return held
    }
    continuation?.resume()
  }

  func pull() async throws -> HouseholdSnapshot { HouseholdSnapshot() }
  func makeShare() async throws -> HouseholdShareTicket {
    HouseholdShareTicket(url: nil, householdID: "status")
  }
  func join(_ ticket: HouseholdShareTicket) async throws {}
  func leave() async throws {}
  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { $0.finish() }
  }
}

/// Not signed in to iCloud until the test says so, and remembers whether
/// anybody ever started listening for the other phone's edits.
private final class SignInTransport: HouseholdTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var signedIn = false
  private var count = 0
  private var listener: AsyncStream<HouseholdSnapshot>.Continuation?

  var pushes: Int { lock.withLock { count } }
  var isObserving: Bool { lock.withLock { listener != nil } }

  func signIn() { lock.withLock { signedIn = true } }

  func state() async -> HouseholdTransportState {
    lock.withLock { signedIn } ? .ready(sharing: true) : .unavailable(.notSignedIn)
  }

  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot {
    lock.withLock { count += 1 }
    return snapshot
  }

  func pull() async throws -> HouseholdSnapshot { HouseholdSnapshot() }
  func participants() async throws -> [HouseholdParticipant] { [] }
  func makeShare() async throws -> HouseholdShareTicket {
    HouseholdShareTicket(url: nil, householdID: "signin")
  }
  func join(_ ticket: HouseholdShareTicket) async throws {}
  func leave() async throws {}

  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { continuation in
      lock.withLock { listener = continuation }
    }
  }

  /// The other phone's edit arriving on the poll.
  func deliver(_ snapshot: HouseholdSnapshot) {
    lock.withLock { listener }?.yield(snapshot)
  }
}

@MainActor
@Suite(.serialized)
struct HouseholdSyncCycleTests {
  private func waitUntil(
    _ condition: @MainActor () -> Bool, within: Duration = .seconds(5)
  ) async -> Bool {
    let deadline = ContinuousClock.now + within
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
  }

  /// A `UserDefaults` suite of this test's own, so flipping sharing on cannot
  /// reach the production singleton's flag.
  ///
  /// It used to write the real key and clean up afterwards, which is only
  /// sound while every test passes: a suite that crashed or was interrupted
  /// left sharing switched *on* for the next launch of the actual app. These
  /// tests also run in parallel, so one test's cleanup could land in the
  /// middle of another's setup.
  private func volatileDefaults() -> UserDefaults {
    let suite = "pantry.tests.sharing.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  private func tearDown(_ store: HouseholdShareStore) {
    store.isEnabled = false
  }

  @Test func aSyncAskedForWhileOneIsRunningIsCoalescedNotDropped() async {
    let transport = GatedTransport()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())
    store.isEnabled = true
    #expect(await waitUntil { transport.isParked }, "the first push should be in flight")

    // The user ticks an item off in the shop while that push is still in the
    // air. Returning here without recording the request loses the tick: the
    // poll only ever pulls, so nothing pushes again until the user happens to
    // pull-to-refresh.
    await store.sync()
    #expect(transport.pushes == 1, "and it must not start a second push in parallel")

    transport.releaseTheParkedPush()
    #expect(
      await waitUntil { transport.pushes == 2 },
      "the coalesced sync has to run once the first one finishes")
    tearDown(store)
  }

  @Test func signingInToICloudLaterStillGetsTheHouseholdRunning() async {
    let transport = SignInTransport()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())

    // Sharing switched on while signed out of iCloud: a calm state to sit in,
    // not a verdict for the rest of the process.
    store.isEnabled = true
    #expect(await waitUntil { store.state.issue == .notSignedIn })
    #expect(transport.pushes == 0)
    #expect(!transport.isObserving)

    // The user signs in to iCloud in Settings and comes back to the screen.
    // Nothing else in the app ever calls `start()` again.
    transport.signIn()
    await store.refreshStatus()
    #expect(transport.pushes == 1)
    #expect(await waitUntil { transport.isObserving }, "the poll has to be listening now")

    // And a merge has to reach the screen, not merely the file: the two views
    // hold plain `@State` arrays and reload only when this moves.
    let before = store.revision
    transport.deliver(HouseholdSnapshot(groceries: [line(UUID(), "milk", at: 10, device: phoneB)]))
    #expect(await waitUntil { store.revision > before })
    tearDown(store)
  }

  @Test func aPushParkedWhenSharingIsSwitchedOffIsNotMergedInAfterwards() async {
    let transport = ParkedPushTransport()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())
    store.isEnabled = true
    #expect(await waitUntil { transport.isParked }, "the first push should be in flight")

    // The user opens Household and turns sharing off while that push is still
    // parked in CloudKit. `stop()` runs to completion — the store is
    // `@MainActor`, and nothing cancels a sync already in the air: it is held
    // in no task handle and `transport` reached it as a parameter.
    store.isEnabled = false

    transport.releaseTheParkedPush()
    #expect(await waitUntil { transport.pushesReturned == 1 })
    for _ in 0..<20 { await Task.yield() }

    // The reply must not be folded into a list the user has just detached
    // from sharing. `apply` treats other members' tombstones as ordinary
    // edits, so what lands is their deletions, not merely their additions —
    // against a screen that promises leaving deletes nothing.
    #expect(store.revision == 0, "no household merge may land after opting out")
    #expect(store.lastSyncedAt == nil, "nor may the status line claim one did")
  }

  @Test func aStatusReplyLandingAfterOptOutDoesNotReviveTheSharingScreen() async {
    let transport = ParkedStatusTransport()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())
    store.isEnabled = true
    #expect(await waitUntil { transport.isParked }, "the participants fetch should be in flight")

    // The push half is already done and merged, so the guard that covers it
    // cannot be what saves us here. This is the second one.
    store.isEnabled = false
    #expect(store.state.issue == .notShared)

    transport.releaseTheParkedFetch()
    #expect(await waitUntil { transport.fetchesReturned == 1 })
    for _ in 0..<20 { await Task.yield() }

    // Left unguarded, the reply repaints the Household screen as a live share
    // with a member in it, for a household the user has just left.
    #expect(store.state.issue == .notShared, "the screen must still read as not sharing")
    #expect(store.participants.isEmpty, "nor may it list the household's members")
  }

  @Test func aStatusRefreshLandingAfterOptOutDoesNotReviveTheSharingScreenEither() async {
    // `refreshStatus()` is the *easier* one to hit than `runSync`: it is what
    // the Household screen's own `.task` calls, and the sharing toggle is on
    // that very screen — so "open sharing, change your mind, switch it off" is
    // an ordinary gesture rather than a race you have to arrange.
    let transport = ParkedStatusTransport()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())
    store.isEnabled = true
    #expect(await waitUntil { transport.isParked })
    transport.releaseTheParkedFetch()
    #expect(await waitUntil { transport.fetchesReturned == 1 })

    // The screen appears and asks for status. The fetch parks again.
    let refreshing = Task { await store.refreshStatus() }
    #expect(await waitUntil { transport.isParked }, "the status fetch should be in flight")

    store.isEnabled = false
    transport.releaseTheParkedFetch()
    _ = await refreshing.value

    #expect(store.state.issue == .notShared, "the screen must still read as not sharing")
    #expect(store.participants.isEmpty, "nor may it list the household's members")
  }

  @Test func aPollDeliveredMergeDoesNotLandAfterSharingIsSwitchedOff() async {
    let transport = SignInTransport()
    transport.signIn()
    let store = HouseholdShareStore(transport: { transport }, defaults: volatileDefaults())
    store.isEnabled = true
    #expect(await waitUntil { transport.isObserving }, "the poll has to be listening")

    // The poll does carry the other phone's edits while sharing is on.
    let before = store.revision
    transport.deliver(HouseholdSnapshot(groceries: [line(UUID(), "milk", at: 10, device: phoneB)]))
    #expect(await waitUntil { store.revision > before })

    // Now the user opts out and the other phone's edit arrives anyway.
    //
    // Unlike the parked-push test above, this one passes with `apply`'s guard
    // removed: the poll loop inherits the store's main-actor isolation, so
    // `stop()` cannot interleave between its `Task.isCancelled` check and the
    // merge. It is kept as a statement of the rule rather than a pin on one
    // line — the day that loop moves off the main actor, this is the test that
    // notices.
    let mark = store.revision
    store.isEnabled = false
    transport.deliver(
      HouseholdSnapshot(groceries: [line(UUID(), "anchovy paste", at: 20, device: phoneB)]))
    for _ in 0..<50 { await Task.yield() }

    #expect(store.revision == mark, "no household merge may land after opting out")
    #expect(!GroceryListStore.shared.load().contains { $0.name == "anchovy paste" })
  }
}

// MARK: - The CloudKit record

struct CloudKitPayloadTests {
  private func blankRecord() -> CKRecord {
    CKRecord(
      recordType: CloudKitHouseholdTransport.recordType,
      recordID: CKRecord.ID(
        recordName: CloudKitHouseholdTransport.snapshotRecordName,
        zoneID: CKRecordZone.ID(
          zoneName: CloudKitHouseholdTransport.zoneName, ownerName: CKCurrentUserDefaultName)))
  }

  @Test func noRecordIsAnEmptyHouseholdButAnUnreadableOneIsNot() throws {
    // Nothing shared yet: an empty household is the right thing to merge onto.
    #expect(try CloudKitHouseholdTransport.remoteSnapshot(from: nil).isEmpty)

    // A record that exists and cannot be read is the opposite. Reading it as
    // empty and saving over it replaces every participant's list and plan with
    // whatever this one phone holds — and because the record saved is the one
    // just fetched, there is no `serverRecordChanged` conflict to stop it.
    let corrupt = blankRecord()
    CloudKitHouseholdTransport.store(Data("{ not json".utf8), in: corrupt)
    #expect(throws: HouseholdTransportError.self) {
      try CloudKitHouseholdTransport.remoteSnapshot(from: corrupt)
    }
    #expect(throws: HouseholdTransportError.self) {
      try CloudKitHouseholdTransport.remoteSnapshot(from: blankRecord())
    }
  }

  @Test func theSnapshotIsWrittenEndToEndEncrypted() throws {
    let snapshot = HouseholdSnapshot(groceries: [line(UUID(), "milk", at: 10)])
    let record = blankRecord()
    CloudKitHouseholdTransport.store(try #require(HouseholdSnapshot.encoded(snapshot)), in: record)
    // The sharing screen promises only the invited people can open this. A
    // plain CKRecord field is a weaker promise than that.
    #expect(record[CloudKitHouseholdTransport.payloadKey] == nil)
    #expect(try CloudKitHouseholdTransport.remoteSnapshot(from: record).groceries.count == 1)
  }

  /// A household's first sync carries the whole pantry, which is well past
  /// what one modify operation accepts. Getting the chunking wrong fails only
  /// for the households with the most to lose.
  @Test func aLargeWriteIsSplitIntoOperationSizedPieces() {
    let zoneID = CKRecordZone.ID(
      zoneName: CloudKitHouseholdTransport.zoneName, ownerName: CKCurrentUserDefaultName)
    let cap = CloudKitHouseholdTransport.maxRecordsPerOperation
    let saving = (0..<(cap * 2 + 5)).map { i in
      CKRecord(
        recordType: "PantryItem",
        recordID: CKRecord.ID(recordName: "p_\(i)", zoneID: zoneID))
    }
    let deleting = (0..<7).map { i in CKRecord.ID(recordName: "g_\(i)", zoneID: zoneID) }

    let batches = CloudKitHouseholdTransport.batches(saving: saving, deleting: deleting)
    #expect(batches.allSatisfy { $0.saving.count + $0.deleting.count <= cap })
    #expect(batches.reduce(0) { $0 + $1.saving.count } == saving.count)
    #expect(batches.reduce(0) { $0 + $1.deleting.count } == deleting.count)
  }

  @Test func nothingToWriteIsNoOperationsAtAll() {
    #expect(CloudKitHouseholdTransport.batches(saving: [], deleting: []).isEmpty)
  }

  /// The share record and anything a newer build adds share the zone with us.
  /// Caching them would mean diffing against payloads that are not rows, and
  /// deleting them would quietly undo whatever put them there.
  @Test func onlyOurOwnRecordsAreOursToTouch() {
    #expect(CloudKitHouseholdTransport.isHouseholdRecord("p_\(UUID().uuidString)"))
    #expect(CloudKitHouseholdTransport.isHouseholdRecord("g_\(UUID().uuidString)"))
    #expect(
      CloudKitHouseholdTransport.isHouseholdRecord(
        CloudKitHouseholdTransport.snapshotRecordName),
      "the legacy blob is ours to read and ours to retire")
    #expect(!CloudKitHouseholdTransport.isHouseholdRecord(CKRecordNameZoneWideShare))
    #expect(CloudKitHouseholdTransport.isHouseholdRecord("u_\(UUID().uuidString)"))
    #expect(!CloudKitHouseholdTransport.isHouseholdRecord("z_leftovers"))
  }

  @Test func aRecordWrittenBeforeTheSwitchIsStillReadable() throws {
    let snapshot = HouseholdSnapshot(groceries: [line(UUID(), "milk", at: 10)])
    let legacy = blankRecord()
    legacy[CloudKitHouseholdTransport.payloadKey] =
      try #require(HouseholdSnapshot.encoded(snapshot)) as NSData
    #expect(try CloudKitHouseholdTransport.remoteSnapshot(from: legacy).groceries.count == 1)
  }
}

struct CloudKitErrorMappingTests {
  private func ckError(_ code: CKError.Code) -> CKError {
    CKError(_nsError: NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: [:]))
  }

  @Test func aRemovedParticipantIsToldSharingEndedNotThatTheyCanInvite() {
    // When the owner stops sharing, the participant's zone stops existing and
    // CloudKit says `zoneNotFound`. `userDeletedZone` is only ever the user
    // deleting a zone from the Settings UI, so without telling the two apart
    // the revoked case reports "Ready to invite" and `.shareRevoked` — which
    // has its own carefully written copy — is unreachable.
    let gone = ckError(.zoneNotFound)
    #expect(CloudKitHouseholdTransport.issue(for: gone, wasParticipant: true) == .shareRevoked)
    #expect(CloudKitHouseholdTransport.issue(for: gone, wasParticipant: false) == .notShared)
  }

  @Test func theZoneCacheIsThrownAwayForEveryWayAZoneCanVanish() {
    // Each of these has to invalidate the memoised zone, or a participant
    // keeps addressing a dead shared zone for the rest of the session and
    // every local edit fails silently behind a screen that says it is fine.
    #expect(CloudKitHouseholdTransport.isZoneGone(ckError(.zoneNotFound)))
    #expect(CloudKitHouseholdTransport.isZoneGone(ckError(.userDeletedZone)))
    #expect(CloudKitHouseholdTransport.isZoneGone(ckError(.permissionFailure)))
    #expect(!CloudKitHouseholdTransport.isZoneGone(ckError(.networkUnavailable)))
    #expect(!CloudKitHouseholdTransport.isZoneGone(ckError(.unknownItem)))
    #expect(CloudKitHouseholdTransport.issue(for: ckError(.networkUnavailable)) == .offline)
  }
}

// MARK: - The entitlement gate

/// `CKContainer(identifier:)` raises `EXC_BREAKPOINT` when the process has no
/// iCloud entitlement, so this check is the only thing standing between an
/// unentitled build and a crash on launch. It is worth testing precisely.
struct CloudKitEntitlementTests {
  /// A `.mobileprovision` is a CMS blob with an XML plist inside it, so the
  /// fixture wraps the plist in binary noise the way a real signature does.
  ///
  /// `services` is `Any?` rather than `[String]?` because Apple writes that key
  /// in two different shapes and both have to be testable. Whatever is passed
  /// must be a property-list type — the fixture force-tries the serialisation.
  private func profile(services: Any?, containers: [String]?) -> Data {
    var entitlements: [String: Any] = ["application-identifier": "TEAM.com.aptoswasthy.cookery"]
    if let services { entitlements["com.apple.developer.icloud-services"] = services }
    if let containers {
      entitlements["com.apple.developer.icloud-container-identifiers"] = containers
    }
    let plist: [String: Any] = ["Name": "Cookery Dev", "Entitlements": entitlements]
    let xml = try! PropertyListSerialization.data(
      fromPropertyList: plist, format: .xml, options: 0)
    var out = Data([0x30, 0x82, 0x0B, 0xAD, 0x06, 0x09])  // CMS-ish preamble
    out.append(xml)
    out.append(Data([0xDE, 0xAD, 0xBE, 0xEF]))  // trailing signature bytes
    return out
  }

  private let container = "iCloud.com.aptoswasthy.cookery"

  @Test func aProfileGrantingCloudKitForThisContainerIsAccepted() {
    let data = profile(services: ["CloudKit"], containers: [container])
    #expect(CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func aWildcardContainerGrantCoversTheConcreteOne() {
    let data = profile(services: ["CloudKit"], containers: ["iCloud.com.aptoswasthy.*"])
    #expect(CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func theCloudKitServiceAloneIsNotEnough() {
    // A profile can carry the service while listing somebody else's
    // containers. Constructing *our* container still traps, so this has to
    // read as "no".
    let data = profile(services: ["CloudKit"], containers: ["iCloud.com.example.other"])
    #expect(!CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func theContainerAloneIsNotEnough() {
    let data = profile(services: nil, containers: [container])
    #expect(!CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func anonymousCloudKitCounts() {
    let data = profile(services: ["CloudKit-Anonymous"], containers: [container])
    #expect(CloudKitEntitlement.resolve(container: container, profile: data))
  }

  /// The regression that made sharing dead on real hardware.
  ///
  /// An Xcode-managed development profile writes the services grant as the
  /// bare string `"*"`, not as an array. The old `as? [String]` cast returned
  /// nil for it, so a correctly signed device build read as unentitled and the
  /// sharing switch could never be turned on. Every test above uses the array
  /// shape, which is why nothing caught it.
  @Test func anXcodeManagedWildcardServiceGrantIsAccepted() {
    let data = profile(services: "*", containers: [container])
    #expect(CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func aWildcardInTheArrayShapeCountsToo() {
    let data = profile(services: ["*"], containers: [container])
    #expect(CloudKitEntitlement.resolve(container: container, profile: data))
  }

  /// The loosening stops at the wildcard. Anything else still fails closed,
  /// because the alternative to a false negative here is a crash on launch.
  @Test func anUnrelatedServiceStringStillFailsClosed() {
    #expect(!CloudKitEntitlement.grantsCloudKit(nil))
    #expect(!CloudKitEntitlement.grantsCloudKit("HealthKit"))
    #expect(!CloudKitEntitlement.grantsCloudKit(["HealthKit"]))
    #expect(!CloudKitEntitlement.grantsCloudKit(7))
    #expect(!CloudKitEntitlement.grantsCloudKit(["CloudKit": true]))
    let data = profile(services: "HealthKit", containers: [container])
    #expect(!CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func aNearMissContainerNameIsNotAMatch() {
    // Prefix matching without the wildcard would accept this and then trap.
    let data = profile(services: ["CloudKit"], containers: ["iCloud.com.aptoswasthy.cookery.staging"])
    #expect(!CloudKitEntitlement.resolve(container: container, profile: data))
  }

  @Test func garbageFailsClosed() {
    // Every one of these has to answer "no". Failing open costs a crash on
    // launch; failing closed costs a sentence on a settings screen.
    #expect(!CloudKitEntitlement.resolve(container: container, profile: Data()))
    #expect(!CloudKitEntitlement.resolve(container: container, profile: Data([0x00, 0x01, 0x02])))
    #expect(
      !CloudKitEntitlement.resolve(
        container: container, profile: Data("<?xml version=\"1.0\"?><plist>".utf8)),
      "a truncated plist has no closing tag to find")
    var truncated = profile(services: ["CloudKit"], containers: [container])
    truncated = truncated.prefix(truncated.count / 2)
    #expect(!CloudKitEntitlement.resolve(container: container, profile: truncated))
  }

  @Test func aSimulatorBundleHasNoProfileAndSoNoEntitlement() {
    // The test bundle is unsigned and carries no embedded.mobileprovision,
    // which is exactly the situation that used to crash: this is the check
    // that keeps the simulator on `UnentitledHouseholdTransport`.
    #expect(!CloudKitEntitlement.resolve(container: container, bundle: Bundle(for: BundleAnchor.self)))
  }

  @Test func theUnentitledTransportReportsItselfRatherThanFailing() async {
    let transport = UnentitledHouseholdTransport()
    #expect(await transport.state() == .unavailable(.entitlementMissing))
    await #expect(throws: HouseholdTransportError(issue: .entitlementMissing)) {
      _ = try await transport.pull()
    }
    // The stream has to finish rather than hang, or the store's observation
    // task lives forever waiting for a household that cannot exist.
    var delivered = 0
    for await _ in transport.remoteChanges() { delivered += 1 }
    #expect(delivered == 0)
  }
}

// MARK: - The shared pantry

/// The pantry is shared wholesale, which makes `PantryStore` the third store
/// that has to survive two people editing it at once. It is also the one that
/// had none of the machinery until now: no stamps, no tombstones, and a
/// `clearAll` that deleted the file. Each test below pins one of the ways that
/// used to go wrong.
///
/// Serialized and on the main actor, like every other suite that touches the
/// file-backed singletons: two suites mutating one pantry in parallel fail in
/// ways that look like merge bugs and are not.
@MainActor
@Suite(.serialized)
struct SharedPantryTests {
  private func fresh() -> PantryStore {
    let store = PantryStore.shared
    store.clear()
    return store
  }

  private func item(_ name: String, quantity: Double? = 1, brand: String? = nil) -> PantryItem {
    PantryItem(
      name: name, quantity: quantity, unit: "items", categoryIcon: "cart", brand: brand)
  }

  @Test func deletingAnItemLeavesATombstoneTheUserNeverSees() {
    let store = fresh()
    store.add(item("Olive oil"))
    let id = store.loadAll()[0].id
    store.remove(id: id)
    #expect(store.loadAll().isEmpty)
    let raw = store.loadRaw()
    #expect(raw.count == 1)
    #expect(raw.first?.deletedAt != nil)
    store.clear()
  }

  /// The bug this exists to prevent: a hard delete says nothing to the
  /// household, so the next pull hands the row straight back and the two
  /// phones undo each other forever.
  @Test func aDeletedItemIsNotResurrectedByTheOtherPhonesStalePush() {
    let store = fresh()
    store.add(item("Milk"))
    let mine = store.loadAll()[0]
    store.remove(id: mine.id)
    // The other phone still holds the pre-delete row and pushes it.
    var stale = mine
    stale.stamp = SyncStamp(updatedAt: Date().addingTimeInterval(-60), deviceID: phoneB)
    store.applyRemote([stale])
    #expect(store.loadAll().isEmpty, "the older push must not undo the deletion")
    store.clear()
  }

  @Test func aNewerRemoteEditBeatsTheLocalTombstone() {
    let store = fresh()
    store.add(item("Rice"))
    let mine = store.loadAll()[0]
    store.remove(id: mine.id)
    // Someone restocked it after we threw the empty bag away.
    var restocked = mine
    restocked.quantity = 2
    restocked.stamp = SyncStamp(updatedAt: Date().addingTimeInterval(60), deviceID: phoneB)
    store.applyRemote([restocked])
    #expect(store.loadAll().count == 1)
    #expect(store.loadAll().first?.quantity == 2)
    store.clear()
  }

  @Test func rebuyingADeletedItemRevivesTheSameRow() {
    let store = fresh()
    store.add(item("Coffee"))
    let id = store.loadAll()[0].id
    store.remove(id: id)
    store.add(item("coffee"))
    let visible = store.loadAll()
    #expect(visible.count == 1)
    #expect(
      visible.first?.id == id,
      "a fresh id would leave the household holding two rows for one jar")
    #expect(store.loadRaw().count == 1)
    store.clear()
  }

  @Test func toppingUpADeletedItemAlsoRevivesTheSameRow() {
    let store = fresh()
    store.add(item("Flour", quantity: 1))
    let id = store.loadAll()[0].id
    store.remove(id: id)
    store.addOrTopUp(item("flour", quantity: 2))
    let visible = store.loadAll()
    #expect(visible.count == 1)
    #expect(visible.first?.id == id)
    store.clear()
  }

  @Test func aTombstonedItemDoesNotBlockAFreshAddAsADuplicate() {
    let store = fresh()
    store.add(item("Butter"))
    store.remove(id: store.loadAll()[0].id)
    let outcome = store.add(item("butter"))
    guard case .added = outcome else {
      Issue.record("re-adding a deleted item reported \(outcome), not .added")
      return
    }
    store.clear()
  }

  @Test func everyPantryMutationLeavesAStamp() throws {
    let store = fresh()
    store.add(item("Beans"))
    let added = try #require(store.loadAll().first)
    #expect(added.stamp != nil)

    var edited = added
    edited.quantity = 5
    store.update(edited)
    let afterEdit = try #require(store.loadAll().first)
    #expect(afterEdit.stamp != added.stamp, "an edit the household cannot date cannot be merged")

    store.addOrTopUp(item("beans", quantity: 1))
    #expect(store.loadAll().first?.stamp != afterEdit.stamp)
    store.clear()
  }

  @Test func cookingAMealStampsWhatItDeducts() throws {
    let store = fresh()
    store.add(item("Eggs", quantity: 10))
    let before = store.loadAll().first?.stamp
    let result = store.deductIngredients(
      [RecipeIngredient(name: "Eggs", measure: "2 items")], scale: 1)
    #expect(result.deducted == ["Eggs"])
    let after = try #require(store.loadAll().first)
    #expect(after.quantity == 8)
    #expect(after.stamp != before, "a deduction nobody else hears about un-happens on the next sync")
    store.clear()
  }

  /// `clearAll` used to delete the file. With the pantry shared that is the
  /// same bug as a hard delete, thirty times over.
  @Test func clearingThePantryTombstonesItRatherThanWipingTheFile() {
    let store = fresh()
    store.add(item("Salt"))
    store.add(item("Pepper"))
    store.clearAll()
    #expect(store.loadAll().isEmpty)
    #expect(store.loadRaw().count == 2)
    #expect(store.loadRaw().allSatisfy { $0.deletedAt != nil })
    store.clear()
  }

  @Test func tombstonedRowsNeverCoverAnIngredient() {
    let store = fresh()
    store.add(item("Tomatoes", quantity: 4))
    store.remove(id: store.loadAll()[0].id)
    // A tombstone that still answered "yes, we have tomatoes" would keep the
    // ingredient off the grocery list for a jar that is in the bin.
    #expect(!store.normalizedNames().contains("tomato"))
    let score = store.matchScore(for: [RecipeIngredient(name: "Tomatoes", measure: "2")])
    #expect(score.have == 0)
    store.clear()
  }

  @Test func twoPhonesStockingTheSameItemConvergeToOneRow() {
    let store = fresh()
    store.add(item("Oat milk", brand: "Oatly"))
    let mine = store.loadAll()[0]
    // The other phone added it independently, so it has a different id.
    var theirs = item("oat milk", quantity: 2, brand: "oatly")
    theirs.stamp = SyncStamp(updatedAt: Date().addingTimeInterval(30), deviceID: phoneB)
    store.applyRemote([theirs])
    let visible = store.loadAll()
    #expect(visible.count == 1, "two ids for one carton means the household buys it twice")
    #expect(visible.first?.quantity == 2, "the later edit is the one that stands")
    #expect(mine.id != theirs.id)
    store.clear()
  }

  @Test func theMergeKeyAgreesWithTheStoresOwnDedupRule() {
    // If these two ever disagree, a row splits on every sync and re-merges on
    // every add, forever. They are the same function on purpose.
    let a = PantryItem(name: "Large Onions", categoryIcon: "cart", brand: "Tesco")
    let b = PantryItem(name: "onion", categoryIcon: "cart", brand: "tesco")
    #expect(a.mergeKey == PantryStore.identityKey(a))
    #expect(a.mergeKey == b.mergeKey)
  }

  @Test func anItemWithNoUsableNameHasNoMergeKey() {
    // `mergeKey` nil means "identity is the id and nothing else" — without
    // this, every unnamed row would collapse into a single one.
    let blank = PantryItem(name: "   ", categoryIcon: "cart")
    #expect(blank.mergeKey == nil)
  }
}

// MARK: - Pantry rows on the wire

@MainActor
@Suite(.serialized)
struct PantryItemCodingTests {
  /// The trap `GroceryLine` documents and `PantryStore` walks into by
  /// default: the store encodes dates as `.iso8601`, which has no sub-second
  /// component. A tombstone that fails to round-trip stops being a tombstone.
  @Test func tombstonesSurviveTheStoresIso8601Coder() throws {
    var item = PantryItem(name: "Yoghurt", categoryIcon: "cart")
    item.deletedAt = Date(timeIntervalSinceReferenceDate: 1_000.25)
    item.stamp = SyncStamp(updatedAt: Date(timeIntervalSinceReferenceDate: 1_000.25), deviceID: phoneA)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let round = try decoder.decode(PantryItem.self, from: try encoder.encode(item))

    #expect(round.deletedAt?.timeIntervalSinceReferenceDate == 1_000.25)
    #expect(round.stamp?.updatedAt.timeIntervalSinceReferenceDate == 1_000.25)
  }

  @Test func tombstonesSurviveTheWireCoderToo() throws {
    var item = PantryItem(name: "Yoghurt", categoryIcon: "cart")
    item.deletedAt = Date(timeIntervalSinceReferenceDate: 2_000.5)
    let snapshot = HouseholdSnapshot(pantry: [item])
    let data = try #require(HouseholdSnapshot.encoded(snapshot))
    let round = try #require(HouseholdSnapshot.decoded(data))
    #expect(round.pantry.first?.deletedAt?.timeIntervalSinceReferenceDate == 2_000.5)
  }

  /// The failure mode this guards is silent and total: `PantryStore._load`
  /// falls back to `[]`, so one unreadable field empties the pantry.
  @Test func aRowFromAnOlderBuildDecodesRatherThanEmptyingThePantry() throws {
    let legacy = """
      [{"id":"\(UUID().uuidString)","name":"Rice","addedAt":"2026-01-01T00:00:00Z",\
      "categoryIcon":"cart","addedByMemberID":"\(phoneA.uuidString)"}]
      """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let items = try decoder.decode([PantryItem].self, from: Data(legacy.utf8))
    #expect(items.count == 1)
    #expect(items[0].name == "Rice")
    #expect(items[0].stamp == nil)
    #expect(items[0].deletedAt == nil)
    #expect(items[0].addedBy == phoneA, "a rename must not cost an existing row its attribution")
  }

  @Test func aRowFromANewerBuildKeepsWhatThisBuildUnderstands() throws {
    let future = """
      [{"id":"\(UUID().uuidString)","name":"Lentils","addedAt":"2026-01-01T00:00:00Z",\
      "categoryIcon":"cart","shelfPosition":"back left","aisleConfidence":0.9}]
      """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let items = try decoder.decode([PantryItem].self, from: Data(future.utf8))
    #expect(items.count == 1)
    #expect(items[0].name == "Lentils")
  }

  /// An older phone in the household pushes a snapshot with no `pantry` key.
  /// That has to read as "I have nothing to say about the pantry", not as
  /// "empty it" — the merge only deletes what carries a tombstone.
  @Test func aSnapshotWithNoPantryKeyDoesNotEmptyThePantry() throws {
    let legacy = Data(#"{"groceries":[],"meals":[],"roster":[]}"#.utf8)
    let snapshot = try #require(HouseholdSnapshot.decoded(legacy))
    #expect(snapshot.pantry.isEmpty)

    let store = PantryStore.shared
    store.clear()
    store.add(PantryItem(name: "Chickpeas", quantity: 2, categoryIcon: "cart"))
    store.applyRemote(snapshot.pantry)
    #expect(store.loadAll().count == 1, "a silent older phone must not clear the shelves")
    store.clear()
  }

  @Test func theSnapshotMergeCarriesThePantryBothWays() {
    var mine = PantryItem(name: "Paprika", categoryIcon: "cart")
    mine.stamp = SyncStamp(updatedAt: at(10), deviceID: phoneA)
    var theirs = PantryItem(name: "Cumin", categoryIcon: "cart")
    theirs.stamp = SyncStamp(updatedAt: at(11), deviceID: phoneB)

    let merged = HouseholdSnapshot.merge(
      HouseholdSnapshot(pantry: [mine]), HouseholdSnapshot(pantry: [theirs]))
    #expect(Set(merged.pantry.map(\.name)) == ["Paprika", "Cumin"])
    #expect(!merged.isEmpty)
  }
}

// MARK: - Rows on the wire, one record each

/// The snapshot used to travel as one blob in one record. It now travels as
/// one record per row, and this suite is where that translation is pinned —
/// `CloudKitHouseholdTransport` needs a signed build, an iCloud account and a
/// second device, so everything that decides *what the household ends up
/// saying* was pushed down here where it can be tested.
struct HouseholdRecordCodecTests {
  private func spec(_ name: String, _ type: String, _ body: String) -> HouseholdRecordSpec {
    HouseholdRecordSpec(recordName: name, recordType: type, payload: Data(body.utf8))
  }

  @Test func everyRowOfASnapshotBecomesOneRecord() {
    let snapshot = HouseholdSnapshot(
      groceries: [line(UUID(), "Milk", at: 1)],
      meals: [meal(UUID(), "Soup", day: "Mon", at: 1)],
      pantry: [PantryItem(name: "Rice", categoryIcon: "cart")],
      roster: [HouseholdRosterEntry(displayName: "Sam")])
    let specs = HouseholdRecordCodec.specs(for: snapshot)
    #expect(specs.count == 4)
    #expect(Set(specs.map(\.recordType)) == ["GroceryLine", "PlannedMeal", "PantryItem", "Member"])
  }

  @Test func aSnapshotSurvivesTheRoundTrip() {
    let snapshot = HouseholdSnapshot(
      groceries: [line(UUID(), "Milk", checked: true, at: 1)],
      meals: [meal(UUID(), "Soup", day: "Mon", at: 2)],
      pantry: [PantryItem(name: "Rice", quantity: 3, unit: "cups", categoryIcon: "cart")],
      roster: [HouseholdRosterEntry(displayName: "Sam")])
    let round = HouseholdRecordCodec.snapshot(
      from: HouseholdRecordCodec.specs(for: snapshot))
    #expect(round.groceries.map(\.name) == ["Milk"])
    #expect(round.groceries.first?.checked == true)
    #expect(round.meals.map(\.recipeName) == ["Soup"])
    #expect(round.pantry.first?.quantity == 3)
    #expect(round.roster.map(\.displayName) == ["Sam"])
  }

  /// Record names are unique per zone, not per record type. Without the kind
  /// in the name, two rows of different kinds that drew the same UUID would be
  /// one record and the second write would replace the first with a payload of
  /// the wrong shape.
  @Test func twoKindsSharingAUUIDDoNotShareARecord() {
    let id = UUID()
    let snapshot = HouseholdSnapshot(
      groceries: [line(id, "Milk", at: 1)],
      pantry: [PantryItem(id: id, name: "Milk", categoryIcon: "cart")])
    let names = HouseholdRecordCodec.specs(for: snapshot).map(\.recordName)
    #expect(Set(names).count == 2)
  }

  @Test func aTombstoneTravelsAsARecordLikeAnyOtherRow() {
    let id = UUID()
    let snapshot = HouseholdSnapshot(groceries: [line(id, "Milk", at: 1, deleted: 2)])
    let specs = HouseholdRecordCodec.specs(for: snapshot)
    #expect(specs.count == 1, "deleting the record would leave nothing to tell the other phones")
    let round = HouseholdRecordCodec.snapshot(from: specs)
    #expect(round.groceries.first?.deletedAt != nil)
  }

  @Test func encodingIsDeterministic() {
    // `diff` decides whether to write a record by comparing payload bytes, so
    // an encoder that reordered keys would rewrite every row on every sync.
    let snapshot = HouseholdSnapshot(
      pantry: [PantryItem(name: "Rice", quantity: 3, unit: "cups", categoryIcon: "cart")])
    let first = HouseholdRecordCodec.specs(for: snapshot)
    let second = HouseholdRecordCodec.specs(for: snapshot)
    #expect(first == second)
  }

  @Test func aRowThisBuildCannotReadDoesNotCostTheOthers() {
    let good = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [line(UUID(), "Milk", at: 1)]))
    let garbage = spec("g_broken", "GroceryLine", "{not json")
    let round = HouseholdRecordCodec.snapshot(from: good + [garbage])
    #expect(round.groceries.map(\.name) == ["Milk"])
  }

  @Test func aRecordTypeFromANewerBuildIsIgnoredRatherThanGuessedAt() {
    let round = HouseholdRecordCodec.snapshot(
      from: [spec("z_1", "LeftoverPortion", #"{"servings":2}"#)])
    #expect(round.isEmpty)
  }

  // MARK: - Diff

  @Test func unchangedRowsAreNotRewritten() {
    // Re-saving a byte-identical record still bumps its change tag, so every
    // other phone's next fetch reports it as modified. Two phones pushing on a
    // timer would hand each other the whole pantry forever.
    let specs = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [line(UUID(), "Milk", at: 1)]))
    let server = Dictionary(uniqueKeysWithValues: specs.map { ($0.recordName, $0.payload) })
    #expect(HouseholdRecordCodec.diff(local: specs, server: server).isEmpty)
  }

  @Test func aChangedRowIsSavedAndANewOneToo() {
    let id = UUID()
    let before = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [line(id, "Milk", at: 1)]))
    let after = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [
        line(id, "Milk", checked: true, at: 2), line(UUID(), "Bread", at: 2),
      ]))
    let server = Dictionary(uniqueKeysWithValues: before.map { ($0.recordName, $0.payload) })
    let diff = HouseholdRecordCodec.diff(local: after, server: server)
    #expect(diff.save.count == 2)
    #expect(diff.delete.isEmpty)
  }

  /// The rule that keeps deletions working: a row deleted a minute ago is
  /// still in the snapshot as a tombstone, so its record must stay. Only a
  /// tombstone the merge has already collected leaves the snapshot, and only
  /// then is the record safe to remove.
  @Test func onlyRowsTheSnapshotHasStoppedCarryingAreDeleted() {
    let id = UUID()
    let live = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [line(id, "Milk", at: 1)]))
    let server = Dictionary(uniqueKeysWithValues: live.map { ($0.recordName, $0.payload) })

    let buried = HouseholdRecordCodec.specs(
      for: HouseholdSnapshot(groceries: [line(id, "Milk", at: 1, deleted: 2)]))
    let stillThere = HouseholdRecordCodec.diff(local: buried, server: server)
    #expect(stillThere.delete.isEmpty, "a tombstone is a row, not a missing record")
    #expect(stillThere.save.count == 1)

    let collected = HouseholdRecordCodec.diff(local: [], server: server)
    #expect(collected.delete == live.map(\.recordName))
  }

  @Test func aRecordFromANewerBuildIsNeverCollected() {
    let server = ["z_1": Data(#"{"servings":2}"#.utf8)]
    let diff = HouseholdRecordCodec.diff(local: [], server: server)
    #expect(diff.delete.isEmpty, "deleting it would quietly undo whatever feature put it there")
  }

}

// MARK: - Favourites

/// Favourites are visible to the whole household, keyed on the product rather
/// than on a pantry row, and owned by one person each. Every test here pins one
/// of those three, because getting any of them wrong is quiet: the household
/// stops buying something somebody still wants.
@MainActor
@Suite(.serialized)
struct FavouriteTests {
  private func fresh() -> FavouriteStore {
    let store = FavouriteStore.shared
    store.clear()
    return store
  }

  @Test func favouritingIsAToggle() {
    let store = fresh()
    #expect(store.toggle(name: "Salt and vinegar crisps"))
    #expect(store.load().count == 1)
    #expect(!store.toggle(name: "salt and vinegar crisps"), "the same product, normalized")
    #expect(store.load().isEmpty)
    store.clear()
  }

  @Test func unfavouritingLeavesATombstone() {
    let store = fresh()
    store.toggle(name: "Olives")
    store.toggle(name: "Olives")
    #expect(store.load().isEmpty)
    let raw = store.loadRaw()
    #expect(raw.count == 1)
    #expect(raw.first?.deletedAt != nil, "a hard delete is undone by the next phone to push")
    store.clear()
  }

  @Test func refavouritingRevivesTheSameRow() {
    let store = fresh()
    store.toggle(name: "Olives")
    let id = store.load().first?.id
    store.toggle(name: "Olives")
    store.toggle(name: "Olives")
    #expect(store.load().count == 1)
    #expect(store.load().first?.id == id, "a fresh id leaves the household holding two")
    store.clear()
  }

  /// The identity rule the whole feature rests on: two people liking the same
  /// snack are two favourites. Collapsed into one, either person unstarring it
  /// would take it away from the other.
  @Test func twoPeopleCanFavouriteTheSameThing() {
    let store = fresh()
    let ada = UUID()
    let sam = UUID()
    let shared = [
      HouseholdMerge.stamped(Favourite(name: "Crisps", addedBy: ada), at: at(1), author: ada),
      HouseholdMerge.stamped(Favourite(name: "Crisps", addedBy: sam), at: at(2), author: sam),
    ]
    store.applyRemote(shared)
    #expect(store.load().count == 2)
    #expect(store.favourites(forKey: Favourite.key(name: "Crisps")).count == 2)
    store.clear()
  }

  @Test func oneRemovalDoesNotTakeAwayTheOtherPersons() throws {
    let store = fresh()
    let ada = UUID()
    let sam = UUID()
    store.applyRemote([
      HouseholdMerge.stamped(Favourite(name: "Crisps", addedBy: ada), at: at(1), author: ada),
      HouseholdMerge.stamped(Favourite(name: "Crisps", addedBy: sam), at: at(2), author: sam),
    ])
    let adas = try #require(store.load().first { $0.addedBy == ada })
    store.remove(id: adas.id)
    let left = store.load()
    #expect(left.count == 1)
    #expect(left.first?.addedBy == sam)
    store.clear()
  }

  /// A favourite outliving the thing is the entire point — it is the signal to
  /// buy more, and it has to survive the last packet being eaten.
  @Test func aFavouriteSurvivesTheItemLeavingThePantry() throws {
    let store = fresh()
    let pantry = PantryStore.shared
    pantry.clear()
    pantry.add(PantryItem(name: "Hummus", quantity: 1, categoryIcon: "cart"))
    store.toggle(name: "Hummus")
    pantry.remove(id: try #require(pantry.loadAll().first).id)
    #expect(store.load().count == 1, "keying on a PantryItem.id would have lost this")
    pantry.clear()
    store.clear()
  }

  @Test func theFavouriteKeyAgreesWithThePantrysOwnIdentityRule() {
    let item = PantryItem(name: "Large Onions", categoryIcon: "cart", brand: "Tesco")
    #expect(Favourite.key(for: item) == PantryStore.identityKey(item))
    #expect(Favourite.key(name: "onion", brand: "tesco") == Favourite.key(for: item))
  }

  @Test func aFavouriteWithNoUsableNameHasNoMergeKey() {
    #expect(Favourite(name: "   ").mergeKey == nil)
  }

  @Test func theMergeKeyIsPersonAndProductTogether() {
    let ada = UUID()
    let sam = UUID()
    #expect(Favourite(name: "Crisps", addedBy: ada).mergeKey
      != Favourite(name: "Crisps", addedBy: sam).mergeKey)
    #expect(Favourite(name: "Crisps", addedBy: ada).mergeKey
      == Favourite(name: "crisps", addedBy: ada).mergeKey)
  }

  @Test func favouritesTravelInTheSnapshot() {
    let mine = HouseholdMerge.stamped(Favourite(name: "Olives"), at: at(1))
    let theirs = HouseholdMerge.stamped(Favourite(name: "Crisps", addedBy: phoneB), at: at(2))
    let merged = HouseholdSnapshot.merge(
      HouseholdSnapshot(favourites: [mine]), HouseholdSnapshot(favourites: [theirs]))
    #expect(Set(merged.favourites.map(\.displayName)) == ["Olives", "Crisps"])

    let round = HouseholdRecordCodec.snapshot(from: HouseholdRecordCodec.specs(for: merged))
    #expect(Set(round.favourites.map(\.displayName)) == ["Olives", "Crisps"])
  }

  @Test func aSnapshotWithNoFavouritesKeyDoesNotEmptyThem() throws {
    // An older phone in the household pushes a snapshot with no `favourites`
    // key. Silence is not an instruction to forget.
    let legacy = Data(#"{"groceries":[],"meals":[],"roster":[]}"#.utf8)
    let snapshot = try #require(HouseholdSnapshot.decoded(legacy))
    let store = fresh()
    store.toggle(name: "Olives")
    store.applyRemote(snapshot.favourites)
    #expect(store.load().count == 1)
    store.clear()
  }
}

// MARK: - What the shopper is shown

/// The rule behind the "Favourites you're out of" card. Pure and static, so it
/// is pinned here rather than left to a view nobody can test.
struct WantedFavouriteTests {
  private func favourite(_ name: String, by owner: UUID? = nil) -> Favourite {
    Favourite(name: name, addedBy: owner)
  }

  private func stocked(_ name: String, quantity: Double?) -> PantryItem {
    PantryItem(name: name, quantity: quantity, unit: "items", categoryIcon: "cart")
  }

  @Test func somethingOnTheShelfIsNotSuggested() {
    let wanted = GroceryListView.wanted(
      [favourite("Hummus")], pantry: [stocked("Hummus", quantity: 2)], lines: [])
    #expect(wanted.isEmpty)
  }

  /// `isOut` is the pantry saying "you told me this is gone, I am keeping the
  /// row as a reminder" — exactly the state a favourite exists to catch.
  @Test func aRowAtZeroCountsAsRunOut() {
    let wanted = GroceryListView.wanted(
      [favourite("Hummus")], pantry: [stocked("Hummus", quantity: 0)], lines: [])
    #expect(wanted.map(\.displayName) == ["Hummus"])
  }

  @Test func somethingMissingEntirelyIsSuggested() {
    let wanted = GroceryListView.wanted([favourite("Olives")], pantry: [], lines: [])
    #expect(wanted.map(\.displayName) == ["Olives"])
  }

  @Test func somethingAlreadyOnTheListIsNotSuggestedTwice() {
    let wanted = GroceryListView.wanted(
      [favourite("Olives")], pantry: [],
      lines: [GroceryLine(name: "olives", isManual: true)])
    #expect(wanted.isEmpty, "suggesting what you were just told to buy is noise")
  }

  @Test func aTombstonedLineDoesNotCountAsBeingOnTheList() {
    var buried = GroceryLine(name: "Olives", isManual: true)
    buried.deletedAt = .now
    let wanted = GroceryListView.wanted([favourite("Olives")], pantry: [], lines: [buried])
    #expect(wanted.map(\.displayName) == ["Olives"])
  }

  @Test func everybodysFavouritesAreSuggestedNotJustYourOwn() {
    let wanted = GroceryListView.wanted(
      [favourite("Olives", by: phoneA), favourite("Crisps", by: phoneB)],
      pantry: [], lines: [])
    #expect(Set(wanted.map(\.displayName)) == ["Olives", "Crisps"])
  }
}

// MARK: - Nudges

/// An urgent request is the one shared row that asks for attention rather than
/// waiting to be looked at, and the only one whose merge is not plain
/// last-writer-wins. Both of those are pinned here.
@MainActor
@Suite(.serialized)
struct NudgeTests {
  private func fresh() -> NudgeStore {
    let store = NudgeStore.shared
    store.clear()
    return store
  }

  private func curry() -> PlannedMeal {
    PlannedMeal(recipeID: "dal", recipeName: "Tarka Dal", day: "Thu", servings: 4)
  }

  @Test func raisingANudgePutsItOnTheList() throws {
    let store = fresh()
    store.raise(needing: "Coriander", for: curry(), note: "before 6pm")
    let live = try #require(store.load().first)
    #expect(live.displayName == "Coriander")
    #expect(live.mealName == "Tarka Dal")
    #expect(live.note == "before 6pm")
    store.clear()
  }

  /// Two people asking for coriander for the same curry want one answer
  /// between them, not two notifications.
  @Test func askingTwiceForTheSameThingUpdatesOneNudge() {
    let store = fresh()
    let meal = curry()
    store.raise(needing: "Coriander", for: meal)
    store.raise(needing: "coriander", for: meal, note: "any shop will do")
    let live = store.load()
    #expect(live.count == 1)
    #expect(live.first?.note == "any shop will do")
    store.clear()
  }

  @Test func askingAgainClearsTheOldAnswers() throws {
    let store = fresh()
    let meal = curry()
    let me = UUID()
    let raised = try #require(store.raise(needing: "Coriander", for: meal))
    store.acknowledge(id: raised.id, by: me)
    #expect(try #require(store.load().first).isAcknowledged(by: me))
    // Asking again is somebody saying the last answer did not happen.
    store.raise(needing: "Coriander", for: meal)
    #expect(!(try #require(store.load().first).isAcknowledged(by: me)))
    store.clear()
  }

  /// The regression that only showed up in the running app: a solo user has
  /// no `currentMemberID`, so an acknowledgement keyed on it wrote nothing,
  /// the banner never cleared, and the tap looked broken with no error to see.
  @Test func acknowledgingWorksBeforeAnybodyHasPickedAName() throws {
    let saved = HouseholdIdentity.currentMemberID
    HouseholdIdentity.currentMemberID = nil
    defer { HouseholdIdentity.currentMemberID = saved }

    let store = fresh()
    let raised = try #require(store.raise(needing: "Coriander", for: curry()))
    #expect(store.unanswered().count == 1)
    store.acknowledge(id: raised.id)
    #expect(store.unanswered().isEmpty, "the banner has to clear or the tap looks broken")
    store.clear()
  }

  @Test func nudgesForDifferentDishesStaySeparate() {
    let store = fresh()
    store.raise(needing: "Coriander", for: curry())
    store.raise(
      needing: "Coriander",
      for: PlannedMeal(recipeID: "soup", recipeName: "Leek Soup", day: "Fri", servings: 2))
    #expect(store.load().count == 2)
    store.clear()
  }

  @Test func anExpiredNudgeIsTombstonedNotJustHidden() {
    let old = UrgentRequest(
      needing: "Coriander", for: nil, now: Date().addingTimeInterval(-48 * 60 * 60))
    let swept = NudgeStore.sweep([old])
    #expect(swept.count == 1)
    #expect(swept.first?.deletedAt != nil, "hiding it locally leaves it on iCloud forever")
  }

  /// Two phones sweeping the same row minutes apart must write the same
  /// tombstone, or they take turns being the newer writer and never settle.
  @Test func twoPhonesSweepTheSameRowIdentically() throws {
    let old = UrgentRequest(
      needing: "Coriander", for: nil, now: Date().addingTimeInterval(-48 * 60 * 60))
    let a = try #require(NudgeStore.sweep([old], now: Date()).first)
    let b = try #require(NudgeStore.sweep([old], now: Date().addingTimeInterval(600)).first)
    #expect(a.deletedAt == b.deletedAt)
    #expect(a.stamp?.updatedAt == b.stamp?.updatedAt)
  }

  @Test func aLiveNudgeSurvivesTheSweep() {
    let live = UrgentRequest(needing: "Coriander", for: nil)
    #expect(NudgeStore.sweep([live]).first?.deletedAt == nil)
  }

  @Test func anExpiredNudgeIsNotShown() {
    let store = fresh()
    store.raise(needing: "Coriander", for: nil)
    #expect(store.load().count == 1)
    #expect(store.load(now: Date().addingTimeInterval(48 * 60 * 60)).isEmpty)
    store.clear()
  }

  // MARK: - Acknowledgement is grow-only

  /// The reason `UrgentRequest.merge` exists. Last-writer-wins would keep one
  /// of two acknowledgements made in the same window, and the person whose tap
  /// was discarded would be told about the coriander all over again.
  @Test func twoAcknowledgementsInOneWindowBothSurvive() throws {
    let ada = UUID()
    let sam = UUID()
    let base = UrgentRequest(needing: "Coriander", for: nil)

    var adas = base
    adas.acknowledgedBy = [ada]
    adas.stamp = SyncStamp(updatedAt: at(10), deviceID: phoneA)

    var sams = base
    sams.acknowledgedBy = [sam]
    sams.stamp = SyncStamp(updatedAt: at(11), deviceID: phoneB)

    let merged = try #require(UrgentRequest.merge(local: [adas], remote: [sams]).first)
    #expect(Set(merged.acknowledgedBy) == [ada, sam])
  }

  @Test func theUnionIsOrderIndependentAndDeterministic() throws {
    let ada = UUID()
    let sam = UUID()
    let base = UrgentRequest(needing: "Coriander", for: nil)
    var adas = base
    adas.acknowledgedBy = [ada]
    adas.stamp = SyncStamp(updatedAt: at(10), deviceID: phoneA)
    var sams = base
    sams.acknowledgedBy = [sam]
    sams.stamp = SyncStamp(updatedAt: at(11), deviceID: phoneB)

    let fromA = try #require(UrgentRequest.merge(local: [adas], remote: [sams]).first)
    let fromB = try #require(UrgentRequest.merge(local: [sams], remote: [adas]).first)
    // Byte-identical, not merely equivalent: the codec diffs payloads, so an
    // unstable array order would make the two phones rewrite this record on
    // every single sync.
    #expect(HouseholdRecordCodec.encode(fromA) == HouseholdRecordCodec.encode(fromB))
  }

  @Test func theSnapshotMergeUnionsAcknowledgementsToo() throws {
    let ada = UUID()
    let sam = UUID()
    let base = UrgentRequest(needing: "Coriander", for: nil)
    var adas = base
    adas.acknowledgedBy = [ada]
    adas.stamp = SyncStamp(updatedAt: at(10), deviceID: phoneA)
    var sams = base
    sams.acknowledgedBy = [sam]
    sams.stamp = SyncStamp(updatedAt: at(11), deviceID: phoneB)

    // The push path merges whole snapshots, not lists, so the union has to
    // hold there as well or a contested save would drop an acknowledgement.
    let merged = HouseholdSnapshot.merge(
      HouseholdSnapshot(nudges: [adas]), HouseholdSnapshot(nudges: [sams]))
    #expect(Set(try #require(merged.nudges.first).acknowledgedBy) == [ada, sam])
  }

  // MARK: - What reaches the screen

  /// The identity is established rather than assumed.
  ///
  /// This used to read `from: HouseholdIdentity.currentMemberID` and rely on
  /// that being non-nil — which it is only once somebody has picked themselves
  /// in the sharing screen, and which in a test is whatever the last run left
  /// in `UserDefaults`. On a clean container it is nil, the nudge is authorless,
  /// and `applyRemote` correctly reports it as news: a phone with no identity
  /// that never raised the row locally has no way to know it is its own. The
  /// test was asserting the guarantee without setting up either condition that
  /// makes it true, so it passed or failed on ambient state.
  @Test func yourOwnNudgeComingBackIsNotNews() {
    let store = fresh()
    let previous = HouseholdIdentity.currentMemberID
    defer { HouseholdIdentity.currentMemberID = previous }
    let me = UUID()
    HouseholdIdentity.currentMemberID = me

    let mine = HouseholdMerge.stamped(UrgentRequest(needing: "Coriander", for: nil, from: me))
    let fresh = store.applyRemote([mine])
    // The claim is about *this* row, not the whole answer: the store is the
    // real shared file, and a HouseholdShareStore suite running in parallel
    // can legitimately land its own rows in it between clear() and here.
    #expect(
      !fresh.contains { $0.id == mine.id },
      "being notified about your own request is how notifications get muted")
    store.clear()
  }

  /// The other half of the same guarantee, and the one that actually carries it
  /// for a solo user: `raise` always writes locally before anything syncs, so
  /// the row coming back is one this phone has already seen at that
  /// `createdAt`. That holds with no identity at all, which is the case the
  /// test above cannot cover.
  @Test func yourOwnNudgeIsNotNewsEvenWithNoIdentity() throws {
    let store = fresh()
    let previous = HouseholdIdentity.currentMemberID
    defer { HouseholdIdentity.currentMemberID = previous }
    HouseholdIdentity.currentMemberID = nil

    let raised = try #require(store.raise(needing: "Coriander", for: nil))
    // Row-specific for the same reason as above: parallel suites share the
    // store's file, and their rows are allowed to be news.
    #expect(!store.applyRemote([raised]).contains { $0.id == raised.id })
    store.clear()
  }

  @Test func somebodyElsesNudgeIsNews() {
    let store = fresh()
    let theirs = HouseholdMerge.stamped(
      UrgentRequest(needing: "Coriander", for: nil, from: phoneB), author: phoneB)
    #expect(store.applyRemote([theirs]).count == 1)
    store.clear()
  }

  @Test func aNudgeAlreadyHereIsNotNewsASecondTime() {
    let store = fresh()
    let theirs = HouseholdMerge.stamped(
      UrgentRequest(needing: "Coriander", for: nil, from: phoneB), author: phoneB)
    #expect(store.applyRemote([theirs]).count == 1)
    #expect(store.applyRemote([theirs]).isEmpty)
    store.clear()
  }

  /// A re-ask keeps the row's id, so "have I seen this id" is not the same
  /// question as "have I heard this request". Somebody asking again because
  /// nothing happened has to get through.
  @Test func askingAgainIsAnnouncedEvenThoughTheRowIsTheSame() throws {
    let store = fresh()
    let first = HouseholdMerge.stamped(
      UrgentRequest(
        needing: "Coriander", for: nil, from: phoneB,
        now: Date().addingTimeInterval(-600)),
      at: Date().addingTimeInterval(-600), author: phoneB)
    #expect(store.applyRemote([first]).count == 1)

    var again = first
    again.createdAt = .now
    again.expiresAt = Date().addingTimeInterval(UrgentRequest.defaultLifetime)
    again.acknowledgedBy = []
    again = HouseholdMerge.stamped(again, author: phoneB)
    #expect(store.applyRemote([again]).count == 1, "the second ask must still reach someone")
    store.clear()
  }

  @Test func anExpiredNudgeArrivingLateIsNotAnnounced() {
    let store = fresh()
    let stale = HouseholdMerge.stamped(
      UrgentRequest(
        needing: "Coriander", for: nil, from: phoneB,
        now: Date().addingTimeInterval(-48 * 60 * 60)),
      author: phoneB)
    #expect(store.applyRemote([stale]).isEmpty)
    store.clear()
  }

  @Test func nudgesTravelThroughTheCodec() throws {
    let nudge = HouseholdMerge.stamped(
      UrgentRequest(needing: "Coriander", for: curry(), note: "before 6pm"))
    let round = HouseholdRecordCodec.snapshot(
      from: HouseholdRecordCodec.specs(for: HouseholdSnapshot(nudges: [nudge])))
    let back = try #require(round.nudges.first)
    #expect(back.displayName == "Coriander")
    #expect(back.note == "before 6pm")
    #expect(back.expiresAt.timeIntervalSince1970 == nudge.expiresAt.timeIntervalSince1970)
  }

  @Test func theAlertSentenceNamesWhoAndWhatFor() {
    let nudge = UrgentRequest(needing: "Coriander", for: curry(), note: "before 6pm")
    #expect(nudge.alertBody(from: "Sam") == "Sam needs Coriander for Tarka Dal. before 6pm")
    #expect(
      UrgentRequest(needing: "Milk", for: nil).alertBody(from: nil) == "Someone needs Milk.")
  }
}

// MARK: - What the dish is missing

struct MissingIngredientTests {
  private func ingredient(_ name: String, _ measure: String = "") -> RecipeIngredient {
    RecipeIngredient(name: name, measure: measure)
  }

  @Test func onlyWhatThePantryDoesNotCoverIsListed() {
    let missing = NudgeSheet.missing(
      from: [ingredient("Coriander"), ingredient("Onions"), ingredient("Rice")],
      pantry: ["onion", "rice"])
    #expect(missing.map(\.name) == ["Coriander"])
  }

  @Test func anEmptyPantryMeansEverythingIsMissing() {
    let missing = NudgeSheet.missing(
      from: [ingredient("Coriander"), ingredient("Rice")], pantry: [])
    #expect(missing.count == 2)
  }

  @Test func blankIngredientsAreNotSomethingToAskFor() {
    #expect(NudgeSheet.missing(from: [ingredient("   ")], pantry: []).isEmpty)
  }

  /// The screen and the pantry badge on the recipe row must agree about what
  /// is missing, or one of them is lying.
  @Test func theRuleAgreesWithTheMatchScoreItIsDerivedFrom() {
    let ingredients = [ingredient("Coriander"), ingredient("Onions"), ingredient("Rice")]
    let pantry = ["onion", "rice"]
    let score = PantryStore.shared.matchScore(for: ingredients, pantry: pantry)
    let missing = NudgeSheet.missing(from: ingredients, pantry: pantry)
    #expect(score.total - score.have == missing.count)
  }
}

/// Only exists to give `Bundle(for:)` something in the test bundle to find.
private final class BundleAnchor {}
