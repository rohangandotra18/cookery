import Foundation
import Observation

/// Keeps the household profile — how many people, their names, their diets
/// and allergies — saved on the Cookery account, so a new phone signs in
/// and finds the family instead of an empty form.
///
/// The rules are deliberately few:
///
///   - The phone is the editor. Any local change pushes (debounced) while
///     signed in; the server copy is a backup, not a second author.
///   - The server copy is adopted exactly once: on sign-in, when this
///     device has nothing of its own (setup never finished, no members, no
///     diets). That is the reinstall/new-phone case. A device mid-setup is
///     never overwritten by a stale backup.
///   - Signed out means nothing happens. The profile keeps working from
///     disk exactly as before accounts existed.
///
/// Wire shapes match `PUT /v2/me/profile`: diets and allergens travel as
/// raw slugs, and unknown slugs coming back are dropped by the tolerant
/// decoding in `HouseholdMember` — same policy as the local store.
@MainActor
@Observable
final class ProfileSync {
  static let shared = ProfileSync()

  /// The last push failure, for Settings to surface if it ever wants to.
  private(set) var lastError: String?

  private var pushTask: Task<Void, Never>?
  private var started = false

  private init() {}

  /// Call once at launch, after `AccountStore.restore()` has had its
  /// chance. Registers for future edits and sign-ins, then reconciles.
  func start() async {
    guard !started else { return }
    started = true
    HouseholdProfile.shared.onProfileChanged = { [weak self] in
      self?.schedulePush()
    }
    // The head count is pushed as its own field, and changing it used to reach
    // the account only at the next launch: `householdSize` had no change hook
    // at all, unlike the profile.
    HouseholdSettings.shared.onHouseholdSizeChanged = { [weak self] in
      self?.schedulePush()
    }
    AccountStore.shared.onSignedIn = { [weak self] in
      Task { await self?.reconcile() }
    }
    await reconcile()
  }

  /// Pull-or-push, per the rules above.
  func reconcile() async {
    guard let token = AccountStore.shared.sessionToken else { return }
    let profile = HouseholdProfile.shared
    let settings = HouseholdSettings.shared

    guard let remote = try? await PantryAPI.send(
      "GET", "/v2/me/profile", token: token, as: WireProfile.self)
    else { return }

    // Blank seats do not count as local data. The head count creates them, so
    // a fresh install where somebody merely opened Settings > People has a
    // non-empty `members` and nothing in it — and testing `members.isEmpty`
    // would permanently refuse to restore that account's saved family.
    let localIsBlank =
      !profile.setupCompleted && profile.members.allSatisfy(\.isBlank) && profile.diets.isEmpty
    if let size = remote.householdSize, localIsBlank {
      // A fresh install signing in to an account that has a saved family:
      // adopt it, and skip the setup wizard asking questions the account
      // already answered.
      settings.householdSize = min(12, max(1, size))
      profile.members = remote.people.map { person in
        HouseholdMember(
          id: UUID(uuidString: person.id) ?? UUID(),
          name: person.name,
          allergens: person.allergens.compactMap(Allergen.init(rawValue:)),
          diets: person.diets.compactMap(Diet.init(rawValue:))
        )
      }
      profile.diets = remote.diets.compactMap(Diet.init(rawValue:))
      profile.setupCompleted = true
      // The account stores the count and the roster as two independent fields
      // and never checks they agree — so re-apply the invariant here rather
      // than adopting somebody else's drift.
      profile.setMemberCount(settings.householdSize)
    } else {
      // This device has the story; make the account match it.
      await push()
    }
  }

  /// Debounced: a person toggling five allergens should cost one request,
  /// not five.
  func schedulePush() {
    guard AccountStore.shared.sessionToken != nil else { return }
    pushTask?.cancel()
    pushTask = Task {
      try? await Task.sleep(for: .seconds(1.5))
      guard !Task.isCancelled else { return }
      await self.push()
    }
  }

  func push() async {
    guard let token = AccountStore.shared.sessionToken else { return }
    let profile = HouseholdProfile.shared
    let body = WireProfile(
      householdSize: HouseholdSettings.shared.householdSize,
      diets: profile.diets.map(\.rawValue),
      people: profile.members.map { member in
        WirePerson(
          id: member.id.uuidString,
          name: member.name,
          diets: member.diets.map(\.rawValue),
          allergens: member.allergens.map(\.rawValue)
        )
      }
    )
    do {
      _ = try await PantryAPI.raw("PUT", "/v2/me/profile", body: body, token: token)
      lastError = nil
    } catch {
      // Kept for the next foreground reconcile; a failed backup must never
      // interrupt someone mid-edit.
      lastError = error.localizedDescription
    }
  }

  // MARK: - Wire shapes

  private struct WirePerson: Codable {
    var id: String
    var name: String
    var diets: [String]
    var allergens: [String]
  }

  private struct WireProfile: Codable {
    var householdSize: Int?
    var diets: [String] = []
    var people: [WirePerson] = []
  }
}
