import Foundation

/// The nine allergens the app screens for. These are the US "big 9" plus
/// sesame, which covers the labelling requirements most users will expect.
///
/// `keywords` is the matching vocabulary, not a taxonomy. It is deliberately
/// generous on the ingredient side — a recipe that says "double cream" must
/// trip `.dairy` — and matching is word-boundary aware (see `DietaryScreen`)
/// so "butter" does not fire on "butternut squash".
enum Allergen: String, Codable, CaseIterable, Sendable {
  case peanuts
  case treeNuts
  case dairy
  case eggs
  case gluten
  case soy
  case fish
  case shellfish
  case sesame

  var title: String {
    switch self {
    case .peanuts: "Peanuts"
    case .treeNuts: "Tree nuts"
    case .dairy: "Dairy"
    case .eggs: "Eggs"
    case .gluten: "Gluten"
    case .soy: "Soy"
    case .fish: "Fish"
    case .shellfish: "Shellfish"
    case .sesame: "Sesame"
    }
  }

  var icon: String {
    switch self {
    case .peanuts, .treeNuts: "circle.grid.2x2.fill"
    case .dairy: "drop.fill"
    case .eggs: "oval.fill"
    case .gluten: "birthday.cake.fill"
    case .soy: "leaf.fill"
    case .fish: "fish.fill"
    case .shellfish: "water.waves"
    case .sesame: "circle.hexagongrid.fill"
    }
  }

  /// Ingredient words that indicate this allergen is present.
  var keywords: [String] {
    switch self {
    case .peanuts:
      ["peanut", "peanuts", "peanut butter", "groundnut", "groundnuts",
       "peanut oil", "arachis oil"]
    case .treeNuts:
      ["almond", "almonds", "walnut", "walnuts", "pecan", "pecans",
       "cashew", "cashews", "pistachio", "pistachios", "hazelnut", "hazelnuts",
       "macadamia", "brazil nut", "brazil nuts", "pine nut", "pine nuts",
       "chestnut", "chestnuts", "praline", "marzipan", "nutella",
       "almond milk", "almond flour", "almond extract"]
    case .dairy:
      ["milk", "cream", "butter", "cheese", "yogurt", "yoghurt", "ghee",
       "buttermilk", "custard", "curd", "whey", "casein", "parmesan",
       "cheddar", "mozzarella", "feta", "ricotta", "mascarpone", "paneer",
       "creme fraiche", "sour cream", "double cream", "single cream",
       "heavy cream", "condensed milk", "evaporated milk", "ice cream"]
    case .eggs:
      ["egg", "eggs", "egg yolk", "egg yolks", "egg white", "egg whites",
       "yolk", "yolks", "mayonnaise", "meringue", "albumen", "custard"]
    case .gluten:
      ["flour", "wheat", "bread", "breadcrumb", "breadcrumbs", "pasta",
       "spaghetti", "macaroni", "noodle", "noodles", "barley", "rye",
       "semolina", "couscous", "cracker", "crackers", "biscuit", "biscuits",
       "pastry", "puff pastry", "filo", "phyllo", "seitan", "bulgur",
       "farina", "malt", "orzo", "penne", "lasagna", "lasagne"]
    case .soy:
      ["soy", "soya", "soy sauce", "soya sauce", "tofu", "tempeh", "edamame",
       "miso", "tamari", "soybean", "soybeans", "soy milk", "textured vegetable protein"]
    case .fish:
      ["fish", "salmon", "tuna", "cod", "haddock", "anchovy", "anchovies",
       "sardine", "sardines", "mackerel", "trout", "herring", "bass", "sole",
       "halibut", "snapper", "tilapia", "eel", "caviar", "roe",
       "fish sauce", "worcestershire sauce", "kipper", "whitebait", "plaice"]
    case .shellfish:
      ["shrimp", "prawn", "prawns", "crab", "lobster", "crayfish", "crawfish",
       "oyster", "oysters", "clam", "clams", "mussel", "mussels", "scallop",
       "scallops", "squid", "calamari", "octopus", "shellfish", "langoustine"]
    case .sesame:
      ["sesame", "sesame seed", "sesame seeds", "sesame oil", "tahini",
       "hummus", "halva", "za'atar", "benne"]
    }
  }
}
