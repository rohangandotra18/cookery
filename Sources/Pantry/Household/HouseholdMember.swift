import Foundation

/// One person in the household and what they cannot eat.
///
/// Every stored property has a default and decoding is hand-written and
/// tolerant, for the same reason documented at length in `PantryItem`:
/// `HouseholdProfile` decodes through `try?` and falls back to an empty
/// profile, so one unreadable field would silently erase a household's
/// allergy list. An unknown allergen string (written by a newer build) is
/// dropped rather than failing the whole decode.
struct HouseholdMember: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  var name: String = ""
  var allergens: [Allergen] = []
  /// Diets this person follows, on top of any the whole household does.
  var diets: [Diet] = []

  init(id: UUID = UUID(), name: String = "", allergens: [Allergen] = [], diets: [Diet] = []) {
    self.id = id
    self.name = name
    self.allergens = allergens
    self.diets = diets
  }

  enum CodingKeys: String, CodingKey {
    case id, name, allergens, diets
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
    name = (try? container.decode(String.self, forKey: .name)) ?? ""
    // Decode as raw strings so a value this build does not know about is
    // skipped instead of throwing.
    let raw = (try? container.decode([String].self, forKey: .allergens)) ?? []
    allergens = raw.compactMap(Allergen.init(rawValue:))
    let rawDiets = (try? container.decode([String].self, forKey: .diets)) ?? []
    diets = rawDiets.compactMap(Diet.init(rawValue:))
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    try container.encode(allergens.map(\.rawValue), forKey: .allergens)
    try container.encode(diets.map(\.rawValue), forKey: .diets)
  }

  /// True for a seat the head count created that nobody has filled in.
  ///
  /// Worth a name of its own because a blank seat is not a person: it must not
  /// be offered as "who is holding this phone", must not switch on row
  /// attribution, and must not count as local data that blocks restoring a
  /// household from a backup.
  var isBlank: Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && allergens.isEmpty && diets.isEmpty
  }

  /// Name to show when the member was added without typing one.
  var displayName: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "Someone" : trimmed
  }
}
