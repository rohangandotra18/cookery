import Foundation

/// Supermarket sections, in the rough order you'd walk a store. The grocery
/// list groups ingredients under these so the week's shop reads as "produce,
/// then meat, then dairy…" instead of one long jumble. Classification is a
/// coarse keyword match — it orders a shopping list, it isn't a taxonomy.
enum GroceryAisle: String, CaseIterable, Identifiable, Sendable {
  case produce
  case meatSeafood
  case dairyEggs
  case bakery
  case pantry
  case frozen
  case spices
  case beverages
  case other

  var id: String { rawValue }

  var title: String {
    switch self {
    case .produce: "Produce"
    case .meatSeafood: "Meat & Seafood"
    case .dairyEggs: "Dairy & Eggs"
    case .bakery: "Bakery"
    case .pantry: "Pantry"
    case .frozen: "Frozen"
    case .spices: "Spices & Seasoning"
    case .beverages: "Beverages"
    case .other: "Other"
    }
  }

  /// Reverse lookup from a stored `PantryItem.categoryIcon`, so an aisle
  /// the user picked in the edit sheet survives display grouping.
  static func from(icon: String) -> GroceryAisle? {
    allCases.first { $0.icon == icon }
  }

  var icon: String {
    switch self {
    case .produce: "carrot.fill"
    case .meatSeafood: "fish.fill"
    case .dairyEggs: "refrigerator.fill"
    case .bakery: "birthday.cake.fill"
    case .pantry: "cabinet.fill"
    case .frozen: "snowflake"
    case .spices: "leaf.fill"
    case .beverages: "cup.and.saucer.fill"
    case .other: "bag.fill"
    }
  }

  /// Classification runs a few hundred `contains` over ~330 keywords, and it
  /// used to run from inside `body` — once per row per render, plus inside
  /// the aisle sort's comparator. The same names come back every frame, so
  /// the answer is remembered. `NSCache` because callers span actors: it is
  /// thread-safe and sheds entries under memory pressure on its own.
  // `nonisolated(unsafe)` is truthful here: NSCache is documented
  // thread-safe; it is only invisible to Sendable checking.
  private nonisolated(unsafe) static let classifyCache: NSCache<NSString, NSString> = {
    let cache = NSCache<NSString, NSString>()
    cache.countLimit = 2048
    return cache
  }()

  /// Best-effort aisle for an ingredient name. Order matters: a few specific
  /// sections (spices, dairy, bakery, drinks) and prepared pantry goods
  /// ("…sauce", "…oil", canned, dry) are checked before the broad meat and
  /// produce buckets, so "fish sauce" and "chicken stock" land in Pantry while
  /// "chicken breast" and "tomato" don't.
  static func classify(_ rawName: String) -> GroceryAisle {
    let name = rawName.lowercased()
    let key = name as NSString
    if let hit = classifyCache.object(forKey: key),
      let cached = GroceryAisle(rawValue: hit as String)
    {
      return cached
    }
    let result = classifySlow(name)
    classifyCache.setObject(result.rawValue as NSString, forKey: key)
    return result
  }

  private static func classifySlow(_ name: String) -> GroceryAisle {
    func has(_ words: [String]) -> Bool {
      words.contains { word in
        guard name.contains(word) else { return false }
        // A keyword that is a substring of an unrelated food is a false friend,
        // and there were four of them rather than the one this used to handle.
        // Dairy is checked before the pantry and produce lists, so "butter" in
        // "peanut butter" and "butternut squash", "milk" in "coconut milk" and
        // "cream" in "cream of tartar" all shelved as dairy — and the
        // "peanut butter" and "coconut milk" entries in `pantryWords`, written
        // precisely to catch them, were unreachable.
        guard let impostors = falseFriends[word] else { return true }
        var stripped = name
        for impostor in impostors { stripped = stripped.replacing(impostor, with: " ") }
        return stripped.contains(word)
      }
    }

    if has(spiceWords) { return .spices }
    if has(["frozen", "ice cream"]) { return .frozen }
    if has(dairyWords) { return .dairyEggs }
    if has(bakeryWords) { return .bakery }
    if has(beverageWords) { return .beverages }
    if has(pantryWords) { return .pantry }
    if has(meatWords) { return .meatSeafood }
    if has(produceWords) { return .produce }
    return .other
  }

  // MARK: - Keyword lists

  /// Words that are substrings of foods from a different aisle.
  ///
  /// Stripped before the containment test rather than reordered around,
  /// because reordering is the wrong fix: putting `pantryWords` ahead of
  /// `dairyWords` would drag "cheese sauce" and "chocolate milk" out of Dairy
  /// on the broad "sauce" and "chocolate" entries. Same shape as the
  /// word-boundary problem `DietaryScreen` solves for allergens, and for the
  /// same reason — "butternut" is not butter in either place.
  private static let falseFriends: [String: [String]] = [
    "butter": ["butternut", "butterfly", "peanut butter", "almond butter", "cashew butter"],
    "milk": ["coconut milk", "milk thistle"],
    "cream": ["cream of tartar", "ice cream soda"],
    "egg": ["eggplant"],
    // Spices are checked before produce, so "garlic cloves" shelved as a
    // spice — and spices carry no shelf-life default, so fresh garlic lost
    // its expiry tracking entirely. "ground cloves" still lands in Spices.
    "clove": ["garlic clove", "clove of garlic", "cloves of garlic"],
    // Bakery is checked before the pantry list, so "breadcrumb" shelved with
    // the loaves; beverages likewise turned "red wine vinegar" and "rice wine"
    // into drinks.
    "bread": ["breadcrumb", "bread flour", "bread soda"],
    "roll": ["rolled oats"],
    "wine": ["wine vinegar", "rice wine", "cooking wine"],
    "soda": ["baking soda", "bread soda", "soda bread"],
    // "nut" in the pantry list is what caught butternut squash after the dairy
    // rule stopped doing so — a false friend can hide behind another one.
    "nut": ["butternut", "doughnut", "donut", "nutmeg"],
  ]

  private static let spiceWords = [
    "cumin", "paprika", "turmeric", "cinnamon", "oregano", "thyme", "rosemary",
    "bay leaf", "chili powder", "chilli powder", "curry powder", "masala",
    "garam", "seasoning", "nutmeg", "cardamom", "clove", "saffron", "cayenne",
    "coriander seed", "fennel seed", "mustard seed", "peppercorn", "allspice",
    "spice", "vanilla extract",
    // Dried forms of things that are produce when fresh. Checked before the
    // produce list, so "ground ginger" shelves as a spice while plain
    // "ginger" still shelves as produce.
    "ground ginger", "ground cinnamon", "ground cumin", "ground coriander",
    "ground turmeric", "ground nutmeg", "ground clove", "ground cardamom",
    "dried oregano", "dried thyme", "dried basil", "dried parsley",
    "dried rosemary", "dried mint", "dried dill", "chilli flake", "chili flake",
    "black pepper", "white pepper", "red pepper flake", "onion powder",
    "garlic powder", "ginger powder", "star anise", "juniper",
  ]

  private static let dairyWords = [
    "milk", "cheese", "butter", "cream", "yogurt", "yoghurt", "egg",
    "parmesan", "parmigiano", "mozzarella", "feta", "ghee", "paneer",
    "mascarpone", "ricotta", "cheddar",
  ]

  private static let bakeryWords = [
    "bread", "baguette", "bun", "roll", "tortilla", "pita", "naan", "bagel",
    "croissant", "pastry", "brioche", "ciabatta", "wrap",
  ]

  private static let beverageWords = [
    // Specific tea forms, not a bare "tea": the substring "tea" lives inside
    // "steak" (s-TEA-k), which mis-shelved every steak ingredient as a drink.
    "wine", "beer", "juice", "coffee", "green tea", "black tea", "herbal tea", "iced tea",
    "tea bag", "chai", "cola", "soda", "sparkling water", "lemonade",
    // "stock cube" removed — the broader "stock" in pantryWords already routes
    // bouillon/stock to Pantry; keeping it here shelved cubes under Beverages.
  ]

  private static let pantryWords = [
    "flour", "sugar", "rice", "pasta", "noodle", "spaghetti", "oil", "vinegar",
    "sauce", "paste", "puree", "passata", "stock", "broth", "canned", "tinned",
    "tin of", "lentil", "chickpea", "bean", "oats", "honey", "syrup", "soy",
    "mustard", "ketchup", "mayonnaise", "mayo", "coconut milk", "breadcrumb",
    "baking powder", "baking soda", "yeast", "cornstarch", "cornflour", "stock",
    "raisin", "couscous", "quinoa", "tomato puree", "tomato paste", "jam",
    "peanut butter", "nut", "seed", "cereal", "cracker", "chocolate", "cocoa",
    // Not dairy, despite the word. Now that the false-friend strip stops
    // `dairyWords` claiming it, it needs a home of its own or it falls all the
    // way through to `.other`.
    "cream of tartar", "gelatin", "cornmeal", "polenta", "tahini", "miso",
  ]

  private static let meatWords = [
    "chicken", "beef", "pork", "lamb", "bacon", "sausage", "turkey", "mince",
    "steak", "fish", "salmon", "tuna", "cod", "prawn", "shrimp", "anchovy",
    "ham", "chorizo", "duck", "veal", "mutton", "fillet", "thigh", "breast",
    "haddock", "mackerel", "crab", "lobster", "squid",
  ]

  private static let produceWords = [
    "tomato", "onion", "garlic", "potato", "carrot", "pepper", "lettuce",
    "spinach", "kale", "broccoli", "cucumber", "lemon", "lime", "apple",
    "banana", "berry", "avocado", "mushroom", "celery", "ginger", "parsley",
    "cilantro", "coriander", "basil", "mint", "scallion", "spring onion",
    "leek", "cabbage", "courgette", "zucchini", "aubergine", "eggplant",
    "orange", "mango", "chilli", "chili", "chile", "corn", "pea", "cauliflower",
    "shallot", "herb", "salad", "squash", "pumpkin", "beet", "radish",
    "asparagus", "green bean",
  ]
}
