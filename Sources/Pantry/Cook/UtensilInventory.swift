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

  // MARK: - Queries

  func owns(_ utensil: Utensil) -> Bool {
    owned.contains { $0.utensil == utensil }
  }

  func entry(for utensil: Utensil) -> OwnedUtensil? {
    owned.first { $0.utensil == utensil }
  }

  /// A snapshot safe to hand to the pure planning code.
  var snapshot: [OwnedUtensil] { owned }

  // MARK: - Mutation

  func add(_ utensil: Utensil) {
    guard !owns(utensil) else { return }
    owned.append(OwnedUtensil(utensil: utensil))
    owned = Self.sorted(owned)
  }

  func remove(_ utensil: Utensil) {
    owned.removeAll { $0.utensil == utensil }
  }

  func toggle(_ utensil: Utensil) {
    if owns(utensil) { remove(utensil) } else { add(utensil) }
  }

  /// Sets the diameter of a pan. Ignored for anything not measured that way,
  /// because a 12-inch stockpot is a number nobody can act on.
  func setInches(_ inches: Double?, for utensil: Utensil) {
    guard let idx = owned.firstIndex(where: { $0.utensil == utensil }) else { return }
    owned[idx].inches = inches.map { min(24, max(4, $0)) }
  }

  func setLitres(_ litres: Double?, for utensil: Utensil) {
    guard let idx = owned.firstIndex(where: { $0.utensil == utensil }) else { return }
    owned[idx].litres = litres.map { min(40, max(0.25, $0)) }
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

  nonisolated private static func sorted(_ rows: [OwnedUtensil]) -> [OwnedUtensil] {
    let order = Dictionary(
      uniqueKeysWithValues: Utensil.allCases.enumerated().map { ($0.element, $0.offset) })
    return rows.sorted { (order[$0.utensil] ?? 0) < (order[$1.utensil] ?? 0) }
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

  private static func load() -> (owned: [OwnedUtensil], seeded: Bool) {
    guard let data = FileStore.read(key: storeKey),
      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
    else { return ([], false) }
    return (sorted(snapshot.rows.compactMap(\.resolved)), snapshot.seeded)
  }

  private func save() {
    let snapshot = Snapshot(rows: owned.map(Row.init), seeded: seeded)
    if let data = try? JSONEncoder().encode(snapshot) {
      FileStore.write(data, key: Self.storeKey)
    }
  }
}
