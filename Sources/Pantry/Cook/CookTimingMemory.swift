import Foundation
import Observation

/// How much evidence is behind a personalised time.
enum TimingConfidence: String, Sendable, Equatable, Comparable {
  case none
  case low
  case medium
  case high

  private var order: Int {
    switch self {
    case .none: 0
    case .low: 1
    case .medium: 2
    case .high: 3
    }
  }

  static func < (lhs: TimingConfidence, rhs: TimingConfidence) -> Bool { lhs.order < rhs.order }

  /// One notch less certain, for evidence borrowed from a category rather than
  /// measured on this dish.
  var weakened: TimingConfidence {
    switch self {
    case .high: .medium
    case .medium: .low
    case .low, .none: .none
    }
  }
}

/// The learning rule, as a pure value.
///
/// An exponentially weighted average of `actual / nominal`, **shrunk toward 1.0
/// by sample count**. The shrink is the whole point. A raw EWMA after one
/// sample is that sample: cook one Sunday roast while entertaining, take twice
/// as long as the recipe said, and every future estimate in the app doubles on
/// the strength of a single distracted afternoon. Multiplying the deviation by
/// `n / (n + k)` means one sample moves the estimate a quarter of the way, four
/// samples move it most of the way, and a settled user converges on their real
/// pace.
///
/// Everything is clamped as well, at both ends: a ratio outside a plausible
/// band is evidence of a forgotten timer, not of a slow cook.
struct CookTimingModel: Equatable, Sendable {
  /// EWMA of actual/nominal. 1.0 means "cooks at recipe pace".
  var ratio: Double = 1.0
  var samples: Int = 0
  var lastUpdated: Date?

  /// How fast the average moves toward the newest cook.
  static let alpha = 0.4
  /// Shrink constant. 3 means the third cook is where the app starts sounding
  /// confident, which matches how long it takes a person to settle into a dish.
  static let shrinkK = 3.0
  /// The band a single observation is allowed to sit in before it is treated as
  /// a mistake rather than a measurement.
  static let minRatio = 0.3
  static let maxRatio = 3.0
  /// The band the *applied* correction is allowed to sit in. Tighter than the
  /// observation band, because this one multiplies every estimate the user sees.
  static let minFactor = 0.6
  static let maxFactor = 2.0

  /// The multiplier to apply to a nominal time.
  var factor: Double {
    guard samples > 0 else { return 1 }
    let weight = Double(samples) / (Double(samples) + Self.shrinkK)
    let shrunk = 1 + (ratio - 1) * weight
    return min(Self.maxFactor, max(Self.minFactor, shrunk))
  }

  var confidence: TimingConfidence {
    switch samples {
    case 0: .none
    case 1: .low
    case 2...3: .medium
    default: .high
    }
  }

  /// Rejects a duration that cannot be a cook.
  ///
  /// The phone left face-up on the counter overnight produces an eleven-hour
  /// "cook" that would poison the average for months. So would a tap-through
  /// in four seconds. Neither is information about how fast this person cooks.
  static func isPlausible(actualMinutes: Double, nominalMinutes: Double) -> Bool {
    guard actualMinutes.isFinite, nominalMinutes.isFinite else { return false }
    guard actualMinutes >= 1, nominalMinutes >= 1 else { return false }
    guard actualMinutes <= Double(RecipeTimeEstimator.overnightMinutes) else { return false }
    let ratio = actualMinutes / nominalMinutes
    return ratio >= minRatio && ratio <= maxRatio
  }

  /// Folds one completed cook in. Returns false when the duration was discarded.
  @discardableResult
  mutating func record(actualMinutes: Double, nominalMinutes: Double, at date: Date = .now) -> Bool {
    guard Self.isPlausible(actualMinutes: actualMinutes, nominalMinutes: nominalMinutes) else {
      return false
    }
    let observed = min(Self.maxRatio, max(Self.minRatio, actualMinutes / nominalMinutes))
    ratio = samples == 0 ? observed : ratio + Self.alpha * (observed - ratio)
    samples += 1
    lastUpdated = date
    return true
  }
}

/// Everything learned about this user's pace, and the rule for choosing which
/// piece of it applies.
struct CookTimingProfile: Equatable, Sendable {
  var byRecipe: [String: CookTimingModel] = [:]
  var byCategory: [String: CookTimingModel] = [:]
  var global: CookTimingModel = CookTimingModel()

  enum Source: String, Sendable, Equatable {
    case recipe
    case category
    case global
    case none
  }

  struct Adjustment: Equatable, Sendable {
    var minutes: Int
    var nominalMinutes: Int
    var factor: Double
    var confidence: TimingConfidence
    var source: Source

    /// True when the correction is big enough to be worth saying out loud.
    var isMeaningful: Bool {
      source != .none && abs(minutes - nominalMinutes) >= 5
    }

    /// "About 45 min — usually takes you about 55."
    var copy: String {
      guard isMeaningful else { return "About \(nominalMinutes) min." }
      return "About \(nominalMinutes) min — usually takes you about \(minutes)."
    }

    var shortLabel: String {
      isMeaningful ? "\(minutes) min for you" : "\(nominalMinutes) min"
    }
  }

  /// Recipe-specific evidence outranks category evidence, which outranks the
  /// global factor.
  ///
  /// Strictly ordered rather than blended. Blending sounds more sophisticated
  /// and is worse: "you take 20% longer on curries" is genuinely useful for a
  /// curry you have never cooked, and actively misleading for the one curry you
  /// happen to be quick at. Whichever evidence is most specific and non-empty
  /// wins outright.
  func adjustedMinutes(nominal: Int, recipeID: String?, category: String?) -> Adjustment {
    let (model, source): (CookTimingModel, Source) = {
      if let recipeID, let model = byRecipe[recipeID], model.samples > 0 {
        return (model, .recipe)
      }
      if let key = Self.categoryKey(category), let model = byCategory[key], model.samples > 0 {
        return (model, .category)
      }
      if global.samples > 0 { return (global, .global) }
      return (CookTimingModel(), .none)
    }()

    let minutes = max(1, Int((Double(max(0, nominal)) * model.factor).rounded()))
    let confidence: TimingConfidence = {
      switch source {
      case .recipe: return model.confidence
      case .category: return model.confidence.weakened
      case .global: return model.confidence.weakened.weakened
      case .none: return .none
      }
    }()
    return Adjustment(
      minutes: minutes,
      nominalMinutes: max(0, nominal),
      factor: model.factor,
      confidence: confidence,
      source: source
    )
  }

  /// The whole-recipe adjustment, with the waiting left alone.
  ///
  /// An oven, a fridge and a marinade take exactly as long for a slow cook as
  /// for a fast one. Multiplying the whole total by a personal factor told
  /// somebody 30% slower with a knife that their eight-hour overnight soak
  /// would take ten and a half hours — so the factor is applied to the
  /// hands-on part and the waiting is added back untouched.
  ///
  /// `adjustedMinutes(nominal:recipeID:category:)` floors its answer at one
  /// minute, which is right for a whole recipe and wrong for the hands-on part
  /// of a dish that is nothing but waiting. A step that says "simmer for 40
  /// minutes" and nothing else is zero minutes of work, and the floor turned
  /// it into a 41-minute recipe.
  func adjustedMinutes(for estimate: TimeEstimate, recipeID: String?, category: String?)
    -> Adjustment
  {
    let handsOn = adjustedMinutes(
      nominal: estimate.activeMinutes, recipeID: recipeID, category: category)
    let scaled = estimate.activeMinutes > 0 ? handsOn.minutes : 0
    return Adjustment(
      minutes: scaled + estimate.unattendedMinutes,
      nominalMinutes: estimate.totalMinutes,
      factor: handsOn.factor,
      confidence: handsOn.confidence,
      source: handsOn.source)
  }

  /// Folds one completed cook into all three levels at once.
  @discardableResult
  mutating func record(
    recipeID: String, category: String?, nominalMinutes: Double, actualMinutes: Double,
    at date: Date = .now
  ) -> Bool {
    guard CookTimingModel.isPlausible(actualMinutes: actualMinutes, nominalMinutes: nominalMinutes)
    else { return false }
    var recipeModel = byRecipe[recipeID] ?? CookTimingModel()
    recipeModel.record(actualMinutes: actualMinutes, nominalMinutes: nominalMinutes, at: date)
    byRecipe[recipeID] = recipeModel

    if let key = Self.categoryKey(category) {
      var categoryModel = byCategory[key] ?? CookTimingModel()
      categoryModel.record(actualMinutes: actualMinutes, nominalMinutes: nominalMinutes, at: date)
      byCategory[key] = categoryModel
    }

    global.record(actualMinutes: actualMinutes, nominalMinutes: nominalMinutes, at: date)
    return true
  }

  static func categoryKey(_ category: String?) -> String? {
    let trimmed = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.isEmpty ? nil : trimmed
  }

  var cookCount: Int { global.samples }
}

/// Persistence for `CookTimingProfile`.
///
/// The learning lives in the pure struct; this class is only the disk and the
/// `@Observable` wrapper, so every rule above is testable without a simulator.
@MainActor
@Observable
final class CookTimingMemory {
  static let shared = CookTimingMemory()

  private static let storeKey = "cook_timing_v1"

  private(set) var profile: CookTimingProfile {
    didSet { save() }
  }

  private init() {
    profile = Self.load()
  }

  func adjustedMinutes(nominal: Int, recipeID: String?, category: String?)
    -> CookTimingProfile.Adjustment
  {
    profile.adjustedMinutes(nominal: nominal, recipeID: recipeID, category: category)
  }

  func adjustedMinutes(for estimate: TimeEstimate, recipeID: String?, category: String?)
    -> CookTimingProfile.Adjustment
  {
    profile.adjustedMinutes(for: estimate, recipeID: recipeID, category: category)
  }

  /// Records a **completed** cook. Returns false when the duration was
  /// discarded as implausible, so the UI can stay quiet rather than claiming
  /// to have learned something.
  @discardableResult
  func recordCook(
    recipeID: String, category: String?, nominalMinutes: Double, actualMinutes: Double
  ) -> Bool {
    var updated = profile
    let accepted = updated.record(
      recipeID: recipeID, category: category, nominalMinutes: nominalMinutes,
      actualMinutes: actualMinutes)
    if accepted { profile = updated }
    return accepted
  }

  func forgetAll() {
    profile = CookTimingProfile()
  }

  // MARK: - Persistence

  private struct ModelRow: Codable {
    var ratio: Double = 1
    var samples: Int = 0
    var lastUpdated: Date?

    init(_ model: CookTimingModel) {
      ratio = model.ratio
      samples = model.samples
      lastUpdated = model.lastUpdated
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      ratio = (try? c.decode(Double.self, forKey: .ratio)) ?? 1
      samples = (try? c.decode(Int.self, forKey: .samples)) ?? 0
      lastUpdated = try? c.decode(Date.self, forKey: .lastUpdated)
    }

    var resolved: CookTimingModel {
      // Clamped on the way in as well as on the way out: a file hand-edited or
      // written by a build with a different band must not escape the clamp.
      CookTimingModel(
        ratio: min(CookTimingModel.maxRatio, max(CookTimingModel.minRatio, ratio.isFinite ? ratio : 1)),
        samples: max(0, samples),
        lastUpdated: lastUpdated)
    }
  }

  private struct Snapshot: Codable {
    var byRecipe: [String: ModelRow] = [:]
    var byCategory: [String: ModelRow] = [:]
    var global: ModelRow = ModelRow(CookTimingModel())

    init(_ profile: CookTimingProfile) {
      byRecipe = profile.byRecipe.mapValues(ModelRow.init)
      byCategory = profile.byCategory.mapValues(ModelRow.init)
      global = ModelRow(profile.global)
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      byRecipe = (try? c.decode([String: ModelRow].self, forKey: .byRecipe)) ?? [:]
      byCategory = (try? c.decode([String: ModelRow].self, forKey: .byCategory)) ?? [:]
      global = (try? c.decode(ModelRow.self, forKey: .global)) ?? ModelRow(CookTimingModel())
    }
  }

  private static func load() -> CookTimingProfile {
    guard let data = FileStore.read(key: storeKey) else { return CookTimingProfile() }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let snapshot = try? decoder.decode(Snapshot.self, from: data) else {
      return CookTimingProfile()
    }
    return CookTimingProfile(
      byRecipe: snapshot.byRecipe.mapValues(\.resolved),
      byCategory: snapshot.byCategory.mapValues(\.resolved),
      global: snapshot.global.resolved
    )
  }

  private func save() {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(Snapshot(profile)) {
      FileStore.write(data, key: Self.storeKey)
    }
  }
}
