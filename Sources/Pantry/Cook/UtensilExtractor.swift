import Foundation

/// A piece of equipment this recipe actually demands, and where it first
/// appears.
struct RequiredUtensil: Identifiable, Equatable, Sendable, Hashable {
  var utensil: Utensil
  /// Equipment that does the *same* job, not a degraded stand-in.
  ///
  /// Only populated for inferred needs. "Bake at 400°F" needs something
  /// oven-safe and genuinely does not care which; "use a sheet pan" does, and a
  /// roasting pan there is a substitution with a consequence, not an equal.
  var equivalents: [Utensil] = []
  /// Index into `RecipeDetail.steps` of the first step that needs it.
  /// `0` for needs derived from the ingredient measures rather than the method.
  var stepIndex: Int
  /// Short plain-English "why", shown under the equipment row.
  var reason: String
  /// True when nothing named it and we read it out of the cooking verbs.
  var isImplied: Bool = false

  var id: String { utensil.rawValue }

  /// Everything that satisfies this requirement outright.
  var acceptable: [Utensil] { [utensil] + equivalents }
}

/// Reads a recipe and works out what equipment it takes.
///
/// **Word-boundary matching only.** This codebase has been bitten by substring
/// matching more than once — "casserole" contains "sole", "graham" contains
/// "ham", "cauliflower" contains "flour" — and equipment prose is worse than
/// ingredient prose, not better: "pan-fry" is not a sheet pan, "potato gratin"
/// is not a grater, "brown sugar" is not browning, "a tin of tomatoes" is not a
/// cake tin, and "scale the fish" is not a kitchen scale.
///
/// Two mechanisms keep that honest:
///
/// 1. **Longest phrase wins.** Rules run specific-to-general and *consume* the
///    words they match, so "nonstick skillet" is claimed before plain
///    "skillet", "hand mixer" before "mixer", and "sheet pan" before "pan".
///    Without that, one phrase would raise three separate requirements.
/// 2. **Nothing generic is a keyword.** "brown", "tin", "scale" and "smooth" are
///    deliberately absent from the tables. A missed grater costs the user a
///    line in the brief; an invented stockpot costs their trust in all of it.
enum UtensilExtractor {

  // MARK: - Public

  static func required(from detail: RecipeDetail) -> [RequiredUtensil] {
    required(steps: detail.steps, ingredients: detail.ingredients)
  }

  /// Split out from `required(from:)` so tests can drive it with a bare list of
  /// steps rather than having to fabricate a whole `RecipeDetail`.
  static func required(steps: [String], ingredients: [RecipeIngredient] = []) -> [RequiredUtensil] {
    var found: [Utensil: RequiredUtensil] = [:]

    func note(_ candidate: RequiredUtensil) {
      guard let existing = found[candidate.utensil] else {
        found[candidate.utensil] = candidate
        return
      }
      // Keep the earliest sighting: the brief is ordered by when you need it.
      if candidate.stepIndex < existing.stepIndex {
        found[candidate.utensil] = candidate
      }
    }

    for (index, raw) in steps.enumerated() {
      var text = normalize(raw)
      // `normalize` space-pads its result, so a blank line comes back as two
      // spaces — emptiness has to be tested on the content.
      guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }

      // Pass 1 — equipment the method names outright.
      for rule in explicitRules {
        guard let hit = consume(&text, keywords: rule.keywords) else { continue }
        note(
          RequiredUtensil(
            utensil: rule.utensil,
            equivalents: rule.equivalents,
            stepIndex: index,
            reason: "Step \(index + 1) asks for \(hit)."
          ))
      }

      // Pass 2 — equipment the method assumes. Skipped when something the
      // recipe named already does that job, so "preheat the oven … pour into a
      // casserole dish" asks for one dish rather than two.
      for rule in impliedRules {
        guard let hit = consume(&text, keywords: rule.keywords) else { continue }
        let acceptable = Set([rule.utensil] + rule.equivalents)
        if found.keys.contains(where: { acceptable.contains($0) }) { continue }
        note(
          RequiredUtensil(
            utensil: rule.utensil,
            equivalents: rule.equivalents,
            stepIndex: index,
            reason: "\(rule.reason) (“\(hit)”, step \(index + 1))",
            isImplied: true
          ))
      }
    }

    // A knife implies something to cut on. Nobody writes "get out a board".
    if let knife = found[.chefsKnife], found[.cuttingBoard] == nil {
      note(
        RequiredUtensil(
          utensil: .cuttingBoard,
          stepIndex: knife.stepIndex,
          reason: "Something to cut on.",
          isImplied: true
        ))
    }

    // The measures are equipment requirements too: "1 1/2 cups" needs a cup,
    // "250 g" needs a scale. Step 0 — these belong to the mise en place.
    for measured in measuringNeeds(ingredients) where found[measured.0] == nil {
      note(
        RequiredUtensil(
          utensil: measured.0,
          stepIndex: 0,
          reason: measured.1,
          isImplied: true
        ))
    }

    // Late explicit sightings win over early inferred ones. "Preheat the oven"
    // in step 1 raises a generic oven vessel; "pour into a casserole dish" in
    // step 6 names the real one, and asking for both would be asking for two
    // dishes. The per-step check above cannot catch this because step 6 has not
    // been read yet when step 1 is processed.
    let explicit = Set(found.values.filter { !$0.isImplied }.map(\.utensil))
    for (utensil, requirement) in found where requirement.isImplied {
      let acceptable = Set(requirement.acceptable)
      if !acceptable.isDisjoint(with: explicit) { found[utensil] = nil }
    }

    return found.values.sorted { a, b in
      if a.stepIndex != b.stepIndex { return a.stepIndex < b.stepIndex }
      return a.utensil.rawValue < b.utensil.rawValue
    }
  }

  // MARK: - Text handling

  /// Lowercase, accent-folded, punctuation-flattened, space-padded.
  ///
  /// Folding first is load-bearing: "purée" would otherwise flatten to "pur e"
  /// and never match anything, and half the recipes that need a blender spell
  /// it with the accent.
  static func normalize(_ raw: String) -> String {
    let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    let flattened = folded.replacingOccurrences(
      of: "[^a-z0-9' ]+", with: " ", options: .regularExpression)
    let collapsed = flattened.replacingOccurrences(
      of: " +", with: " ", options: .regularExpression)
    var text = " " + collapsed.trimmingCharacters(in: .whitespaces) + " "
    // Idiom, not equipment. "Whisked away", "whisk them away" — the word is
    // there, the tool is not.
    for pattern in excludedPatterns {
      text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
    }
    return text
  }

  /// Phrases stripped before any keyword is tested, in the same spirit as
  /// `DietaryScreen.falseFriends`.
  private static let excludedPatterns: [String] = [
    " whisk(ed|s)?( (it|them|him|her|me|us|you|everything))? away ",
  ]

  /// True when `keyword` appears in already-normalized `text` as a whole word
  /// or whole phrase, with an optional plural.
  static func mentions(_ text: String, keyword: String) -> Bool {
    matchRange(text, keyword: keyword) != nil
  }

  private static func matchRange(_ text: String, keyword: String) -> Range<String.Index>? {
    let needle = keyword.trimmingCharacters(in: .whitespaces)
    guard !needle.isEmpty, !text.isEmpty else { return nil }
    let pattern = "(^| )" + NSRegularExpression.escapedPattern(for: needle) + "(s|es)?($| )"
    return text.range(of: pattern, options: .regularExpression)
  }

  /// Finds the first keyword present, blanks **every** occurrence of all of
  /// this rule's keywords out of `text`, and returns the one that matched.
  ///
  /// Blanking is what makes "longest phrase wins" work: once "sheet pan" has
  /// been claimed, the generic "pan" rule cannot see those two words any more.
  private static func consume(_ text: inout String, keywords: [String]) -> String? {
    var matched: String?
    for keyword in keywords {
      while let range = matchRange(text, keyword: keyword) {
        if matched == nil { matched = keyword }
        // Replace the matched span with spaces, keeping the separators either
        // side intact so neighbouring words stay word-bounded.
        text.replaceSubrange(range, with: String(repeating: " ", count: text[range].count))
      }
    }
    return matched
  }

  // MARK: - Rules

  private struct Rule {
    var utensil: Utensil
    var keywords: [String]
    var equivalents: [Utensil] = []
    var reason: String = ""
  }

  /// Ordered specific → general. Order is behaviour here, not tidiness.
  private static let explicitRules: [Rule] = [
    Rule(utensil: .nonstickSkillet, keywords: [
      "nonstick skillet", "non stick skillet", "nonstick pan", "non stick pan",
      "nonstick frying pan", "non stick frying pan",
    ]),
    Rule(utensil: .grillPan, keywords: ["grill pan", "griddle pan", "griddle"]),
    Rule(utensil: .wok, keywords: ["wok"]),
    Rule(utensil: .sheetPan, keywords: [
      "sheet pan", "baking sheet", "baking tray", "cookie sheet", "sheet tray", "oven tray",
    ]),
    Rule(utensil: .roastingPan, keywords: ["roasting pan", "roasting tin", "roasting dish"]),
    // Ahead of `casseroleDish` on purpose. "Longest phrase wins" has to hold
    // *between* rules as well as within one: the bare "casserole" below would
    // otherwise claim half of "casserole pot" and leave an orphaned "pot" for
    // the generic saucepan rule, so one vessel would come out as two.
    Rule(utensil: .dutchOven, keywords: ["dutch oven", "casserole pot"]),
    Rule(utensil: .casseroleDish, keywords: [
      "casserole dish", "baking dish", "ovenproof dish", "oven proof dish", "gratin dish",
      "casserole",
    ]),
    Rule(utensil: .cakeTin, keywords: [
      "cake tin", "cake pan", "springform", "loaf tin", "loaf pan", "muffin tin", "muffin tray",
      "pie dish", "tart tin", "flan tin",
    ]),
    Rule(utensil: .pressureCooker, keywords: ["pressure cooker", "instant pot", "pressure cook"]),
    Rule(utensil: .slowCooker, keywords: ["slow cooker", "crock pot", "crockpot", "slow cook"]),
    Rule(utensil: .riceCooker, keywords: ["rice cooker"]),
    Rule(utensil: .airFryer, keywords: ["air fryer", "air fry"]),
    Rule(utensil: .stockpot, keywords: ["stockpot", "stock pot", "large pot", "big pot"]),
    Rule(utensil: .saucepan, keywords: ["saucepan", "sauce pan", "small pot", "pot", "pan of water"]),
    Rule(utensil: .skillet, keywords: [
      "skillet", "frying pan", "fry pan", "saute pan", "sautee pan", "frypan",
    ]),
    Rule(utensil: .immersionBlender, keywords: [
      "immersion blender", "stick blender", "hand blender",
    ]),
    Rule(utensil: .foodProcessor, keywords: ["food processor", "processor"]),
    Rule(utensil: .handMixer, keywords: [
      "hand mixer", "electric whisk", "electric beater", "electric mixer",
    ]),
    Rule(utensil: .standMixer, keywords: ["stand mixer", "mixer"]),
    Rule(utensil: .blender, keywords: ["blender", "blend", "blended", "blending", "liquidise", "liquidize"]),
    Rule(utensil: .kettle, keywords: ["kettle"]),
    Rule(utensil: .steamerBasket, keywords: [
      "steamer basket", "bamboo steamer", "steamer", "steam", "steamed", "steaming",
    ]),
    Rule(utensil: .colander, keywords: ["colander", "drain", "drained", "draining"]),
    Rule(utensil: .sieve, keywords: [
      "fine mesh sieve", "sieve", "sieved", "sift", "sifted", "sifting", "strainer", "strain",
      "strained", "straining",
    ]),
    Rule(utensil: .mandoline, keywords: ["mandoline"]),
    Rule(utensil: .boxGrater, keywords: [
      "box grater", "grater", "grate", "grated", "grating", "zest", "zested",
    ]),
    Rule(utensil: .mortarAndPestle, keywords: ["mortar and pestle", "mortar", "pestle"]),
    Rule(utensil: .rollingPin, keywords: ["rolling pin", "roll out", "rolled out"]),
    Rule(utensil: .thermometer, keywords: [
      "thermometer", "internal temperature", "instant read",
    ]),
    Rule(utensil: .scale, keywords: ["kitchen scale", "weigh", "weighed", "weighing"]),
    Rule(utensil: .tongs, keywords: ["tongs"]),
    Rule(utensil: .whisk, keywords: [
      "whisk", "whisked", "whisking", "beat", "beaten", "whip", "whipped", "whipping",
    ]),
    Rule(utensil: .woodenSpoon, keywords: [
      "wooden spoon", "stir", "stirred", "stirring", "stir fry",
    ]),
    Rule(utensil: .mixingBowl, keywords: ["mixing bowl", "large bowl", "bowl"]),
    Rule(utensil: .cuttingBoard, keywords: ["cutting board", "chopping board"]),
    Rule(utensil: .chefsKnife, keywords: [
      "knife", "chop", "chopped", "chopping", "dice", "diced", "mince", "minced", "slice",
      "sliced", "julienne", "carve", "peel", "peeled", "peeling", "finely cut",
    ]),
  ]

  /// Inferred from what the cooking verbs physically require. Every one of
  /// these is skipped when the recipe already named something that does the job.
  private static let impliedRules: [Rule] = [
    Rule(
      utensil: .sheetPan,
      keywords: [
        "bake", "baked", "baking", "roast", "roasted", "roasting", "oven", "preheat",
        "gas mark", "broil", "broiled", "grill", "grilled",
      ],
      equivalents: [.roastingPan, .casseroleDish, .dutchOven, .cakeTin],
      reason: "Oven work needs something oven-safe to put it in"),
    Rule(
      utensil: .saucepan,
      keywords: [
        "boil", "boiled", "boiling", "simmer", "simmered", "simmering", "poach", "poached",
        "braise", "braised", "blanch", "blanched", "parboil",
      ],
      equivalents: [.stockpot, .dutchOven, .heavyLiddedPot],
      reason: "Boiling and simmering need a pot"),
    Rule(
      utensil: .skillet,
      // No bare "pan" here. "Pour the batter into the prepared pan" is a cake
      // tin, "turn out of the pan" is not equipment at all, and the cooking
      // verbs already cover "pan-fry" — which is the only reading of the word
      // that ever wanted a skillet.
      keywords: ["fry", "fried", "frying", "saute", "sauteed", "sear", "seared", "searing"],
      equivalents: [.nonstickSkillet, .wok, .grillPan],
      reason: "Frying and searing need a pan"),
    Rule(
      utensil: .blender,
      keywords: ["puree", "pureed", "pureeing", "blitz", "blitzed"],
      equivalents: [.foodProcessor, .immersionBlender],
      reason: "Puréeing needs a blender or a processor"),
  ]

  /// Equipment the measures imply, independent of the method.
  private static func measuringNeeds(_ ingredients: [RecipeIngredient]) -> [(Utensil, String)] {
    var needs: [(Utensil, String)] = []
    var sawCups = false
    var sawSpoons = false
    var sawWeight = false
    for ingredient in ingredients {
      let unit = (IngredientMeasure.parse(ingredient.measure).unit ?? "").lowercased()
      switch unit {
      case "cup", "cups":
        sawCups = true
      case "tsp", "teaspoon", "teaspoons", "tbsp", "tbs", "tablespoon", "tablespoons":
        sawSpoons = true
      case "g", "gram", "grams", "kg", "kilo", "kilos", "oz", "ounce", "ounces",
        "lb", "lbs", "pound", "pounds":
        sawWeight = true
      default:
        continue
      }
    }
    if sawCups { needs.append((.measuringCups, "The amounts are in cups.")) }
    if sawSpoons { needs.append((.measuringSpoons, "The amounts are in spoons.")) }
    if sawWeight { needs.append((.scale, "The amounts are by weight.")) }
    return needs
  }
}
