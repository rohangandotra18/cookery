import Foundation

/// One ingredient amount after scaling, with its metric equivalent.
struct ScaledMeasure: Equatable, Sendable {
  /// The amount as a cook would write it, already scaled.
  /// Pretty fractions: "1½ cups", not "1.5 cups".
  var display: String
  /// The ingredient name, with any count written into it already scaled:
  /// "2 eggs" at twice the portions is "4 eggs". Unchanged when the name
  /// carries no count, which is nearly always.
  ///
  /// It is stored here so it cannot drift from the figures beside it.
  /// `scaledMeasure` reads a count out of the name when the measure column is
  /// empty, so a screen drawing the raw name next to this metric showed
  /// "2 eggs … about 200 g" — the name saying two and the weight saying four.
  var name: String = ""
  /// The same amount in metric, when it can be worked out.
  /// "360 ml" for liquids, "180 g" for solids, "about 300 g" for counts.
  var metric: String?
  var grams: Double?
  var milliliters: Double?
  /// True when the metric figure came from a density or a typical item
  /// weight rather than from the recipe.
  var isApproximate: Bool
  /// Whether the amount is a weight or a volume.
  ///
  /// Recorded when the metric figure is worked out, so re-spelling it in
  /// another system is a formatting job rather than a second guess at whether
  /// this food measures by the cup or by the scale. `nil` when there was no
  /// figure to work out at all.
  var kind: Kind? = nil

  enum Kind: Equatable, Sendable {
    case weight
    case volume
  }
}

// MARK: - Numbers as cooks write them

/// Reading and writing the numbers that appear in recipe text.
///
/// Scraped recipes are not written in ASCII decimal. "1½ cups", "2-3 tbsp",
/// "half an onion" and "one large onion" are all ordinary lines, and the old
/// parser — `Double(token)` with a "n/d" special case — read none of them.
/// Every line it could not read was a line the portion stepper left alone,
/// which is what "when I change the portions everything does not change"
/// actually was.
enum NumberText {
  /// The vulgar fractions that turn up in scraped recipes. Written out
  /// because `Character.wholeNumberValue` does not know them and
  /// `unicodeScalars.properties.numericValue` gives 0.5 for "½" but nothing
  /// for the mixed "1½" we also have to read.
  static let vulgarFractions: [Character: Double] = [
    "½": 0.5, "⅓": 1.0 / 3.0, "⅔": 2.0 / 3.0, "¼": 0.25, "¾": 0.75,
    "⅕": 0.2, "⅖": 0.4, "⅗": 0.6, "⅘": 0.8, "⅙": 1.0 / 6.0, "⅚": 5.0 / 6.0,
    "⅛": 0.125, "⅜": 0.375, "⅝": 0.625, "⅞": 0.875, "⅐": 1.0 / 7.0,
    "⅑": 1.0 / 9.0, "⅒": 0.1,
  ]

  /// Numbers written as words. "a" and "an" are here too, but a caller has to
  /// ask for them separately — see `impliedWords`.
  static let words: [String: Double] = [
    "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
    "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11,
    "twelve": 12, "dozen": 12, "couple": 2, "half": 0.5, "quarter": 0.25,
    "third": 1.0 / 3.0,
  ]

  /// Words that name an amount without writing one down. The distinction
  /// matters: "a pinch" says nothing about how much, so nothing may be
  /// deducted from the pantry for it and the legacy `scaled` must hand the
  /// text back untouched.
  static let impliedWords: Set<String> = ["a", "an"]

  /// Words that sit between the number and the unit and carry no amount:
  /// "half **an** onion", "2 **large** onions", "1 **heaped** tbsp".
  static let skippableWords: Set<String> = [
    "a", "an", "the", "of", "or", "very", "plus",
    "large", "small", "medium", "big", "extra", "jumbo", "baby",
    "fresh", "freshly", "dried", "frozen", "canned", "tinned", "raw", "cooked",
    "ripe", "whole", "halved", "quartered", "chopped", "sliced", "diced",
    "minced", "grated", "shredded", "crushed", "peeled", "trimmed", "rinsed",
    "drained", "beaten", "melted", "softened", "ground", "finely", "roughly",
    "thinly", "coarsely", "lightly", "heaped", "heaping", "rounded", "level",
    "generous", "scant", "good", "packed", "firmly", "loosely", "organic",
    "red", "green", "white", "black", "yellow", "brown", "golden", "purple",
  ]

  /// The value written at the start of `token`, and how many characters it
  /// took. Reads "2", "2.5", "3/4", "½" and the closed-up mixed "1½", and
  /// stops cleanly at the first character that is none of those — so "200g"
  /// gives back 200 and leaves "g" for the unit.
  static func numericPrefix(_ token: Substring) -> (value: Double, length: Int)? {
    var digits = ""
    var index = token.startIndex
    var sawDot = false
    while index < token.endIndex {
      let c = token[index]
      if c.isNumber, c.isASCII {
        digits.append(c)
      } else if c == ".", !sawDot, !digits.isEmpty,
        token.index(after: index) < token.endIndex,
        token[token.index(after: index)].isNumber
      {
        sawDot = true
        digits.append(c)
      } else {
        break
      }
      index = token.index(after: index)
    }
    // "1e400" is not an amount anyone cooks with, but it is in the corpus and
    // `Double` reads it as an infinity, which `amountText` prints as a dash
    // rather than trapping on. Reading only the "1" would quietly turn an
    // absurd measure into a plausible one.
    if !digits.isEmpty, index < token.endIndex, token[index] == "e" || token[index] == "E" {
      var probe = token.index(after: index)
      var exponent = ""
      if probe < token.endIndex, token[probe] == "+" || token[probe] == "-" {
        exponent.append(token[probe])
        probe = token.index(after: probe)
      }
      var sawDigit = false
      while probe < token.endIndex, token[probe].isNumber, token[probe].isASCII {
        exponent.append(token[probe])
        probe = token.index(after: probe)
        sawDigit = true
      }
      if sawDigit {
        digits += "e" + exponent
        index = probe
      }
    }
    let whole = digits.isEmpty ? nil : Double(digits)

    // A vulgar fraction, on its own ("½ cup") or glued to a whole ("1½ cups").
    if index < token.endIndex, let part = vulgarFractions[token[index]] {
      let length = token.distance(from: token.startIndex, to: index) + 1
      return ((whole ?? 0) + part, length)
    }
    // "3/4", and the denominator of a written mixed number's second token.
    if let whole, index < token.endIndex, token[index] == "/" {
      var denominator = ""
      var after = token.index(after: index)
      while after < token.endIndex, token[after].isNumber, token[after].isASCII {
        denominator.append(token[after])
        after = token.index(after: after)
      }
      if let d = Double(denominator), d != 0 {
        return (whole / d, token.distance(from: token.startIndex, to: after))
      }
    }
    guard let whole else { return nil }
    return (whole, digits.count)
  }

  /// The whole token as a number, or nil when any of it is left over.
  static func value(of token: Substring) -> Double? {
    guard let parsed = numericPrefix(token), parsed.length == token.count else { return nil }
    return parsed.value
  }

  /// An amount spelled the way a cook writes it: "1½", not "1.5"; "3", not
  /// "3.0"; "0.7" when no simple fraction is close enough to be honest.
  ///
  /// Halves, thirds, quarters and eighths are the fractions a kitchen has a
  /// name for, and they are the whole list — no measuring set has a sixth, so
  /// "1⅙ cups" is an instruction nobody can follow, and 1.2 is what scaling a
  /// five-serving recipe to six gives you. Anything further from one of these
  /// than `tolerance` prints as a decimal instead, because "⅝ tsp" for 0.7 is
  /// a worse lie than "0.7 tsp".
  static func pretty(_ value: Double, tolerance: Double = 0.04) -> String {
    guard value.isFinite else { return "—" }
    // Negative amounts are nonsense in a recipe and there is no pretty
    // spelling for one; hand it to the formatter that cannot trap.
    guard value > 0 else { return IngredientMeasure.amountText(value) }
    let slack = tolerance * value
    if abs(value - value.rounded()) <= slack, value.rounded() > 0 {
      return IngredientMeasure.amountText(value.rounded(), decimals: 0)
    }
    // Above twenty of anything, an eighth is below what a cook measures or
    // cares about: "465½ g" is noise where "466 g" is an amount.
    guard value < 20 else { return IngredientMeasure.amountText(value.rounded(), decimals: 0) }

    let whole = value.rounded(.down)
    let fraction = value - whole
    var best: (text: String, error: Double)?
    for denominator in [2, 3, 4, 8] {
      for numerator in 1..<denominator {
        let candidate = Double(numerator) / Double(denominator)
        let error = abs(fraction - candidate)
        guard error <= slack, best == nil || error < best!.error else { continue }
        guard let spelled = glyph(numerator: numerator, denominator: denominator) else { continue }
        let wholeText = whole > 0 ? IngredientMeasure.amountText(whole, decimals: 0) : ""
        best = (wholeText + spelled, error)
      }
    }
    if let best { return best.text }
    return IngredientMeasure.amountText(value)
  }

  /// The single character for a fraction, once it is in lowest terms.
  private static func glyph(numerator: Int, denominator: Int) -> String? {
    let divisor = greatestCommonDivisor(numerator, denominator)
    let n = numerator / divisor
    let d = denominator / divisor
    switch (n, d) {
    case (1, 2): return "½"
    case (1, 3): return "⅓"
    case (2, 3): return "⅔"
    case (1, 4): return "¼"
    case (3, 4): return "¾"
    case (1, 6): return "⅙"
    case (5, 6): return "⅚"
    case (1, 8): return "⅛"
    case (3, 8): return "⅜"
    case (5, 8): return "⅝"
    case (7, 8): return "⅞"
    default: return nil
    }
  }

  private static func greatestCommonDivisor(_ a: Int, _ b: Int) -> Int {
    var (x, y) = (abs(a), abs(b))
    while y != 0 { (x, y) = (y, x % y) }
    return max(1, x)
  }
}

// MARK: - Plurals

/// Singular and plural of the nouns that appear in measures.
///
/// `IngredientName.depluralize` is the app's one depluralizer and stays that;
/// this adds the direction it does not go in, plus the handful of irregulars
/// its "-s" rule gets wrong ("leaves" is not "leave", "boxes" is not "boxe").
enum Plural {
  private static let irregularSingulars: [String: String] = [
    "leaves": "leaf", "halves": "half", "loaves": "loaf", "knives": "knife",
    "boxes": "box", "dashes": "dash", "glasses": "glass", "dishes": "dish",
    "potatoes": "potato", "tomatoes": "tomato", "mangoes": "mango",
    "feet": "foot", "teeth": "tooth", "cloves": "clove",
  ]

  private static let irregularPlurals: [String: String] = [
    "leaf": "leaves", "half": "halves", "loaf": "loaves", "knife": "knives",
    "potato": "potatoes", "tomato": "tomatoes", "mango": "mangoes",
  ]

  static func singular(_ word: String) -> String {
    let w = word.lowercased()
    if let irregular = irregularSingulars[w] { return irregular }
    if w.count > 4, w.hasSuffix("es"),
      w.hasSuffix("ches") || w.hasSuffix("shes") || w.hasSuffix("sses") || w.hasSuffix("xes")
    {
      return String(w.dropLast(2))
    }
    return IngredientName.depluralize(w)
  }

  static func plural(_ word: String) -> String {
    let one = singular(word)
    if let irregular = irregularPlurals[one] { return irregular }
    if one.hasSuffix("s") || one.hasSuffix("x") || one.hasSuffix("z")
      || one.hasSuffix("ch") || one.hasSuffix("sh")
    {
      return one + "es"
    }
    if one.count > 2, one.hasSuffix("y"), let beforeY = one.dropLast().last,
      !"aeiou".contains(beforeY)
    {
      return String(one.dropLast()) + "ies"
    }
    return one + "s"
  }

  /// The spelling of `word` that agrees with `amount`, in the case the recipe
  /// wrote it in. Abbreviations are left alone — "2 g", never "2 gs".
  ///
  /// Part of a thing takes the singular the same way one whole thing does:
  /// a cook writes "½ cup" and "½ an onion", never "½ cups".
  static func agreeing(_ word: String, with amount: Double) -> String {
    guard !MeasureUnits.isAbbreviation(word) else { return word }
    let wanted = amount > 0 && amount <= 1 ? singular(word) : plural(word)
    guard let first = word.first, first.isUppercase, let head = wanted.first else { return wanted }
    return String(head).uppercased() + wanted.dropFirst()
  }
}

// MARK: - Units

/// What a unit of measure is worth, and which kind of thing it measures.
enum MeasureUnits {
  /// Millilitres in one of this unit. Definitional, so exact — 240 ml to the
  /// cup is the figure the rest of this app has always used.
  static func milliliters(per unit: String) -> Double? {
    switch Plural.singular(cleaned(unit)) {
    case "ml", "millilitre", "milliliter", "cc": return 1
    case "cl", "centilitre", "centiliter": return 10
    case "dl", "decilitre", "deciliter": return 100
    case "l", "liter", "litre": return 1000
    case "tsp", "teaspoon", "teaspoonful": return 5
    case "tbsp", "tbs", "tblsp", "tablespoon", "tablespoonful": return 15
    case "cup", "cupful": return 240
    case "fl oz", "floz", "fluid ounce": return 29.5735
    case "pint", "pt": return 473
    case "quart", "qt": return 946
    case "gallon", "gal": return 3785
    default: return nil
    }
  }

  /// Grams in one of this unit, for the units that name a weight outright.
  static func grams(per unit: String) -> Double? {
    switch Plural.singular(cleaned(unit)) {
    case "g", "gram", "gramme": return 1
    case "mg", "milligram": return 0.001
    case "kg", "kilo", "kilogram", "kilogramme": return 1000
    case "oz", "ounce": return 28.3495
    case "lb", "pound": return 453.592
    default: return nil
    }
  }

  /// Amounts that name a gesture rather than a quantity. Every figure here is
  /// a convention, not a measurement, so anything built on one is marked
  /// approximate.
  ///
  /// "to taste" is deliberately absent: it says the cook decides, and putting
  /// a number on it would be inventing one.
  static func vague(_ unit: String) -> (grams: Double?, milliliters: Double?)? {
    switch Plural.singular(cleaned(unit)) {
    case "pinch": return (0.4, nil)
    case "smidgen", "smidge": return (0.2, nil)
    case "handful": return (30, nil)
    case "knob": return (15, nil)
    case "dash": return (nil, 0.6)
    case "drop": return (nil, 0.05)
    case "splash", "glug": return (nil, 15)
    case "drizzle": return (nil, 5)
    default: return nil
    }
  }

  /// True for a unit whose spelling never takes an "s".
  static func isAbbreviation(_ unit: String) -> Bool {
    [
      "g", "mg", "kg", "ml", "cl", "dl", "l", "oz", "lb", "lbs", "fl oz", "floz",
      "tsp", "tbsp", "tbs", "tblsp", "pt", "qt", "gal", "cc", "cm", "mm", "in",
    ].contains(cleaned(unit))
  }

  /// A word that can follow a number and make it a food quantity. This is the
  /// whitelist `StepTextScaler` scales against, so it must not creep: every
  /// word added here is a number in the method text that starts moving.
  static func isUnitWord(_ word: String) -> Bool {
    let one = Plural.singular(cleaned(word))
    if milliliters(per: one) != nil || grams(per: one) != nil || vague(one) != nil { return true }
    return countPieces.contains(one)
  }

  /// Nouns that count out a portion of something: "3 cloves", "2 slices",
  /// "1 can". They scale like any other quantity, but what one weighs depends
  /// on the food, so `TypicalWeight` decides that and not this.
  static let countPieces: Set<String> = [
    "clove", "slice", "sprig", "stick", "stalk", "rib", "can", "tin", "jar",
    "bottle", "packet", "pack", "sachet", "bunch", "head", "bulb", "leaf",
    "rasher", "fillet", "breast", "thigh", "drumstick", "wing", "sheet",
    "cube", "strip", "wedge", "chunk", "piece", "punnet", "tub", "block",
    "bar", "ball", "scoop", "glass", "loaf", "roll", "square", "round",
  ]

  /// Lower-cased, trimmed, and with the full stop off "tbsp." — the shape
  /// every table in this file is keyed by.
  static func cleaned(_ unit: String) -> String {
    var value = unit.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    while let last = value.last, last == "." || last == "," { value.removeLast() }
    return value
  }
}

// MARK: - What one of a thing weighs

/// Typical weights for the things recipes count rather than measure.
///
/// Every figure is an average of what a supermarket sells, so everything
/// built on one is marked approximate and worded "about". A cook who wants
/// the exact figure has a scale; a cook who wants to know whether to buy one
/// onion or three does not.
enum TypicalWeight {
  /// What one whole `name` weighs.
  static func grams(ofOne name: String) -> Double? {
    lookup(name, in: wholeItems)
  }

  /// What one `piece` of `name` weighs: a clove of garlic, a slice of bread,
  /// a stick of butter. The food decides — a stick of butter is 113 g and a
  /// stick of celery is 40 g, and reading the piece word alone gets one of
  /// them badly wrong.
  static func grams(ofOne piece: String, of name: String) -> Double? {
    let key = Plural.singular(MeasureUnits.cleaned(piece))
    guard let entry = pieces[key] else { return nil }
    if let byName = lookup(name, in: entry.byIngredient) { return byName }
    return entry.otherwise
  }

  /// The name itself first, then the longest key that matches loosely.
  ///
  /// The exact hit has to come first, and the reason is the whole table: the
  /// loose matcher counts one name's words being a subset of another's as a
  /// match, so "egg" matches the key "egg white" as readily as the key "egg",
  /// and longest-wins then weighs an egg at 33 g. Whole-name equality is
  /// never ambiguous. Longest-wins is still right for what is left of it —
  /// "free range chicken breast" must find "chicken breast" and not
  /// "chicken", which is a whole bird.
  private static func lookup(_ name: String, in table: [String: Double]) -> Double? {
    let normalized = PantryStore.normalize(name)
    guard !normalized.isEmpty else { return nil }
    if let exact = table[normalized] { return exact }
    var best: (length: Int, grams: Double)?
    for (key, grams) in table where DensityTable.keyMatches(name: normalized, key: key) {
      if best == nil || key.count > best!.length { best = (key.count, grams) }
    }
    return best?.grams
  }

  private struct Piece {
    var byIngredient: [String: Double]
    var otherwise: Double?
  }

  private static let pieces: [String: Piece] = [
    "clove": Piece(byIngredient: ["garlic": 5], otherwise: 5),
    "bulb": Piece(byIngredient: ["garlic": 60, "fennel": 250], otherwise: 60),
    "slice": Piece(
      byIngredient: [
        "bread": 35, "sourdough": 40, "toast": 35, "cheese": 20, "bacon": 30,
        "ham": 20, "prosciutto": 15, "salami": 5, "lemon": 10, "lime": 8,
        "orange": 15, "tomato": 15, "onion": 12, "cake": 80, "pizza": 100,
        "ginger": 3, "pineapple": 80,
      ], otherwise: 25),
    "stick": Piece(
      byIngredient: [
        "butter": 113, "celery": 40, "cinnamon": 2, "lemongrass": 15,
        "rhubarb": 60, "bread": 30,
      ], otherwise: 40),
    "stalk": Piece(
      byIngredient: ["celery": 40, "lemongrass": 15, "rhubarb": 60, "broccoli": 150],
      otherwise: 40),
    "rib": Piece(byIngredient: ["celery": 40], otherwise: 40),
    "can": Piece(
      byIngredient: [
        "tomato": 400, "chopped tomato": 400, "coconut milk": 400, "bean": 400,
        "chickpea": 400, "lentil": 400, "tuna": 145, "anchovy": 50,
        "sardine": 120, "condensed milk": 397, "evaporated milk": 410,
        "sweetcorn": 340, "soup": 400, "beer": 440,
      ], otherwise: 400),
    "tin": Piece(
      byIngredient: [
        "tomato": 400, "coconut milk": 400, "bean": 400, "chickpea": 400,
        "tuna": 145, "anchovy": 50, "sardine": 120,
      ], otherwise: 400),
    "jar": Piece(byIngredient: ["passata": 500, "pesto": 190, "honey": 340], otherwise: 340),
    "bottle": Piece(byIngredient: ["wine": 750, "beer": 330, "water": 500], otherwise: 500),
    "packet": Piece(
      byIngredient: ["yeast": 7, "gelatine": 10, "gelatin": 10, "noodle": 250],
      otherwise: nil),
    "pack": Piece(byIngredient: ["yeast": 7, "bacon": 200, "butter": 250], otherwise: nil),
    "sachet": Piece(byIngredient: ["yeast": 7, "gelatine": 10, "gelatin": 10], otherwise: 7),
    "bunch": Piece(
      byIngredient: [
        "parsley": 30, "coriander": 30, "cilantro": 30, "basil": 30, "dill": 25,
        "mint": 25, "thyme": 20, "spring onion": 100, "scallion": 100,
        "asparagus": 350, "kale": 200, "chard": 300, "grape": 500, "banana": 700,
        "carrot": 400, "radish": 150,
      ], otherwise: 60),
    "head": Piece(
      byIngredient: [
        "garlic": 60, "lettuce": 400, "broccoli": 500, "cauliflower": 800,
        "cabbage": 900, "fennel": 250, "celery": 500,
      ], otherwise: 300),
    "leaf": Piece(
      byIngredient: [
        "bay": 0.2, "basil": 0.5, "mint": 0.3, "curry": 0.2, "sage": 0.3,
        "lasagne": 15, "lasagna": 15, "cabbage": 30, "lettuce": 10,
      ], otherwise: 0.5),
    "sprig": Piece(
      byIngredient: ["rosemary": 3, "thyme": 1, "parsley": 2, "mint": 2, "dill": 1],
      otherwise: 2),
    "rasher": Piece(byIngredient: ["bacon": 30], otherwise: 30),
    "fillet": Piece(
      byIngredient: [
        "chicken": 175, "salmon": 150, "cod": 150, "haddock": 150, "sea bass": 120,
        "tuna": 150, "anchovy": 4, "beef": 200, "pork": 150,
      ], otherwise: 150),
    "breast": Piece(byIngredient: ["chicken": 175, "duck": 200, "turkey": 400], otherwise: 175),
    "thigh": Piece(byIngredient: ["chicken": 90, "turkey": 150], otherwise: 90),
    "drumstick": Piece(byIngredient: ["chicken": 90], otherwise: 90),
    "wing": Piece(byIngredient: ["chicken": 90], otherwise: 90),
    "sheet": Piece(
      byIngredient: [
        "gelatine": 2, "gelatin": 2, "filo": 15, "phyllo": 15, "puff pastry": 100,
        "pastry": 100, "lasagne": 15, "lasagna": 15, "nori": 3,
      ], otherwise: 20),
    "cube": Piece(
      byIngredient: ["stock": 10, "bouillon": 10, "sugar": 4, "ice": 25, "butter": 10],
      otherwise: 10),
    "strip": Piece(byIngredient: ["bacon": 30, "pepper": 15, "zest": 1], otherwise: 20),
    "wedge": Piece(
      byIngredient: ["lemon": 15, "lime": 10, "orange": 20, "cheese": 40], otherwise: 25),
    "chunk": Piece(byIngredient: ["ginger": 15, "cheese": 40], otherwise: 30),
    "piece": Piece(byIngredient: ["ginger": 15, "chicken": 100], otherwise: nil),
    "punnet": Piece(
      byIngredient: ["strawberry": 400, "raspberry": 150, "blueberry": 150, "tomato": 250],
      otherwise: 250),
    "tub": Piece(
      byIngredient: ["yogurt": 500, "yoghurt": 500, "cream cheese": 200, "ice cream": 500],
      otherwise: 400),
    "block": Piece(
      byIngredient: ["butter": 250, "cheese": 200, "tofu": 300, "chocolate": 100],
      otherwise: 250),
    "bar": Piece(byIngredient: ["chocolate": 100, "butter": 250], otherwise: 100),
    "ball": Piece(byIngredient: ["mozzarella": 125, "dough": 250], otherwise: 125),
    "scoop": Piece(byIngredient: ["ice cream": 60, "protein": 30, "flour": 100], otherwise: 60),
    "glass": Piece(byIngredient: ["wine": 175, "water": 200, "milk": 200], otherwise: 200),
    "loaf": Piece(byIngredient: ["bread": 800], otherwise: 800),
    "roll": Piece(byIngredient: ["bread": 60, "pastry": 320], otherwise: 60),
    "square": Piece(byIngredient: ["chocolate": 10, "butter": 10], otherwise: 10),
    "round": Piece(byIngredient: ["bread": 35, "cheese": 200], otherwise: 60),
  ]

  /// What one of the thing itself weighs, when the recipe counts it out with
  /// no piece word at all: "2 eggs", "1 onion", "3 carrots".
  private static let wholeItems: [String: Double] = [
    "egg": 50, "egg white": 33, "egg yolk": 17, "quail egg": 9, "duck egg": 70,
    "onion": 150, "red onion": 150, "white onion": 150, "spring onion": 15,
    "scallion": 15, "shallot": 40, "leek": 90, "garlic": 60,
    "carrot": 60, "potato": 170, "sweet potato": 200, "parsnip": 100,
    "turnip": 120, "swede": 700, "beetroot": 100, "radish": 10, "celeriac": 700,
    "tomato": 120, "cherry tomato": 17, "plum tomato": 60, "cucumber": 300,
    "bell pepper": 150, "pepper": 150, "chilli": 15, "chili": 15,
    "jalapeno": 14, "courgette": 200, "zucchini": 200, "aubergine": 250,
    "eggplant": 250, "mushroom": 20, "celery": 500, "fennel": 250,
    "broccoli": 500, "cauliflower": 800, "cabbage": 900, "lettuce": 400,
    "butternut squash": 1000, "corn on the cob": 100, "sweetcorn": 100,
    "avocado": 200, "lemon": 100, "lime": 65, "orange": 130, "grapefruit": 250,
    "apple": 180, "banana": 120, "pear": 180, "peach": 150, "nectarine": 140,
    "plum": 65, "apricot": 35, "mango": 200, "kiwi": 75, "fig": 50,
    "date": 8, "olive": 4, "strawberry": 12, "pineapple": 900, "melon": 1000,
    "chicken breast": 175, "chicken thigh": 90, "chicken drumstick": 90,
    "chicken wing": 90, "chicken": 1500, "duck": 2000, "turkey": 5000,
    "sausage": 60, "bacon": 30, "pork chop": 150, "lamb chop": 100,
    "steak": 225, "burger": 150, "meatball": 30,
    "prawn": 10, "shrimp": 10, "scallop": 15, "anchovy": 4, "oyster": 25,
    "mussel": 8, "crab": 700, "lobster": 600,
    "bread": 800, "bread roll": 60, "bagel": 90, "tortilla": 45, "pita": 60,
    "croissant": 60, "biscuit": 15, "cookie": 15, "cracker": 5,
    "marshmallow": 7, "walnut": 5, "almond": 1.2, "hazelnut": 1,
    "stock cube": 10, "bay leaf": 0.2, "vanilla pod": 3, "cinnamon stick": 2,
    "tortilla wrap": 60, "poppadom": 12, "naan": 90, "baguette": 250,
  ]
}

// MARK: - The engine

/// Turns an amount into a metric figure a cook can act on.
///
/// The old conversion was `IngredientMeasure.toGrams` and it answered nil for
/// most of a recipe: anything counted rather than measured ("2 eggs", "3
/// cloves garlic"), anything vague ("a pinch"), and it had no notion of
/// millilitres at all — a cup of water came back as grams, which is the wrong
/// answer to the question a cook is asking about a liquid.
enum MeasureConversion {
  /// Grams in one unit of `name`, for the units that name a volume or a
  /// weight outright. Nothing counted and nothing vague — see the note on
  /// `IngredientMeasure.toGrams` for why that boundary has to stay where it
  /// is.
  ///
  /// The multiplication order is `amount * perUnit * density` and must stay
  /// that way: `PantryStore.deduction` subtracts the result from a stored
  /// quantity and the tests compare the difference exactly, so reassociating
  /// the floating point changes answers by a few ulps and fails them.
  static func definiteGrams(name: String, unit: String, amount: Double) -> Double? {
    if let perUnit = grams(per: unit) { return amount * perUnit }
    if let perUnit = MeasureUnits.milliliters(per: unit) {
      return amount * perUnit * DensityTable.gramsPerMilliliter(for: name)
    }
    if let vague = MeasureUnits.vague(unit) {
      if let grams = vague.grams { return amount * grams }
      if let ml = vague.milliliters {
        return amount * ml * DensityTable.gramsPerMilliliter(for: name)
      }
    }
    return nil
  }

  /// `MeasureUnits.grams(per:)`, minus the units a pantry row can be counted
  /// in. `PantryStore.unitFamily` asks whether a unit has a weight to decide
  /// whether "2 cans" and "1 can" are the same kind of thing; answering yes
  /// for a container word would break that merge, so container words never
  /// get a weight here even though `TypicalWeight` knows one.
  private static func grams(per unit: String) -> Double? {
    let one = Plural.singular(MeasureUnits.cleaned(unit))
    guard !MeasureUnits.countPieces.contains(one) else { return nil }
    return MeasureUnits.grams(per: one)
  }

  /// One answer per name for `measuresAsVolume`.
  // NSCache is documented thread-safe; `nonisolated(unsafe)` only acknowledges
  // that Sendable checking cannot see it.
  private nonisolated(unsafe) static let volumeCache: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 4096
    return cache
  }()

  /// Whether a volume of this food should be shown as volume.
  ///
  /// A cook wants "360 ml" for water and "180 g" for flour, and the food
  /// decides that, not the unit. `DensityTable` is the one place that knows
  /// which foods this app has ever been told about: it answers 1.0 both for
  /// water-like things and for a food it has never heard of, and both of
  /// those want millilitres — the first because that is the honest answer,
  /// the second because inventing a weight from a made-up density is not.
  ///
  /// The density is passed in rather than looked up again: the one caller has
  /// just worked it out, and `gramsPerMilliliter` is forty key matches deep.
  ///
  /// Cached on the name for the same reason `DensityTable` is: the fifty keys
  /// in `isNamedLiquid` are fifty `ingredientMatches`, and this is called per
  /// ingredient from inside a SwiftUI `body`.
  static func measuresAsVolume(_ name: String, density: Double) -> Bool {
    if density == 1.0 { return true }
    let key = name as NSString
    if let hit = volumeCache.object(forKey: key) { return hit.boolValue }
    let answer = isNamedLiquid(name)
    volumeCache.setObject(NSNumber(value: answer), forKey: key)
    return answer
  }

  private static func isNamedLiquid(_ name: String) -> Bool {
    let normalized = PantryStore.normalize(name)
    // Nearly every liquid names itself — "milk", "chicken stock", "olive oil"
    // — so its own words are tried against the set before the fifty keys are
    // walked one at a time. A run of whole words is exactly what the walk's
    // boundary test looks for, so this only ever answers early, never
    // differently.
    let words = normalized.split(separator: " ")
    for start in words.indices {
      var run = String(words[start])
      if liquids.contains(run) { return true }
      for next in words.index(after: start)..<words.endIndex {
        run += " " + words[next]
        if liquids.contains(run) { return true }
      }
    }
    return liquids.contains { DensityTable.keyMatches(name: normalized, key: $0) }
  }

  private static let liquids: Set<String> = [
    "water", "milk", "buttermilk", "cream", "double cream", "single cream",
    "heavy cream", "whipping cream", "coconut milk", "almond milk", "oat milk",
    "soy milk", "stock", "broth", "juice", "lemon juice", "lime juice",
    "orange juice", "oil", "olive oil", "vegetable oil", "sunflower oil",
    "sesame oil", "wine", "red wine", "white wine", "beer", "cider", "vinegar",
    "soy sauce", "fish sauce", "worcestershire sauce", "hot sauce", "passata",
    "coffee", "espresso", "tea", "rum", "brandy", "whisky", "whiskey", "vodka",
    "sherry", "port", "vermouth", "mirin", "sake", "cordial", "squash",
  ]

  /// The metric figure for one amount, and how much to trust it.
  ///
  /// `unit` is whatever word followed the number — a real unit, a piece word,
  /// or nothing at all when the recipe simply counted the thing.
  static func metric(name: String, amount: Double, unit: String?) -> ScaledMeasure? {
    guard amount.isFinite, amount > 0 else { return nil }
    let unitWord = MeasureUnits.cleaned(unit ?? "")

    if !unitWord.isEmpty {
      if let perUnit = MeasureUnits.grams(per: unitWord),
        !MeasureUnits.countPieces.contains(Plural.singular(unitWord))
      {
        let grams = amount * perUnit
        return ScaledMeasure(
          display: "", metric: gramsText(grams, approximate: false), grams: grams,
          milliliters: nil, isApproximate: false, kind: .weight)
      }
      if let perUnit = MeasureUnits.milliliters(per: unitWord) {
        let ml = amount * perUnit
        let density = DensityTable.gramsPerMilliliter(for: name)
        if measuresAsVolume(name, density: density) {
          return ScaledMeasure(
            display: "", metric: millilitersText(ml, approximate: false), grams: ml * density,
            milliliters: ml, isApproximate: false, kind: .volume)
        }
        // A density is a rule of thumb about how tightly a thing packs into a
        // cup, so the gram figure it produces is approximate even though the
        // millilitres it started from were not.
        let grams = amount * perUnit * density
        return ScaledMeasure(
          display: "", metric: gramsText(grams, approximate: true), grams: grams,
          milliliters: ml, isApproximate: true, kind: .weight)
      }
      if let vague = MeasureUnits.vague(unitWord) {
        if let perUnit = vague.milliliters {
          let ml = amount * perUnit
          return ScaledMeasure(
            display: "", metric: millilitersText(ml, approximate: true), grams: nil,
            milliliters: ml, isApproximate: true, kind: .volume)
        }
        if let perUnit = vague.grams {
          let grams = amount * perUnit
          return ScaledMeasure(
            display: "", metric: gramsText(grams, approximate: true), grams: grams,
            milliliters: nil, isApproximate: true, kind: .weight)
        }
      }
      if let perPiece = TypicalWeight.grams(ofOne: unitWord, of: name) {
        let grams = amount * perPiece
        return ScaledMeasure(
          display: "", metric: gramsText(grams, approximate: true), grams: grams,
          milliliters: nil, isApproximate: true, kind: .weight)
      }
      // The unit word was the food itself: "2 onions", "3 eggs".
      if let perItem = TypicalWeight.grams(ofOne: unitWord) ?? TypicalWeight.grams(ofOne: name) {
        let grams = amount * perItem
        return ScaledMeasure(
          display: "", metric: gramsText(grams, approximate: true), grams: grams,
          milliliters: nil, isApproximate: true, kind: .weight)
      }
      return nil
    }

    // No unit at all. The recipe counted the food itself.
    guard let perItem = TypicalWeight.grams(ofOne: name) else { return nil }
    let grams = amount * perItem
    return ScaledMeasure(
      display: "", metric: gramsText(grams, approximate: true), grams: grams,
      milliliters: nil, isApproximate: true, kind: .weight)
  }

  /// Grams, rounded to what a kitchen scale can actually show and a cook
  /// actually needs: tenths below 10 g, whole grams to 100 g, 5 g steps above
  /// that, kilos past 1 kg. Never "0 g" — an amount too small to round to is
  /// no figure at all, and saying nothing beats saying nothing weighs it.
  static func gramsText(_ grams: Double, approximate: Bool) -> String? {
    guard grams.isFinite, grams > 0 else { return nil }
    let prefix = approximate ? "about " : ""
    if grams >= 1000 {
      let kilos = (grams / 1000 * 10).rounded() / 10
      return prefix + IngredientMeasure.amountText(kilos) + " kg"
    }
    if grams >= 100 {
      return prefix + IngredientMeasure.amountText((grams / 5).rounded() * 5, decimals: 0) + " g"
    }
    if grams >= 10 {
      return prefix + IngredientMeasure.amountText(grams.rounded(), decimals: 0) + " g"
    }
    let tenths = (grams * 10).rounded() / 10
    if tenths >= 0.1 { return prefix + IngredientMeasure.amountText(tenths) + " g" }
    let hundredths = (grams * 100).rounded() / 100
    guard hundredths > 0 else { return nil }
    return prefix + IngredientMeasure.amountText(hundredths, decimals: 2) + " g"
  }

  /// Millilitres, whole above 1 ml and litres past a litre.
  static func millilitersText(_ ml: Double, approximate: Bool) -> String? {
    guard ml.isFinite, ml > 0 else { return nil }
    let prefix = approximate ? "about " : ""
    if ml >= 1000 {
      let litres = (ml / 1000 * 10).rounded() / 10
      return prefix + IngredientMeasure.amountText(litres) + " L"
    }
    if ml >= 1 { return prefix + IngredientMeasure.amountText(ml.rounded(), decimals: 0) + " ml" }
    let tenths = (ml * 10).rounded() / 10
    guard tenths >= 0.1 else { return nil }
    return prefix + IngredientMeasure.amountText(tenths) + " ml"
  }

  // MARK: - Imperial

  /// Ounces per gram and the rest, in one place so the two directions cannot
  /// drift. These are the same figures `MeasureUnits` reads on the way in.
  static let gramsPerOunce = 28.3495
  static let gramsPerPound = 453.592
  static let millilitersPerCup = 240.0
  static let millilitersPerTablespoon = 14.7868
  static let millilitersPerTeaspoon = 4.92892
  static let millilitersPerFluidOunce = 29.5735

  /// The amount snapped to something a kitchen can actually measure.
  ///
  /// Imperial measuring is done in eighths: cup sets run 1/8 through 1, and a
  /// scale marked in ounces is read to the quarter. Converting from metric
  /// lands on figures like 1.0417 cups, which `NumberText.pretty` correctly
  /// refuses to call one cup — its tolerance is proportional and 1.0417 misses
  /// by a hair — and then prints as "1.0 cups". A cook does not own a 1.0417
  /// measure, so the figure is snapped first and spelled after.
  ///
  /// Only for the imperial spellings. The metric figures are read off a scale
  /// and stay exact.
  static func kitchenEighths(_ value: Double) -> Double {
    guard value.isFinite, value > 0 else { return value }
    // Above ten of anything an eighth is below what anyone measures.
    guard value < 10 else { return value.rounded() }
    return (value * 8).rounded() / 8
  }

  /// Ounces, and pounds once there are enough of them.
  ///
  /// Amounts go through `NumberText.pretty` rather than `amountText`, because
  /// a kitchen scale marked in ounces is read in halves and quarters — "1½ lb"
  /// is how a cook writes it and "1.5 lb" is not.
  static func ouncesText(_ grams: Double, approximate: Bool) -> String? {
    guard grams.isFinite, grams > 0 else { return nil }
    let prefix = approximate ? "about " : ""
    let ounces = grams / gramsPerOunce
    // A pound is where ounces stop being the readable unit. Below a quarter
    // ounce there is no useful imperial figure at all — that is a pinch, and
    // "0.05 oz" is worse than saying nothing.
    if ounces >= 16 {
      let pounds = kitchenEighths(ounces / 16)
      return prefix + NumberText.pretty(pounds) + " lb"
    }
    guard ounces >= 0.25 else { return nil }
    return prefix + NumberText.pretty(kitchenEighths(ounces)) + " oz"
  }

  /// Cups, spoons and fluid ounces, whichever the amount is actually read in.
  ///
  /// The ladder is how a recipe is written rather than how the arithmetic
  /// falls out: under a tablespoon a cook measures in teaspoons, under a
  /// quarter cup in tablespoons, and above that in cups. Fluid ounces only
  /// appear past a quart, where a cup count stops being countable.
  static func cupsText(_ ml: Double, approximate: Bool) -> String? {
    guard ml.isFinite, ml > 0 else { return nil }
    let prefix = approximate ? "about " : ""
    if ml >= millilitersPerCup * 4 {
      let quarts = kitchenEighths(ml / (millilitersPerCup * 4))
      return prefix + NumberText.pretty(quarts) + (quarts == 1 ? " quart" : " quarts")
    }
    if ml >= millilitersPerCup / 4 {
      // Snapped before the plural is chosen, or 250 ml comes out as "1.0417
      // cups" — printed as "1.0 cups", and plural for a single cup.
      let cups = kitchenEighths(ml / millilitersPerCup)
      return prefix + NumberText.pretty(cups) + (cups == 1 ? " cup" : " cups")
    }
    if ml >= millilitersPerTablespoon {
      return prefix + NumberText.pretty(kitchenEighths(ml / millilitersPerTablespoon)) + " tbsp"
    }
    let spoons = kitchenEighths(ml / millilitersPerTeaspoon)
    guard spoons >= 0.25 else { return nil }
    return prefix + NumberText.pretty(spoons) + " tsp"
  }

  /// The same amount, spelled in whichever system the user asked for.
  ///
  /// Returns nil when there is nothing honest to say — no figure was worked
  /// out, or the amount is too small to have an imperial spelling. A nil here
  /// means the screen shows the recipe's own words and nothing else, which is
  /// the right answer for "a pinch".
  static func text(for measure: ScaledMeasure, system: MeasureSystem) -> String? {
    switch system {
    case .asWritten, .metric:
      return measure.metric
    case .imperial:
      // Volume stays volume and weight stays weight. Deciding again here
      // would let a cup of flour come back as ounces on one screen and cups
      // on another, from the same figure.
      if measure.kind == .volume, let ml = measure.milliliters {
        return cupsText(ml, approximate: measure.isApproximate)
      }
      if let grams = measure.grams {
        return ouncesText(grams, approximate: measure.isApproximate)
      }
      if let ml = measure.milliliters {
        return cupsText(ml, approximate: measure.isApproximate)
      }
      return nil
    }
  }
}
