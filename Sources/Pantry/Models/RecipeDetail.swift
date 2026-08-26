import Foundation

/// A whole recipe: what it is, what goes in it, and how to make it.
///
/// `Codable` on purpose. Recipes the user favourites or puts on the plan are
/// written to disk by `SavedRecipeStore` so they open instantly and keep
/// working in a kitchen with no signal, and `RecipeCache` persists the rest
/// between launches. Both need the whole detail, not a reference to one.
struct RecipeDetail: Identifiable, Hashable, Codable, Sendable {
  static func == (lhs: RecipeDetail, rhs: RecipeDetail) -> Bool { lhs.id == rhs.id }
  func hash(into hasher: inout Hasher) { hasher.combine(id) }
  let id: String
  let name: String
  let category: String
  let area: String
  let instructions: String
  let thumbnailURL: URL?
  let youtubeURL: URL?
  let tags: [String]
  let ingredients: [RecipeIngredient]
  /// How many the recipe says it feeds. Nil when the source did not say.
  ///
  /// Optional, and the two fields below it are new, so every recipe already
  /// written to disk by `SavedRecipeStore` and `RecipeCache` is missing these
  /// keys. An optional decodes through `decodeIfPresent`, so a missing key is
  /// nil rather than a thrown error — which is what keeps a user's saved
  /// recipes readable across the update instead of silently emptying.
  let servings: Int?
  /// How long the recipe says it takes. Nil when the source did not say.
  let minutes: Int?

  init(
    id: String,
    name: String,
    category: String,
    area: String,
    instructions: String,
    thumbnailURL: URL?,
    youtubeURL: URL?,
    tags: [String],
    ingredients: [RecipeIngredient],
    servings: Int? = nil,
    minutes: Int? = nil
  ) {
    self.id = id
    self.name = name
    self.category = category
    self.area = area
    self.instructions = instructions
    self.thumbnailURL = thumbnailURL
    self.youtubeURL = youtubeURL
    self.tags = tags
    self.ingredients = ingredients
    self.servings = servings
    self.minutes = minutes
  }

  /// The servings figure to scale from.
  ///
  /// Every screen used to divide by a hardcoded four. Shared-in recipes carry
  /// a real yield and most of the corpus rows do too, so a recipe written for
  /// two was scaled as though it fed four and the cook got half of what they
  /// asked for. Four stays as the fallback, because a recipe that says
  /// nothing has to be assumed to feed somebody.
  ///
  /// Clamped: the yield comes out of scraped text and a recipe claiming to
  /// serve zero would divide by nothing at all.
  var baseServings: Double {
    guard let servings, servings > 0 else { return CookPlan.assumedServings }
    return Double(min(100, servings))
  }

  /// Instruction prose split into steps.
  ///
  /// Numbered blank-line-separated prose is the corpus norm, but the Gutenberg
  /// and Wikibooks books run whole methods together as one paragraph. Splitting
  /// on line breaks alone gives the guided cook a single 400-word "step", which
  /// is not a step. So a body that produced one very long line is split again on
  /// sentence ends, and sentences are re-joined into steps of a readable length
  /// rather than one line per sentence.
  var steps: [String] {
    let lines =
      instructions
      .components(separatedBy: "\r\n")
      .flatMap { $0.components(separatedBy: "\n") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard lines.count == 1, let only = lines.first, only.count > 320 else { return lines }
    return Self.sentenceSteps(only)
  }

  /// Splits one run-on method into steps at sentence ends, gathering short
  /// sentences together so a step is a thing to do rather than a clause.
  static func sentenceSteps(_ text: String, target: Int = 180) -> [String] {
    var sentences: [String] = []
    var current = ""
    for character in text {
      current.append(character)
      guard character == "." || character == "!" || character == "?" else { continue }
      let trimmed = current.trimmingCharacters(in: .whitespaces)
      // "1. Heat the oil" and "Mrs. Beeton" both end a token with a full stop
      // and neither ends a sentence. A sentence that is only a few characters
      // long is an abbreviation or a list number, so keep accumulating.
      if trimmed.count >= 24 {
        sentences.append(trimmed)
        current = ""
      }
    }
    let tail = current.trimmingCharacters(in: .whitespaces)
    if !tail.isEmpty { sentences.append(tail) }
    guard !sentences.isEmpty else { return [text] }

    var steps: [String] = []
    var buffer = ""
    for sentence in sentences {
      buffer = buffer.isEmpty ? sentence : "\(buffer) \(sentence)"
      if buffer.count >= target {
        steps.append(buffer)
        buffer = ""
      }
    }
    if !buffer.isEmpty {
      // A short remainder joins the previous step rather than becoming a step
      // that says "Serve hot." on its own screen.
      if buffer.count < 40, !steps.isEmpty {
        steps[steps.count - 1] += " \(buffer)"
      } else {
        steps.append(buffer)
      }
    }
    return steps
  }
}

extension RecipeDetail {
  init(from raw: [String: Any?]) {
    id = raw["idMeal"] as? String ?? ""
    name = raw["strMeal"] as? String ?? ""
    category = raw["strCategory"] as? String ?? ""
    area = raw["strArea"] as? String ?? ""
    instructions = raw["strInstructions"] as? String ?? ""
    thumbnailURL = (raw["strMealThumb"] as? String).flatMap(URL.init)
    youtubeURL = (raw["strYoutube"] as? String).flatMap(URL.init)
    tags =
      (raw["strTags"] as? String)?
      .components(separatedBy: ",")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty } ?? []
    servings = Self.wholeNumber(raw["strServings"] ?? nil)
    minutes = Self.wholeNumber(raw["strMinutes"] ?? nil)

    var items: [RecipeIngredient] = []
    for i in 1...20 {
      guard let ingr = raw["strIngredient\(i)"] as? String,
        !ingr.trimmingCharacters(in: .whitespaces).isEmpty
      else { continue }
      let meas = raw["strMeasure\(i)"] as? String ?? ""
      items.append(RecipeIngredient(name: ingr, measure: meas.trimmingCharacters(in: .whitespaces)))
    }
    ingredients = items
  }

  /// The yield and the time arrive as whatever the source wrote them as: a
  /// number straight out of D1, a string through the JSON shim, or prose
  /// somebody typed — "Serves 4", "4-6", "about 45 minutes". The first run of
  /// digits is the figure; anything with no digits in it is a recipe that did
  /// not say, which is not the same as a recipe that serves nobody.
  static func wholeNumber(_ value: Any?) -> Int? {
    if let int = value as? Int { return int > 0 ? int : nil }
    if let double = value as? Double, double.isFinite, double > 0, double < 100_000 {
      return Int(double.rounded())
    }
    guard let text = value as? String else { return nil }
    let digits = text.drop { !$0.isNumber }.prefix { $0.isNumber }
    guard let parsed = Int(digits), parsed > 0 else { return nil }
    return parsed
  }
}
