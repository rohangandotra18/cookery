import Foundation

/// The product photo a row was *given* — nothing guessed.
///
/// This used to invent a TheMealDB ingredient URL from any grocery name and
/// hand it to `AsyncImage`. TheMealDB stocks a few hundred generic ingredients,
/// so the guess 404'd for almost every real pantry row, and the pantry filled
/// with grey glyphs that looked like broken images rather than items without a
/// picture.
///
/// Resolving a name to a photo is now the Worker's job (`GET /image`), which
/// checks that the file exists before saying so and falls through to Open Food
/// Facts when it does not. On the phone that lands in `ProductImageStore`. What
/// is left here is the one case that needs no lookup at all: a barcode hit that
/// already carried its own front-of-pack image.
enum PantryProductImage {
  /// The catalog photo when the lookup supplied one, otherwise nil — a nil that
  /// `ProductImageStore` fills in from the Worker.
  static func urlString(for name: String, preferred: String? = nil) -> String? {
    guard let preferred = preferred?.trimmingCharacters(in: .whitespacesAndNewlines),
      !preferred.isEmpty
    else { return nil }
    return preferred
  }

  static func url(for name: String, preferred: URL? = nil) -> URL? {
    preferred
  }

  /// Title-cases a grocery name, stripping prep and size qualifiers so "fresh
  /// spinach" and "Spinach" read as the same product.
  ///
  /// Kept for display, not for URL building: the same folding the Worker does
  /// before it looks a name up, so the phone and the server agree on what two
  /// spellings of one item are.
  static func displayIngredientName(from raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let qualifiers = [
      "fresh ", "dried ", "chopped ", "sliced ", "diced ", "minced ",
      "ground ", "cooked ", "frozen ", "canned ", "crushed ", "grated ",
      "shredded ", "peeled ", "organic ", "large ", "small ", "medium ",
    ]
    // Repeated until a full pass strips nothing, matching `PantryStore.normalize`:
    // one pass is order-dependent, so "organic fresh spinach" kept its "fresh".
    var stripped = true
    while stripped {
      stripped = false
      for q in qualifiers where value.hasPrefix(q) {
        value = String(value.dropFirst(q.count))
        stripped = true
      }
    }
    value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return "" }
    return
      value
      .split(separator: " ")
      .map { part in
        let word = String(part)
        guard let first = word.first else { return word }
        return String(first).uppercased() + word.dropFirst()
      }
      .joined(separator: " ")
  }
}
