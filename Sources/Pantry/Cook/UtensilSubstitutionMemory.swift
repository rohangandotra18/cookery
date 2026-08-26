import Foundation
import Observation

/// What the user decided the last time we offered this stand-in.
struct SubstitutionVerdict: Equatable, Sendable, Hashable, Identifiable {
  var required: Utensil
  var stand: Utensil
  /// True when they used it, false when they turned it down.
  var accepted: Bool
  /// How many times that decision has been repeated. A decision made four
  /// times is not the same as one made once by mistake.
  var count: Int = 1
  var lastUsed: Date = .now

  var id: String { "\(required.rawValue)>\(stand.rawValue)" }

  var summary: String {
    let verb = accepted ? "Use" : "Never use"
    return "\(verb) \(stand.title.lowercased()) for \(required.title.lowercased())"
  }
}

/// The pure half of "track them, and keep that knowledge inside it".
///
/// Kept separate from the store so the rule can be tested without touching
/// disk, for the reason every remembered preference in the app splits that way:
/// the interesting part is the decision, not the file.
enum SubstitutionJudgement {

  /// What the UI should do with a requirement the user cannot meet outright.
  enum Preference: Equatable, Sendable {
    /// Settled before. Apply it and say nothing — being asked the same
    /// question every Tuesday is the opposite of the app learning anything.
    case silent(AppliedSubstitution)
    /// Never been asked. Offer it, and record the answer.
    case offer(AppliedSubstitution)
    /// Everything on offer has been turned down before, or there was nothing
    /// to offer. Say so rather than re-asking.
    case none
  }

  static func verdict(for required: Utensil, stand: Utensil, in memory: [SubstitutionVerdict])
    -> SubstitutionVerdict?
  {
    memory.first { $0.required == required && $0.stand == stand }
  }

  /// Picks the stand-in to use, honouring what the user has already told us.
  ///
  /// `candidates` arrives ranked by `UtensilSubstitution`, so "closest" is
  /// already decided; this only overrides that ranking with evidence, and only
  /// ever narrows the field. A rejected pair is removed outright — it is never
  /// re-offered, not even as a second choice, because the user's "no" was about
  /// this pairing and not about its position in a list.
  static func preferredSubstitute(
    for required: Utensil,
    among candidates: [AppliedSubstitution],
    memory: [SubstitutionVerdict] = []
  ) -> Preference {
    let allowed = candidates.filter { candidate in
      guard let verdict = verdict(for: required, stand: candidate.stand.utensil, in: memory)
      else { return true }
      return verdict.accepted
    }
    guard !allowed.isEmpty else { return .none }

    let accepted = allowed.compactMap { candidate -> (AppliedSubstitution, SubstitutionVerdict)? in
      guard let verdict = verdict(for: required, stand: candidate.stand.utensil, in: memory),
        verdict.accepted
      else { return nil }
      return (candidate, verdict)
    }
    if let best = accepted.max(by: { lhs, rhs in
      if lhs.1.count != rhs.1.count { return lhs.1.count < rhs.1.count }
      return lhs.1.lastUsed < rhs.1.lastUsed
    }) {
      return .silent(best.0)
    }
    return .offer(allowed[0])
  }
}

/// Remembers which substitutions this user accepts and which they refuse.
///
/// Persisted through `FileStore` with the tolerant-decode rule: utensils go to
/// disk as raw strings and a row naming one this build does not know is
/// dropped, not thrown, so a downgrade cannot erase the whole record.
@MainActor
@Observable
final class UtensilSubstitutionMemory {
  static let shared = UtensilSubstitutionMemory()

  private static let storeKey = "utensil_substitutions_v1"

  private(set) var verdicts: [SubstitutionVerdict] {
    didSet { save() }
  }

  private init() {
    verdicts = Self.load()
  }

  /// A snapshot safe to hand to the pure planning code.
  var snapshot: [SubstitutionVerdict] { verdicts }

  // MARK: - Recording

  func accept(required: Utensil, stand: Utensil) { record(required: required, stand: stand, accepted: true) }

  func reject(required: Utensil, stand: Utensil) { record(required: required, stand: stand, accepted: false) }

  private func record(required: Utensil, stand: Utensil, accepted: Bool) {
    guard let idx = verdicts.firstIndex(where: { $0.required == required && $0.stand == stand })
    else {
      verdicts.append(SubstitutionVerdict(required: required, stand: stand, accepted: accepted))
      return
    }
    // Changing their mind resets the count: the old tally was evidence for the
    // opposite answer and carrying it over would make the new answer look weak.
    if verdicts[idx].accepted == accepted {
      verdicts[idx].count += 1
    } else {
      verdicts[idx].accepted = accepted
      verdicts[idx].count = 1
    }
    verdicts[idx].lastUsed = .now
  }

  func forget(required: Utensil, stand: Utensil) {
    verdicts.removeAll { $0.required == required && $0.stand == stand }
  }

  func forgetAll() {
    verdicts = []
  }

  // MARK: - Persistence

  private struct Row: Codable {
    var required: String = ""
    var stand: String = ""
    var accepted: Bool = true
    var count: Int = 1
    var lastUsed: Date = .now

    init(_ verdict: SubstitutionVerdict) {
      required = verdict.required.rawValue
      stand = verdict.stand.rawValue
      accepted = verdict.accepted
      count = verdict.count
      lastUsed = verdict.lastUsed
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      required = (try? c.decode(String.self, forKey: .required)) ?? ""
      stand = (try? c.decode(String.self, forKey: .stand)) ?? ""
      accepted = (try? c.decode(Bool.self, forKey: .accepted)) ?? true
      count = (try? c.decode(Int.self, forKey: .count)) ?? 1
      lastUsed = (try? c.decode(Date.self, forKey: .lastUsed)) ?? .now
    }

    var resolved: SubstitutionVerdict? {
      guard let required = Utensil(rawValue: required), let stand = Utensil(rawValue: stand)
      else { return nil }
      return SubstitutionVerdict(
        required: required, stand: stand, accepted: accepted, count: max(1, count),
        lastUsed: lastUsed)
    }
  }

  private static func load() -> [SubstitutionVerdict] {
    guard let data = FileStore.read(key: storeKey) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let rows = try? decoder.decode([Row].self, from: data) else { return [] }
    return rows.compactMap(\.resolved)
  }

  private func save() {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(verdicts.map(Row.init)) {
      FileStore.write(data, key: Self.storeKey)
    }
  }
}
