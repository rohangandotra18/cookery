import Foundation

/// A recipe as it appears in a list: id, name, and a photo if the source had one.
struct RecipeSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
  let id: String
  let name: String
  let thumbnailURL: URL?

  init(id: String, name: String, thumbnailURL: URL?) {
    self.id = id
    self.name = name
    self.thumbnailURL = thumbnailURL
  }

  enum CodingKeys: String, CodingKey {
    case id = "idMeal"
    case name = "strMeal"
    case thumbnailURL = "strMealThumb"
  }

  /// Hand-written, and the reason is worth stating: `strMealThumb` is `""` for
  /// every recipe that has no photo, which is most of the corpus — only
  /// TheMealDB's 590 rows carry one.
  ///
  /// The synthesized decoder routes an *optional* `URL` through
  /// `decodeIfPresent`, which returns nil only for a missing key or JSON null.
  /// `""` is neither: it is decoded as a `URL`, `URL(string: "")` is nil, and
  /// `URL.init(from:)` throws `dataCorrupted`. One thrown element fails the
  /// whole array, so a single photo-less recipe emptied an entire category or
  /// ingredient listing — and since the Worker returns 300 rows of which
  /// hundreds have no photo, that was every listing, every time. `Cook` ranked
  /// an empty candidate set and showed nothing.
  ///
  /// So the field is read as a string and turned into a URL leniently: no
  /// photo is a fact about the recipe, not a corrupt response.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    let raw = (try? c.decodeIfPresent(String.self, forKey: .thumbnailURL)) ?? nil
    thumbnailURL = raw.flatMap { $0.isEmpty ? nil : URL(string: $0) }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(thumbnailURL?.absoluteString ?? "", forKey: .thumbnailURL)
  }
}
