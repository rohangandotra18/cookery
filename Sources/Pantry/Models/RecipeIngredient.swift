import Foundation

/// One line of a recipe's ingredient list: "Chicken breast", "2 cups".
///
/// `id` is generated rather than stored. It exists so `ForEach` has something
/// stable to key on within one render, and two lines of the same ingredient in
/// one recipe ("flour, for the dough" / "flour, for dusting") are legitimately
/// different rows — so a name-derived id would collapse them. It is deliberately
/// left out of the coding keys: a decoded recipe gets fresh ids, which is
/// correct because nothing persists a reference to one.
struct RecipeIngredient: Identifiable, Codable, Hashable, Sendable {
  let id: UUID
  let name: String
  let measure: String

  init(name: String, measure: String) {
    self.id = UUID()
    self.name = name
    self.measure = measure
  }

  enum CodingKeys: String, CodingKey { case name, measure }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = UUID()
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    measure = (try? c.decode(String.self, forKey: .measure)) ?? ""
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(name, forKey: .name)
    try c.encode(measure, forKey: .measure)
  }
}
