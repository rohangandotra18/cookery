import Foundation
import Observation

/// How the user prefers to plan meals. Asked during setup, changeable in
/// Settings; `MealPlanView` renders a different screen for each.
enum PlanningStyle: String, Codable, CaseIterable, Sendable {
  /// Recipes assigned to days of the week.
  case byDay
  /// A flat list of meals to cook, no dates attached.
  case simpleList

  var title: String {
    switch self {
    case .byDay: "By day of the week"
    case .simpleList: "A simple list"
    }
  }

  var blurb: String {
    switch self {
    case .byDay: "Give each night a dish. Best if you shop for a set week."
    case .simpleList: "Just a list of meals to cook, in no particular order."
    }
  }

  var icon: String {
    switch self {
    case .byDay: "calendar"
    case .simpleList: "list.bullet"
    }
  }
}

/// Who is eating, what they cannot eat, and how they want to plan.
///
/// Persisted as JSON through `FileStore` (the same mechanism `PantryStore`
/// uses) rather than `UserDefaults`, because members are structured rows
/// rather than scalars. `HouseholdSettings` keeps the scalar settings
/// (household size, store, grams) — this type owns everything dietary.
@MainActor
@Observable
final class HouseholdProfile {
  static let shared = HouseholdProfile()

  private static let storeKey = "household_profile_v1"

  var members: [HouseholdMember] {
    didSet { save() }
  }

  var diets: [Diet] {
    didSet { save() }
  }

  var planningStyle: PlanningStyle {
    didSet { save() }
  }

  /// False until the setup wizard finishes or is skipped.
  var setupCompleted: Bool {
    didSet { save() }
  }

  /// Fired after every save. `ProfileSync` schedules its account backup
  /// here; a closure rather than an import keeps this type free of any
  /// networking.
  var onProfileChanged: (() -> Void)?

  private init() {
    let stored = Self.load()
    members = stored.members
    diets = stored.diets
    planningStyle = stored.planningStyle
    setupCompleted = stored.setupCompleted
  }

  // MARK: - Derived

  /// Every allergen anyone in the house reacts to.
  var allAllergens: Set<Allergen> {
    Set(members.flatMap(\.allergens))
  }

  /// Every diet in force at this table: the household-wide ones plus each
  /// person's own. This is what screening and badges read — `diets` alone
  /// misses Sam being vegetarian in a household that isn't.
  var activeDiets: [Diet] {
    let all = Set(diets).union(members.flatMap(\.diets))
    return Diet.allCases.filter(all.contains)
  }

  var hasAnyRestriction: Bool {
    !allAllergens.isEmpty || !activeDiets.isEmpty
  }

  /// Names of the people who react to `allergen`, for "— Sam is allergic" copy.
  func members(affectedBy allergen: Allergen) -> [String] {
    members.filter { $0.allergens.contains(allergen) }.map(\.displayName)
  }

  /// Human phrase naming who is affected: "Sam", "Sam and Alex", "Sam, Alex and Jordan".
  func affectedPhrase(for allergen: Allergen) -> String? {
    let names = members(affectedBy: allergen)
    switch names.count {
    case 0: return nil
    case 1: return names[0]
    case 2: return "\(names[0]) and \(names[1])"
    default:
      return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
  }

  // MARK: - Mutation helpers

  func addMember(name: String = "", allergens: [Allergen] = []) {
    members.append(HouseholdMember(name: name, allergens: allergens))
  }

  func removeMember(id: UUID) {
    members.removeAll { $0.id == id }
  }

  func toggle(_ diet: Diet) {
    if let idx = diets.firstIndex(of: diet) {
      diets.remove(at: idx)
    } else {
      diets.append(diet)
    }
  }

  func toggle(_ allergen: Allergen, forMemberID id: UUID) {
    guard let idx = members.firstIndex(where: { $0.id == id }) else { return }
    if let hit = members[idx].allergens.firstIndex(of: allergen) {
      members[idx].allergens.remove(at: hit)
    } else {
      members[idx].allergens.append(allergen)
    }
  }

  func toggle(_ diet: Diet, forMemberID id: UUID) {
    guard let idx = members.firstIndex(where: { $0.id == id }) else { return }
    if let hit = members[idx].diets.firstIndex(of: diet) {
      members[idx].diets.remove(at: hit)
    } else {
      members[idx].diets.append(diet)
    }
  }

  /// Grows `members` to `count` rows with blank people, so a household of
  /// five always has five rows to put names on. Never shrinks: rows carry
  /// allergy lists, and stepping a counter down must not delete one.
  func ensureMemberCount(_ count: Int) {
    while members.count < count {
      members.append(HouseholdMember())
    }
  }

  /// Wipes the profile back to first-launch state. Used by the debug switch
  /// and by "Reset setup" in Settings.
  func reset() {
    members = []
    diets = []
    planningStyle = .byDay
    setupCompleted = false
  }

  // MARK: - Persistence

  private struct Snapshot: Codable {
    var members: [HouseholdMember] = []
    var diets: [String] = []
    var planningStyle: String = PlanningStyle.byDay.rawValue
    var setupCompleted: Bool = false
  }

  private struct Loaded {
    var members: [HouseholdMember]
    var diets: [Diet]
    var planningStyle: PlanningStyle
    var setupCompleted: Bool
  }

  private static func load() -> Loaded {
    guard let data = FileStore.read(key: storeKey),
      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
    else {
      return Loaded(members: [], diets: [], planningStyle: .byDay, setupCompleted: false)
    }
    return Loaded(
      members: snapshot.members,
      diets: snapshot.diets.compactMap(Diet.init(rawValue:)),
      planningStyle: PlanningStyle(rawValue: snapshot.planningStyle) ?? .byDay,
      setupCompleted: snapshot.setupCompleted
    )
  }

  private func save() {
    let snapshot = Snapshot(
      members: members,
      diets: diets.map(\.rawValue),
      planningStyle: planningStyle.rawValue,
      setupCompleted: setupCompleted
    )
    if let data = try? JSONEncoder().encode(snapshot) {
      // Async: `didSet` on `members` fires per keystroke while a name is
      // being typed, and a synchronous atomic write per keystroke is felt
      // on older phones. The queue is FIFO, so the last save wins.
      FileStore.writeAsync(data, key: Self.storeKey)
    }
    onProfileChanged?()
  }
}
