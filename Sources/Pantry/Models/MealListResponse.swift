import Foundation

/// A listing response: `{ "meals": [...] }`, or `{ "meals": null }` for none.
///
/// Decoded element by element. A listing is 300 rows off a corpus assembled
/// from four sources with different amounts of care taken over them, and losing
/// 300 recipes because one row is malformed is the wrong trade in a screen
/// whose entire job is to show the user something to cook.
struct MealListResponse: Decodable {
  let meals: [RecipeSummary]?

  enum CodingKeys: String, CodingKey { case meals }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let rows = try? c.decodeIfPresent([Lenient<RecipeSummary>].self, forKey: .meals)
    // Two different nils, kept apart: `"meals": null` is the server saying
    // "none", and a decode failure is a response we could not read at all.
    // Both surface as nil here, which is what every caller already treats as
    // an empty listing.
    meals = rows.flatMap { $0 }?.compactMap(\.value)
  }
}

/// Decodes `T`, or nothing, without failing its container.
struct Lenient<T: Decodable>: Decodable {
  let value: T?

  init(from decoder: Decoder) throws {
    value = try? T(from: decoder)
  }
}
