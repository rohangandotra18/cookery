import Foundation

/// One line of the "everything you need before you start" list.
struct MiseLine: Identifiable, Equatable, Sendable {
  /// Position in the recipe's own ingredient list. Part of the identity
  /// because scraped recipes really do list "salt" twice, and two rows with
  /// the same `id` make SwiftUI drop one of them.
  var slot: Int
  var name: String
  /// The measure, scaled to the servings asked for.
  var amount: String
  /// The same thing in grams, when the measure converts. nil for "2 eggs".
  var grams: Double?
  /// True when the pantry already has it.
  var inPantry: Bool
  /// Set when this ingredient has to be split across batches.
  var perBatchAmount: String?

  var id: String { "\(slot)-\(name.lowercased())" }
}

/// One line of the equipment list, already resolved against the kitchen.
struct EquipmentLine: Identifiable, Equatable, Sendable {
  var requirement: RequiredUtensil
  var resolution: UtensilResolution
  /// Ranked stand-ins the user owns, for the "use this instead?" prompt.
  var alternatives: [AppliedSubstitution]
  /// True when a substitution is being proposed for the first time and the
  /// answer is worth remembering. False when memory already settled it.
  var needsDecision: Bool

  var id: String { requirement.id }

  var title: String {
    switch resolution {
    case .have(let owned): owned.title
    case .substitute(let applied): applied.headline
    case .missing: requirement.utensil.title
    }
  }

  var detail: String {
    switch resolution {
    case .have: requirement.reason
    case .substitute(let applied): applied.consequence
    case .missing(let advice): advice
    }
  }

  var isSatisfied: Bool {
    if case .missing = resolution { return false }
    return true
  }
}

/// "Sear the chicken in 2 batches, about 450 g each."
struct BatchNote: Identifiable, Equatable, Sendable {
  var utensil: Utensil
  var vesselTitle: String
  /// The ingredient the pan cannot hold in one go, when the constraint is a
  /// single layer of one thing. `nil` for a pot, where the constraint is the
  /// total volume and no single ingredient is to blame — splicing a
  /// placeholder noun in there produced "cook the everything in 2 batches".
  var ingredient: String?
  /// What the vessel actually holds, after any substitution's capacity factor.
  var usableGrams: Double
  var totalGrams: Double
  var perBatchGrams: Double
  var batches: Int
  /// The step this constraint first bites on.
  var stepIndex: Int

  var id: String { "\(utensil.rawValue)-\(ingredient?.lowercased() ?? "everything")" }

  var sentence: String {
    let what = ingredient.map { "cook the \($0.lowercased())" } ?? "cook it"
    return
      "\(vesselTitle) holds about \(CookPlan.gramsText(usableGrams)) at a time — \(what) in \(batches) batches, roughly \(CookPlan.gramsText(perBatchGrams)) each."
  }
}

/// A step, with its estimate attached.
struct PlanStep: Identifiable, Equatable, Sendable {
  var index: Int
  var text: String
  var minutes: Int
  var isTimed: Bool
  var isUnattended: Bool
  /// Equipment this step needs, for the "get the skillet out" line.
  var utensils: [Utensil]

  var id: Int { index }
}

/// Everything the coach knows about one cook, worked out before a word is said.
///
/// Pure, `Sendable`, and built without touching disk, the camera or the model.
/// That is what lets the deterministic path be the product and the
/// model be an upgrade: `CookCoach` can only *rephrase* this, so a device with
/// no Apple Intelligence loses nothing but the prose.
struct CookPlan: Equatable, Sendable {
  var recipeID: String
  var title: String
  var category: String
  var servings: Int
  var scale: Double

  var mise: [MiseLine]
  var equipment: [EquipmentLine]
  var steps: [PlanStep]
  var batches: [BatchNote]

  /// What the instruction prose says, before anything personal.
  var nominal: TimeEstimate
  /// The same total, corrected for how fast this user actually cooks.
  var timing: CookTimingProfile.Adjustment
  /// Personalised, then adjusted again for substituted equipment and batching.
  var totalMinutes: Int
  var activeMinutes: Int
  var unattendedMinutes: Int
  /// Product of the substitution time factors that were actually applied.
  var equipmentTimeFactor: Double

  /// Allergy and diet lines, from the existing `DietaryScreen`. Never
  /// reimplemented here — allergens are a safety matter and there is exactly
  /// one place in this app that decides them.
  var warnings: [String]

  /// The servings a recipe is assumed to be written for **when it does not
  /// say**. Every screen that scales a measure divides by `detail
  /// .baseServings`, which is the recipe's own yield and falls back to this.
  ///
  /// It used to be the divisor everywhere, unconditionally, and that was a
  /// bug with a shape: a shared-in recipe that serves two was scaled as
  /// though it served four, so a cook asking for two portions got one.
  static let assumedServings = 4.0

  /// The most batches one vessel note will claim. See `batchNotes`.
  static let maxBatches = 12

  var missingIngredients: [MiseLine] { mise.filter { !$0.inPantry } }
  var readyIngredients: [MiseLine] { mise.filter(\.inPantry) }
  var missingEquipment: [EquipmentLine] { equipment.filter { !$0.isSatisfied } }
  var substitutedEquipment: [EquipmentLine] {
    equipment.filter { if case .substitute = $0.resolution { return true } else { return false } }
  }
  var pendingDecisions: [EquipmentLine] { equipment.filter(\.needsDecision) }

  // MARK: - Build

  /// Assembles the brief.
  ///
  /// Everything it needs is passed in rather than reached for, so the whole
  /// thing runs in a test with no simulator, no pantry on disk and no kitchen.
  static func build(
    detail: RecipeDetail,
    servings: Int,
    inventory: [OwnedUtensil],
    substitutionMemory: [SubstitutionVerdict] = [],
    timing: CookTimingProfile = CookTimingProfile(),
    pantry: [String] = [],
    allergens: Set<Allergen> = [],
    diets: [Diet] = []
  ) -> CookPlan {
    let servings = max(1, min(24, servings))
    let scale = Double(servings) / detail.baseServings
    let nominal = RecipeTimeEstimator.nominalMinutes(for: detail)
    /// Raw step index -> its slot in `steps`.
    ///
    /// The estimator drops a step with no words in it — a "* * *" separator
    /// out of a scraped page is a line to `RecipeDetail.steps` and nothing at
    /// all once flattened — so `nominal.steps` has holes in its indices.
    /// `PlanStep.index` is the number every screen and every spoken sentence
    /// counts with, so it is renumbered densely below and everything keyed off
    /// the raw index is translated through here. Without it "Step 3 of 5"
    /// named the wrong step, and the coach's per-step lookups missed.
    var slot: [Int: Int] = [:]
    for (position, estimate) in nominal.steps.enumerated() { slot[estimate.index] = position }
    let requirements = UtensilExtractor.required(from: detail)

    // MARK: equipment
    var equipment: [EquipmentLine] = []
    var timeFactor = 1.0
    /// (step the stand-in is actually used at, how much longer it makes *that*
    /// step). Collected here rather than folded into one whole-recipe multiplier
    /// so a whisk standing in for a stand mixer lengthens the whipping and
    /// leaves the hour in the oven alone.
    var substitutionCosts: [(stepIndex: Int, factor: Double)] = []
    for requirement in requirements {
      let resolved = UtensilSubstitution.resolve(requirement, inventory: inventory)
      switch resolved {
      case .have:
        equipment.append(
          EquipmentLine(
            requirement: requirement, resolution: resolved, alternatives: [], needsDecision: false))
      case .substitute, .missing:
        let candidates = UtensilSubstitution.candidates(for: requirement, inventory: inventory)
        let preference = SubstitutionJudgement.preferredSubstitute(
          for: requirement.utensil, among: candidates, memory: substitutionMemory)
        switch preference {
        case .silent(let applied):
          timeFactor *= applied.timeFactor
          substitutionCosts.append((requirement.stepIndex, applied.timeFactor))
          equipment.append(
            EquipmentLine(
              requirement: requirement, resolution: .substitute(applied),
              alternatives: candidates, needsDecision: false))
        case .offer(let applied):
          // Not yet applied to the clock: the user has not agreed to it. The
          // time only moves once they say yes, otherwise the brief quotes a
          // number for a kitchen that may not be theirs.
          equipment.append(
            EquipmentLine(
              requirement: requirement, resolution: .substitute(applied),
              alternatives: candidates, needsDecision: true))
        case .none:
          equipment.append(
            EquipmentLine(
              requirement: requirement,
              resolution: .missing(advice: UtensilSubstitution.advice(for: requirement.utensil)),
              alternatives: [], needsDecision: false))
        }
      }
    }

    // MARK: mise en place
    let normalizedPantry = pantry.map { PantryStore.normalize($0) }
    var mise: [MiseLine] = []
    for (slot, ingredient) in detail.ingredients.enumerated() {
      let name = ingredient.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      let normalized = PantryStore.normalize(name)
      let have = normalizedPantry.contains {
        PantryStore.ingredientMatches(pantryItem: $0, recipeItem: normalized)
      }
      mise.append(
        MiseLine(
          slot: slot,
          name: name,
          // `scaledMeasure` rather than `scaled`: the mise is read while
          // shopping the counter and it has to agree, line for line, with
          // what the recipe screen showed — pretty fractions and all.
          amount: IngredientMeasure.scaledMeasure(
            name: ingredient.name, measure: ingredient.measure, by: scale
          ).display,
          grams: IngredientMeasure.toGrams(
            name: ingredient.name, measure: ingredient.measure, scale: scale),
          inPantry: have,
          perBatchAmount: nil
        ))
    }

    // MARK: batching
    let batches = batchNotes(
      equipment: equipment, mise: mise, slots: slot, requirements: requirements)
    for note in batches {
      // First wins, because `batchNotes` returns the tightest constraint first.
      // Assigning unconditionally let the *least* constraining vessel have the
      // last word: a chicken that has to go into the skillet in three batches
      // and the roasting tray in two was written up as two, and the cook was
      // told to crowd the pan.
      guard let name = note.ingredient,
        let idx = mise.firstIndex(where: { $0.name == name }),
        mise[idx].perBatchAmount == nil
      else { continue }
      mise[idx].perBatchAmount = gramsText(note.perBatchGrams)
    }

    // MARK: steps
    var stepUtensils: [Int: [Utensil]] = [:]
    for requirement in requirements {
      stepUtensils[requirement.stepIndex, default: []].append(requirement.utensil)
    }
    let steps = nominal.steps.enumerated().map { position, estimate in
      PlanStep(
        index: position,
        text: estimate.text,
        minutes: estimate.minutes,
        isTimed: estimate.isTimed,
        isUnattended: estimate.isUnattended,
        // `stepUtensils` is keyed by the raw index the extractor used; the
        // slot map above is what translates.
        utensils: stepUtensils[estimate.index] ?? []
      )
    }

    // MARK: time
    // The personal factor applies to the work, not to the wait — see
    // `CookTimingProfile.adjustedMinutes(for:recipeID:category:)`.
    let adjustment = timing.adjustedMinutes(
      for: nominal, recipeID: detail.id, category: detail.category)
    // Substituted equipment stretches the clock, and so does every extra batch:
    // a second sear is a second sear. Both are priced at the step that actually
    // needs the vessel rather than at some fraction of the whole cook — a
    // three-times-slower stand-in for one three-minute step costs six minutes,
    // not two thirds of the evening.
    let cappedFactor = min(3.0, max(0.5, timeFactor))
    var extraBatchMinutes = 0
    for note in batches {
      let stepMinutes = steps.first { $0.index == note.stepIndex }?.minutes ?? 8
      extraBatchMinutes += (note.batches - 1) * stepMinutes
    }
    var extraToolMinutes = 0.0
    for cost in substitutionCosts {
      let stepMinutes = Double(steps.first { $0.index == slot[cost.stepIndex] }?.minutes ?? 0)
      extraToolMinutes += (min(3.0, max(0.5, cost.factor)) - 1) * stepMinutes
    }
    let total = max(
      1, Int((Double(adjustment.minutes) + extraToolMinutes).rounded()) + extraBatchMinutes)
    // The unattended half does not stretch — an oven does not care whose pan it
    // is, and neither does a marinade — so every added minute lands on the
    // active side. `adjustment.minutes` already carries the waiting through
    // untouched, so this is the same figure the estimator found.
    let unattended = min(nominal.unattendedMinutes, total)

    // MARK: warnings
    var warnings: [String] = []
    for allergen in DietaryScreen.allergenHits(
      detail.ingredients, allergens: allergens, title: detail.name)
    {
      warnings.append("Contains \(allergen.title.lowercased()).")
    }
    let conflicts = DietaryScreen.dietConflicts(detail.ingredients, diets: diets, title: detail.name)
    if let label = DietaryScreen.conflictLabel(conflicts) {
      warnings.append("This dish is \(label).")
    }

    return CookPlan(
      recipeID: detail.id,
      title: detail.name,
      category: detail.category,
      servings: servings,
      scale: scale,
      mise: mise,
      equipment: equipment,
      steps: steps,
      batches: batches,
      nominal: nominal,
      timing: adjustment,
      totalMinutes: total,
      activeMinutes: max(0, total - unattended),
      unattendedMinutes: unattended,
      equipmentTimeFactor: cappedFactor,
      warnings: warnings
    )
  }

  // MARK: - Batching maths

  /// Works out where the kitchen is too small for the recipe.
  ///
  /// This is the literal reading of "how much of items you need depending on
  /// what utensils you have". For a pan the constraint is a single layer of the
  /// heaviest thing going into it — 900 g of chicken will not sear in a 10"
  /// skillet, it will grey and weep — so the load is the largest single
  /// ingredient. For a pot the constraint is total volume, so the load is
  /// everything that converts to grams.
  /// `slots` maps a raw step index to its position in `CookPlan.steps`, which
  /// is what `stepIndex` has to be for the note to land on the right card.
  ///
  /// One vessel decides the batching, never the sum of two. That is the whole
  /// reason a kitchen with a 10" and a 12" skillet is planned around the 12":
  /// `CookPlan.build` prices every extra batch as a whole extra step, on the
  /// understanding that the cook does them one after another. Summing two pans
  /// would delete the batch note *and* its minutes, on an assumption nothing
  /// in the recipe's own text supports.
  static func batchNotes(
    equipment: [EquipmentLine], mise: [MiseLine], slots: [Int: Int],
    requirements: [RequiredUtensil]
  ) -> [BatchNote] {
    var notes: [BatchNote] = []
    for line in equipment {
      guard line.requirement.utensil.isCookingVessel else { continue }
      let owned: OwnedUtensil
      var capacityFactor = 1.0
      switch line.resolution {
      case .have(let entry):
        owned = entry
      case .substitute(let applied):
        // A stand-in the user has not agreed to yet must not silently rewrite
        // the quantities in the brief.
        guard !line.needsDecision else { continue }
        owned = applied.stand
        capacityFactor = applied.capacityFactor
      case .missing:
        continue
      }
      guard let capacity = owned.capacity else { continue }
      let usable = capacity.workingGrams * capacityFactor
      guard usable > 0 else { continue }

      let candidate: (name: String?, grams: Double)?
      switch line.requirement.utensil.role {
      case .pot:
        let total = mise.compactMap(\.grams).reduce(0, +)
        candidate = total > 0 ? (nil, total) : nil
      default:
        // Small quantities are seasonings, not the thing filling the pan.
        if let heaviest = mise.filter({ ($0.grams ?? 0) >= 150 })
          .max(by: { ($0.grams ?? 0) < ($1.grams ?? 0) }), let grams = heaviest.grams
        {
          candidate = (heaviest.name, grams)
        } else {
          candidate = nil
        }
      }
      guard let candidate, candidate.grams > usable else { continue }
      // Capped before it is an `Int`, and both halves of that matter.
      //
      // `candidate.grams` is a sum of `IngredientMeasure.toGrams` readings of
      // corpus measures, which is free text with no upper bound — and `Int(_:)`
      // is a *trapping* conversion, so a ratio past `Int.max` (or an infinity
      // out of `Double("1e400")`) kills the app rather than printing something
      // silly. The cap is also the honest answer on its own terms: `batches`
      // is multiplied by the step's minutes below, where an absurd count
      // overflows the arithmetic as well, and "sear it in twelve batches" is
      // already the strongest thing this note can usefully say.
      let ratio = (candidate.grams / usable).rounded(.up)
      let batches = ratio.isFinite && ratio < Double(maxBatches) ? Int(ratio) : maxBatches
      guard batches > 1 else { continue }
      notes.append(
        BatchNote(
          utensil: line.requirement.utensil,
          vesselTitle: owned.title,
          ingredient: candidate.name,
          usableGrams: usable,
          totalGrams: candidate.grams,
          perBatchGrams: candidate.grams / Double(batches),
          batches: batches,
          stepIndex: slots[line.requirement.stepIndex] ?? 0
        ))
    }
    // One note per vessel is plenty; the tightest constraint first.
    return notes.sorted { $0.batches > $1.batches }
  }

  // MARK: - Formatting

  static func gramsText(_ grams: Double) -> String {
    guard grams.isFinite, grams > 0 else { return "—" }
    if grams >= 1000 {
      return String(format: "%.1f kg", grams / 1000)
    }
    return "\(Int(grams.rounded())) g"
  }

  static func minutesText(_ minutes: Int) -> String {
    guard minutes >= 60 else { return "\(minutes) min" }
    let hours = minutes / 60
    let rest = minutes % 60
    return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
  }
}
