import Foundation

/// Which of the two planning tiers a household is on.
enum PlanMode: String, Codable, CaseIterable, Sendable {
  /// Everyone has the same privileges. Anybody schedules a meal, anybody
  /// removes one. Two adults sharing a kitchen; a house share.
  case flat
  /// Admins (parents) decide, reviewers (kids) propose. A reviewer's change
  /// becomes a request an admin approves or declines.
  case managed

  var title: String {
    switch self {
    case .flat: "Everyone plans"
    case .managed: "Parents approve"
    }
  }

  var explanation: String {
    switch self {
    case .flat:
      "Everyone in the household can add and remove meals. Best when everyone cooking is an adult."
    case .managed:
      "Admins add and remove meals directly. Everyone else suggests, and an admin says yes or no."
    }
  }

  var icon: String {
    switch self {
    case .flat: "person.2"
    case .managed: "checkmark.shield"
    }
  }
}

/// What one member may do in this household.
enum HouseholdRole: String, Codable, CaseIterable, Sendable {
  case admin
  case reviewer

  /// Deliberately worded for the mode the household is on. "Reviewer" is
  /// the API's word and means nothing to a person; in a managed household
  /// the honest word for the two roles is parent and child.
  func title(in mode: PlanMode) -> String {
    switch (self, mode) {
    case (.admin, .managed): "Parent"
    case (.reviewer, .managed): "Child"
    case (.admin, .flat): "Member"
    case (.reviewer, .flat): "Member"
    }
  }
}

/// Whether a change lands on the plan or in the approval queue.
enum PlanPermission: String, Codable, Sendable {
  case direct
  case propose
}

struct HouseholdMemberRow: Codable, Identifiable, Hashable, Sendable {
  var userId: String
  var role: HouseholdRole
  var name: String
  var joinedAt: Int

  var id: String { userId }
}

struct Household: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var name: String
  var planMode: PlanMode
  var role: HouseholdRole
  var inviteCode: String?
  var permission: PlanPermission?
  var members: [HouseholdMemberRow]

  var isAdmin: Bool { role == .admin }
  var canEditPlanDirectly: Bool {
    planMode == .flat || role == .admin
  }
}

struct PlanEntry: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var day: String
  var slot: String
  var recipeId: String?
  var title: String
  var thumbUrl: String?
  var minutes: Int?
  var servings: Int?
  var addedBy: String?
  var updatedAt: Int
}

struct PlanProposal: Codable, Identifiable, Hashable, Sendable {
  struct Proposer: Codable, Hashable, Sendable {
    var userId: String
    var name: String
  }
  var id: String
  var action: String
  var day: String
  var slot: String
  var recipeId: String?
  var title: String
  var thumbUrl: String?
  var minutes: Int?
  var servings: Int?
  var note: String
  var status: String
  var proposedBy: Proposer
  var createdAt: Int
  var decidedAt: Int?
  var decisionNote: String

  var isRemoval: Bool { action == "remove" }
  var isPending: Bool { status == "pending" }
}

/// The shared meal plan, and the two tiers of who may change it.
///
/// The rule lives on the server — one function, checked on every write —
/// and this mirrors it so the UI can show the right button before the
/// round trip. It does not *enforce* it: a build with a patched client
/// still gets a 202 and a proposal rather than an entry.
@MainActor
@Observable
final class HouseholdPlanStore {
  static let shared = HouseholdPlanStore()
  private init() {}

  private(set) var household: Household?
  private(set) var entries: [PlanEntry] = []
  private(set) var pending: [PlanProposal] = []
  private(set) var allProposals: [PlanProposal] = []
  private(set) var isLoading = false
  private(set) var lastError: String?
  /// Set when the last write became a proposal rather than an entry, so the
  /// caller can say "sent to a parent" instead of silently doing nothing
  /// visible.
  private(set) var lastWasProposal = false

  private struct HouseholdResponse: Decodable { var household: Household }
  private struct PlanResponse: Decodable {
    var planMode: PlanMode
    var permission: PlanPermission
    var entries: [PlanEntry]
    var pending: [PlanProposal]
  }
  private struct ProposalsResponse: Decodable { var proposals: [PlanProposal] }
  private struct EntryResponse: Decodable {
    struct Entry: Decodable { var id: String }
    var entry: Entry?
  }
  private struct ProposedResponse: Decodable {
    struct Proposed: Decodable { var id: String; var status: String }
    var proposed: Proposed?
  }
  private struct InviteResponse: Decodable { var code: String }

  private struct CreateBody: Encodable { var name: String; var planMode: String }
  private struct JoinBody: Encodable { var code: String }
  private struct SettingsBody: Encodable { var name: String?; var planMode: String? }
  private struct RoleBody: Encodable { var role: String }
  private struct DecisionBody: Encodable { var approve: Bool; var note: String }
  private struct EntryBody: Encodable {
    var day: String
    var slot: String
    var recipeId: String?
    var title: String?
    var servings: Int?
    var note: String?
  }

  private var token: String? { AccountStore.shared.sessionToken }

  // MARK: - Household

  func createHousehold(name: String, mode: PlanMode) async {
    guard let token else { return }
    await run {
      let response: HouseholdResponse = try await PantryAPI.send(
        "POST", "/v2/households", body: CreateBody(name: name, planMode: mode.rawValue),
        token: token, as: HouseholdResponse.self)
      self.household = response.household
      await AccountStore.shared.refresh()
    }
  }

  func join(code: String) async {
    guard let token else { return }
    await run {
      let response: HouseholdResponse = try await PantryAPI.send(
        "POST", "/v2/households/join", body: JoinBody(code: code.uppercased()),
        token: token, as: HouseholdResponse.self)
      self.household = response.household
      await AccountStore.shared.refresh()
      await self.loadPlan()
    }
  }

  func load(_ householdId: String) async {
    guard let token else { return }
    await run {
      let response: HouseholdResponse = try await PantryAPI.send(
        "GET", "/v2/households/\(householdId)", token: token, as: HouseholdResponse.self)
      self.household = response.household
      await self.loadPlan()
    }
  }

  func setPlanMode(_ mode: PlanMode) async {
    guard let token, let id = household?.id else { return }
    await run {
      let response: HouseholdResponse = try await PantryAPI.send(
        "PATCH", "/v2/households/\(id)", body: SettingsBody(name: nil, planMode: mode.rawValue),
        token: token, as: HouseholdResponse.self)
      self.household = response.household
      // Switching to flat declines every pending proposal on the server, so
      // the local queue has to be re-read rather than kept.
      await self.loadPlan()
      await self.loadAllProposals()
    }
  }

  func setRole(_ role: HouseholdRole, for userId: String) async {
    guard let token, let id = household?.id else { return }
    await run {
      _ = try await PantryAPI.raw(
        "PATCH", "/v2/households/\(id)/members/\(userId)", body: RoleBody(role: role.rawValue),
        token: token)
      await self.load(id)
    }
  }

  func remove(memberId: String) async {
    guard let token, let id = household?.id else { return }
    await run {
      _ = try await PantryAPI.raw("DELETE", "/v2/households/\(id)/members/\(memberId)", token: token)
      await self.load(id)
    }
  }

  @discardableResult
  func newInviteCode() async -> String? {
    guard let token, let id = household?.id else { return nil }
    let response: InviteResponse? = try? await PantryAPI.send(
      "POST", "/v2/households/\(id)/invite", token: token, as: InviteResponse.self)
    if let code = response?.code { household?.inviteCode = code }
    return response?.code
  }

  // MARK: - The plan

  func loadPlan(from: Date = .now, days: Int = 21) async {
    guard let token, let id = household?.id else { return }
    let calendar = Calendar.current
    let start = Self.dayString(calendar.startOfDay(for: from))
    let end = Self.dayString(calendar.date(byAdding: .day, value: days, to: from) ?? from)
    isLoading = true
    defer { isLoading = false }
    if let response: PlanResponse = try? await PantryAPI.send(
      "GET", "/v2/households/\(id)/plan",
      query: [URLQueryItem(name: "from", value: start), URLQueryItem(name: "to", value: end)],
      token: token, as: PlanResponse.self)
    {
      entries = response.entries
      pending = response.pending
      household?.planMode = response.planMode
      household?.permission = response.permission
    }
  }

  func loadAllProposals() async {
    guard let token, let id = household?.id else { return }
    if let response: ProposalsResponse = try? await PantryAPI.send(
      "GET", "/v2/households/\(id)/proposals", token: token, as: ProposalsResponse.self)
    {
      allProposals = response.proposals
    }
  }

  /// Put a recipe on the plan — or ask for it, depending on the tier.
  ///
  /// Returns whether it became a proposal, so the caller can say "sent to a
  /// parent" rather than showing an unchanged plan and leaving a child
  /// wondering whether the tap registered.
  @discardableResult
  func schedule(
    recipeId: String?, title: String, on day: Date, slot: String = "dinner",
    servings: Int? = nil, note: String = ""
  ) async -> Bool {
    guard let token, let id = household?.id else { return false }
    lastWasProposal = false
    let body = EntryBody(
      day: Self.dayString(day), slot: slot, recipeId: recipeId,
      title: title, servings: servings, note: note)
    do {
      let data = try await PantryAPI.raw(
        "PUT", "/v2/households/\(id)/plan", body: body, token: token)
      // 202 with `proposed` is the managed-household reviewer path. The
      // status code is what distinguishes them on the wire; the body shape
      // is what distinguishes them here, and either is sufficient.
      let proposed = try? JSONDecoder().decode(ProposedResponse.self, from: data)
      lastWasProposal = proposed?.proposed != nil
      await loadPlan()
      return lastWasProposal
    } catch {
      lastError = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      return false
    }
  }

  @discardableResult
  func removeEntry(_ entryId: String) async -> Bool {
    guard let token, let id = household?.id else { return false }
    lastWasProposal = false
    do {
      let data = try await PantryAPI.raw("DELETE", "/v2/households/\(id)/plan/\(entryId)", token: token)
      let proposed = try? JSONDecoder().decode(ProposedResponse.self, from: data)
      lastWasProposal = proposed?.proposed != nil
      await loadPlan()
      return lastWasProposal
    } catch {
      lastError = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      return false
    }
  }

  func decide(_ proposalId: String, approve: Bool, note: String = "") async {
    guard let token, let id = household?.id else { return }
    await run {
      _ = try await PantryAPI.raw(
        "POST", "/v2/households/\(id)/proposals/\(proposalId)/decide",
        body: DecisionBody(approve: approve, note: note), token: token)
      await self.loadPlan()
      await self.loadAllProposals()
    }
  }

  // MARK: - Plumbing

  // Built once — `DateFormatter.init` costs real time and this runs per
  // rendered row. Formatting through a shared `DateFormatter` is
  // thread-safe (mutating it is not, and nothing here mutates it).
  private nonisolated static let dayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    // A fixed locale and calendar. A device on a Buddhist or Japanese
    // calendar formats "yyyy-MM-dd" as its own era otherwise, and the
    // server's date keys stop lining up with everybody else's.
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()

  nonisolated static func dayString(_ date: Date) -> String {
    dayFormatter.string(from: date)
  }

  func entry(on day: Date, slot: String = "dinner") -> PlanEntry? {
    let key = Self.dayString(day)
    return entries.first { $0.day == key && $0.slot == slot }
  }

  func proposals(on day: Date, slot: String = "dinner") -> [PlanProposal] {
    let key = Self.dayString(day)
    return pending.filter { $0.day == key && $0.slot == slot }
  }

  private func run(_ work: @escaping () async throws -> Void) async {
    lastError = nil
    isLoading = true
    defer { isLoading = false }
    do {
      try await work()
    } catch {
      lastError = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
    }
  }
}
