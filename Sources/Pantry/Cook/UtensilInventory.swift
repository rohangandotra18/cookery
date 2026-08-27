import Foundation
import Observation

/// What is actually in this user's kitchen.
///
/// Persisted as JSON through `FileStore`, in the shape `HouseholdProfile` uses:
/// a snapshot of raw strings rather than the enum itself. That is not style.
/// The loader falls back to "seed the basics" when a decode fails, so a single
/// unrecognised utensil written by a newer build would otherwise wipe the sizes
/// the user typed in. Utensils are decoded as raw strings and `compactMap`ped,
/// so an unknown one is skipped and everything else survives.
@MainActor
@Observable
final class UtensilInventory {
  static let shared = UtensilInventory()

  private static let storeKey = "utensil_inventory_v1"

  /// Everything owned, in a stable display order.
  var owned: [OwnedUtensil] {
    didSet { save() }
  }

  /// False until the seed has been written once.
  ///
  /// Without this flag "I own nothing" and "I have never been asked" are the
  /// same empty array, and a user who deliberately unticked everything would
  /// get the basic kitchen handed back to them on next launch.
  private(set) var seeded: Bool {
    didSet { save() }
  }

  private init() {
    let loaded = Self.load()
    if loaded.seeded {
      owned = loaded.owned
      seeded = true
    } else {
      owned = Self.basicKitchen()
      seeded = true
      // `didSet` does not fire from an initializer, so persist the seed by hand.
      save()
    }
  }

  // MARK: - Limits

  /// The bands the steppers run in, shared with "add another" so the add can
  /// never mint a size the stepper cannot get back to.
  nonisolated static let inchRange: ClosedRange<Double> = 4...24
  nonisolated static let litreRange: ClosedRange<Double> = 0.25...40
  /// How many of one kind a kitchen may hold. Six is past any real cupboard
  /// and it stops "Add another" from being unbounded — the substitution search
  /// walks the inventory once per requirement per plan build.
  nonisolated static let maxCopies = 6

  // MARK: - Queries

  /// True when at least one is owned.
  func owns(_ utensil: Utensil) -> Bool {
    owned.contains { $0.utensil == utensil }
  }

  /// Every one of this kind, roomiest first.
  func copies(of utensil: Utensil) -> [OwnedUtensil] {
    owned.filter { $0.utensil == utensil }
  }

  /// The one the planner would reach for: the roomiest of that kind.
  ///
  /// It used to be `.first`, which was the same thing while only one of each
  /// could be owned and is an arbitrary pick now that two can. Roomiest is
  /// what `UtensilSubstitution.bestOwned` and the batching maths already use,
  /// so this agrees with them rather than quietly disagreeing.
  func entry(for utensil: Utensil) -> OwnedUtensil? {
    copies(of: utensil).max { Self.working($0) < Self.working($1) }
  }

  /// A snapshot safe to hand to the pure planning code.
  var snapshot: [OwnedUtensil] { owned }

  // MARK: - Mutation

  /// Adds the first of a kind. Deliberately refuses a second: a second one is
  /// `addAnother`, so a stray tap on a toggle can never double the kitchen up.
  func add(_ utensil: Utensil) {
    guard !owns(utensil) else { return }
    owned = Self.sorted(owned + [OwnedUtensil(utensil: utensil)])
  }

  /// A second (or third) of the same kind, one size up from the roomiest you
  /// already have — which is the reason for owning two.
  @discardableResult
  func addAnother(_ utensil: Utensil) -> OwnedUtensil? {
    let existing = copies(of: utensil)
    guard !existing.isEmpty, existing.count < Self.maxCopies else { return nil }
    var next = OwnedUtensil(utensil: utensil)
    switch existing.first?.capacity ?? utensil.nominalCapacity {
    case .diameter(let inches):
      next.inches = min(Self.inchRange.upperBound, inches + 2)
    case .volume(let litres):
      next.litres = min(Self.litreRange.upperBound, litres + 1)
    case nil:
      break
    }
    owned = Self.sorted(owned + [next])
    return next
  }

  /// Every one of this kind. The toggle's other half.
  func removeAll(of utensil: Utensil) {
    owned.removeAll { $0.utensil == utensil }
  }

  /// One particular pan, by identity — which is the only way to say "the small
  /// skillet" once there are two.
  func remove(id: UUID) {
    owned.removeAll { $0.id == id }
  }

  func toggle(_ utensil: Utensil) {
    if owns(utensil) { removeAll(of: utensil) } else { add(utensil) }
  }

  /// Sets the diameter of one pan. Keyed by id, not by kind: with two skillets
  /// on screen, a kind-keyed setter moved whichever row happened to be first
  /// however hard you pressed the other one's stepper.
  ///
  /// Deliberately does not re-sort. `sorted` puts the roomiest of a kind
  /// first, so re-sorting here would slide the row out from under the finger
  /// mid-stepper and the next tap would land on the other pan.
  func setInches(_ inches: Double?, forID id: UUID) {
    guard let idx = owned.firstIndex(where: { $0.id == id }) else { return }
    owned[idx].inches = inches.map { min(Self.inchRange.upperBound, max(Self.inchRange.lowerBound, $0)) }
  }

  func setLitres(_ litres: Double?, forID id: UUID) {
    guard let idx = owned.firstIndex(where: { $0.id == id }) else { return }
    owned[idx].litres = litres.map { min(Self.litreRange.upperBound, max(Self.litreRange.lowerBound, $0)) }
  }

  /// Back to the starting kitchen. Offered in the editor, not automatic.
  func resetToBasics() {
    owned = Self.basicKitchen()
  }

  // MARK: - Seed

  /// A kitchen almost everyone already has. Deliberately modest: over-seeding
  /// is worse than under-seeding, because the whole feature turns on the app
  /// believing the user when it says what they own.
  ///
  /// `nonisolated` so the planning code and its tests can reach a default
  /// kitchen without hopping to the main actor for a constant.
  nonisolated static func basicKitchen() -> [OwnedUtensil] {
    sorted([
      OwnedUtensil(utensil: .skillet, inches: 10),
      OwnedUtensil(utensil: .nonstickSkillet, inches: 10),
      OwnedUtensil(utensil: .saucepan, litres: 2),
      OwnedUtensil(utensil: .stockpot, litres: 6),
      OwnedUtensil(utensil: .sheetPan),
      OwnedUtensil(utensil: .casseroleDish, litres: 3),
      OwnedUtensil(utensil: .colander),
      OwnedUtensil(utensil: .sieve),
      OwnedUtensil(utensil: .mixingBowl, litres: 3),
      OwnedUtensil(utensil: .whisk),
      OwnedUtensil(utensil: .woodenSpoon),
      OwnedUtensil(utensil: .tongs),
      OwnedUtensil(utensil: .chefsKnife),
      OwnedUtensil(utensil: .cuttingBoard),
      OwnedUtensil(utensil: .boxGrater),
      OwnedUtensil(utensil: .measuringCups),
      OwnedUtensil(utensil: .measuringSpoons),
      OwnedUtensil(utensil: .kettle),
    ])
  }

  /// Grouped by role for the editor, in `UtensilRole.allCases` order.
  nonisolated static func catalogByRole() -> [(role: UtensilRole, utensils: [Utensil])] {
    UtensilRole.allCases.compactMap { role in
      let members = Utensil.allCases.filter { $0.role == role }
      guard !members.isEmpty else { return nil }
      return (role, members)
    }
  }

  /// Catalogue order, then roomiest first inside a kind, then id.
  ///
  /// The id tie-break is not decoration. `sorted(by:)` is not a stable sort,
  /// and two rows of the same kind and size compare equal in both directions —
  /// so without a final tie-break the two skillets traded places every time
  /// the file was read, for no reason the user could see.
  nonisolated private static func sorted(_ rows: [OwnedUtensil]) -> [OwnedUtensil] {
    let order = Dictionary(
      uniqueKeysWithValues: Utensil.allCases.enumerated().map { ($0.element, $0.offset) })
    return rows.sorted { a, b in
      let left = order[a.utensil] ?? 0
      let right = order[b.utensil] ?? 0
      if left != right { return left < right }
      let roomA = working(a)
      let roomB = working(b)
      if roomA != roomB { return roomA > roomB }
      return a.id.uuidString < b.id.uuidString
    }
  }

  /// How much this one holds, for ordering. 0 for anything with no size.
  nonisolated static func working(_ owned: OwnedUtensil) -> Double {
    owned.capacity?.workingGrams ?? 0
  }

  // MARK: - Persistence

  private struct Row: Codable {
    var id: UUID = UUID()
    var utensil: String = ""
    var inches: Double?
    var litres: Double?

    init(_ owned: OwnedUtensil) {
      id = owned.id
      utensil = owned.utensil.rawValue
      inches = owned.inches
      litres = owned.litres
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
      utensil = (try? c.decode(String.self, forKey: .utensil)) ?? ""
      inches = try? c.decode(Double.self, forKey: .inches)
      litres = try? c.decode(Double.self, forKey: .litres)
    }

    /// nil for a utensil this build has never heard of — dropped rather than
    /// throwing, so one unknown row does not empty the kitchen.
    var resolved: OwnedUtensil? {
      guard let kind = Utensil(rawValue: utensil) else { return nil }
      return OwnedUtensil(id: id, utensil: kind, inches: inches, litres: litres)
    }
  }

  private struct Snapshot: Codable {
    var rows: [Row] = []
    var seeded: Bool = false

    init(rows: [Row], seeded: Bool) {
      self.rows = rows
      self.seeded = seeded
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      rows = (try? c.decode([Row].self, forKey: .rows)) ?? []
      seeded = (try? c.decode(Bool.self, forKey: .seeded)) ?? false
    }
  }

  /// The file format did not change when a kitchen was allowed two skillets,
  /// and the store key did not move. A second skillet is a second row with the
  /// same `"utensil":"skillet"` string and a different id, which is a shape
  /// `Snapshot` already had — so there is nothing to migrate and the instinct
  /// to bump this to `_v2` would only throw away everyone's sizes.
  ///
  /// Two cheap guards on the way in. A duplicate id would make `ForEach` drop
  /// a row and `remove(id:)` delete two at once, and an uncapped kind would
  /// make every plan build walk a list nobody meant to have.
  private static func load() -> (owned: [OwnedUtensil], seeded: Bool) {
    guard let data = FileStore.read(key: storeKey),
      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
    else { return ([], false) }
    var seenIDs: Set<UUID> = []
    var perKind: [Utensil: Int] = [:]
    var rows: [OwnedUtensil] = []
    for row in sorted(snapshot.rows.compactMap(\.resolved)) {
      guard seenIDs.insert(row.id).inserted else { continue }
      let count = perKind[row.utensil, default: 0]
      guard count < maxCopies else { continue }
      perKind[row.utensil] = count + 1
      rows.append(row)
    }
    return (rows, snapshot.seeded)
  }

  private func save() {
    let snapshot = Snapshot(rows: owned.map(Row.init), seeded: seeded)
    if let data = try? JSONEncoder().encode(snapshot) {
      FileStore.write(data, key: Self.storeKey)
    }
  }
}
