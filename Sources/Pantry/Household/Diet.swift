import Foundation

/// Dietary preferences the household follows. Unlike `Allergen`, a diet
/// conflict is a preference, not a safety issue: conflicting recipes stay
/// visible with a badge so the cook can adapt or override them.
enum Diet: String, Codable, CaseIterable, Sendable {
  case vegetarian
  case vegan
  case pescatarian
  case glutenFree
  case dairyFree
  case halal
  case kosher

  var title: String {
    switch self {
    case .vegetarian: "Vegetarian"
    case .vegan: "Vegan"
    case .pescatarian: "Pescatarian"
    case .glutenFree: "Gluten-free"
    case .dairyFree: "Dairy-free"
    case .halal: "Halal"
    case .kosher: "Kosher"
    }
  }

  /// One-line explanation shown under the toggle during setup.
  var blurb: String {
    switch self {
    case .vegetarian: "No meat or fish"
    case .vegan: "No animal products at all"
    case .pescatarian: "Fish yes, other meat no"
    case .glutenFree: "No wheat, barley or rye"
    case .dairyFree: "No milk, cheese or butter"
    case .halal: "No pork or alcohol"
    case .kosher: "No pork or shellfish; no meat with dairy"
    }
  }

  /// Ingredient words that conflict with this diet.
  var excludedKeywords: [String] {
    switch self {
    case .vegetarian:
      Self.meatWords + Self.seafoodWords
    case .vegan:
      Self.meatWords + Self.seafoodWords + Allergen.dairy.keywords + Allergen.eggs.keywords
        + ["honey", "gelatin", "lard", "suet"]
    case .pescatarian:
      Self.meatWords
    case .glutenFree:
      Allergen.gluten.keywords
    case .dairyFree:
      Allergen.dairy.keywords
    case .halal:
      ["pork", "bacon", "ham", "lard", "gelatin", "prosciutto", "pancetta",
       "chorizo", "salami", "wine", "beer", "rum", "brandy", "whisky",
       "whiskey", "vodka", "sherry", "liqueur"]
    case .kosher:
      ["pork", "bacon", "ham", "lard", "prosciutto", "pancetta", "chorizo",
       "salami"] + Allergen.shellfish.keywords
    }
  }

  // Shared vocabularies. Kept here rather than duplicated per case so
  // vegetarian, vegan and pescatarian cannot drift apart.
  private static let meatWords = [
    "chicken", "beef", "pork", "lamb", "mutton", "veal", "bacon", "ham",
    "sausage", "salami", "chorizo", "prosciutto", "pancetta", "turkey",
    "duck", "goose", "venison", "rabbit", "mince", "steak", "brisket",
    "meat", "gelatin", "lard", "suet", "stock cube", "chicken stock",
    "beef stock", "poultry", "liver", "kidney",
  ]

  private static let seafoodWords = Allergen.fish.keywords + Allergen.shellfish.keywords
}
