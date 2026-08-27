import Foundation
import Testing

@testable import Cookery

// MARK: - Fixtures

/// Builds a `RecipeDetail` without going near the network.
private func recipe(
  id: String = "1",
  name: String = "Test Dish",
  category: String = "Chicken",
  instructions: [String],
  ingredients: [(String, String)] = [],
  minutes: Int? = nil
) -> RecipeDetail {
  RecipeDetail(
    id: id,
    name: name,
    category: category,
    area: "Test",
    instructions: instructions.joined(separator: "\r\n"),
    thumbnailURL: nil,
    youtubeURL: nil,
    tags: [],
    ingredients: ingredients.map { RecipeIngredient(name: $0.0, measure: $0.1) },
    minutes: minutes
  )
}

private func required(_ steps: [String], ingredients: [(String, String)] = []) -> [Utensil] {
  UtensilExtractor
    .required(steps: steps, ingredients: ingredients.map { RecipeIngredient(name: $0.0, measure: $0.1) })
    .map(\.utensil)
}

private func requirement(_ utensil: Utensil, equivalents: [Utensil] = []) -> RequiredUtensil {
  RequiredUtensil(utensil: utensil, equivalents: equivalents, stepIndex: 0, reason: "test")
}

// MARK: - Extraction

struct UtensilExtractionTests {

  @Test func findsTheEquipmentTheMethodNames() {
    let found = required([
      "Heat the oil in a large skillet over medium heat.",
      "Whisk the eggs in a mixing bowl.",
    ])
    #expect(found.contains(.skillet))
    #expect(found.contains(.whisk))
    #expect(found.contains(.mixingBowl))
  }

  /// The trap this codebase keeps falling into. "pan-fry" contains "pan", and a
  /// substring matcher reads it as a sheet pan.
  @Test func panFryIsNotASheetPan() {
    let found = required(["Pan-fry the fish for 3 minutes each side."])
    #expect(!found.contains(.sheetPan))
    #expect(!found.contains(.roastingPan))
    #expect(found.contains(.skillet))
  }

  /// "gratin" contains "grat", and "grate" is four characters of it.
  @Test func gratinIsNotAGrater() {
    #expect(!required(["Sprinkle over the potato gratin and bake for 40 minutes."]).contains(.boxGrater))
    #expect(required(["Grate the cheese over the top."]).contains(.boxGrater))
  }

  /// "Whisked away" is prose, not equipment.
  @Test func whiskedAwayIsNotAWhisk() {
    #expect(!required(["Any excess liquid is whisked away by the heat."]).contains(.whisk))
    #expect(required(["Whisk the cream until it holds soft peaks."]).contains(.whisk))
  }

  /// "a tin of tomatoes" is not a cake tin, and "potato" is not a pot.
  @Test func genericWordsAreNotEquipment() {
    let found = required(["Peel the potatoes, then add a tin of chopped tomatoes."])
    #expect(!found.contains(.cakeTin))
    #expect(!found.contains(.saucepan))
    #expect(found.contains(.chefsKnife))
  }

  /// "brown sugar" must not read as browning something in a pan.
  @Test func brownSugarIsNotAPan() {
    let found = required(["Stir in the brown sugar until dissolved."])
    #expect(!found.contains(.skillet))
    #expect(found.contains(.woodenSpoon))
  }

  @Test func bakingImpliesAnOvenVessel() {
    let found = required(["Preheat the oven and bake at 400F for 25 minutes."])
    #expect(found.contains(.sheetPan))
    let line = UtensilExtractor.required(steps: ["Bake at 400F for 25 minutes."]).first { $0.utensil == .sheetPan }
    #expect(line?.isImplied == true)
    #expect(line?.acceptable.contains(.casseroleDish) == true)
  }

  @Test func boilingImpliesAPotAndPureeingImpliesABlender() {
    #expect(required(["Bring to the boil, then simmer for 20 minutes."]).contains(.saucepan))
    #expect(required(["Purée until completely smooth."]).contains(.blender))
  }

  /// A dish named later in the method beats the oven vessel inferred earlier —
  /// otherwise the brief asks for two dishes for one bake.
  @Test func namedVesselSupersedesTheInferredOne() {
    let found = required([
      "Preheat the oven to 180C.",
      "Pour into a casserole dish and bake for 40 minutes.",
    ])
    #expect(found.contains(.casseroleDish))
    #expect(!found.contains(.sheetPan))
  }

  @Test func measuresImplyMeasuringEquipment() {
    let found = required(
      ["Combine everything."],
      ingredients: [("flour", "2 cups"), ("salt", "1 tsp"), ("butter", "250 g")])
    #expect(found.contains(.measuringCups))
    #expect(found.contains(.measuringSpoons))
    #expect(found.contains(.scale))
  }

  @Test func requirementRecordsTheFirstStepThatNeedsIt() {
    let found = UtensilExtractor.required(steps: [
      "Chop the onion.",
      "Heat a skillet.",
      "Return to the skillet and finish.",
    ])
    #expect(found.first { $0.utensil == .skillet }?.stepIndex == 1)
  }

  @Test func aKnifeImpliesABoard() {
    #expect(required(["Finely dice the shallots."]).contains(.cuttingBoard))
  }

  /// A bare "pan" names no pan. "The prepared pan" in a cake recipe is a tin,
  /// "turn out of the pan" is not equipment at all, and inferring a skillet
  /// from either puts a vessel on the brief the recipe never asked for — and
  /// then batch advice against it.
  @Test func aBarePanIsNotASkillet() {
    let baked = required(["Pour the batter into the prepared pan and bake for 35 minutes."])
    #expect(!baked.contains(.skillet))
    #expect(!baked.contains(.nonstickSkillet))
    #expect(baked.contains(.sheetPan))
    #expect(!required(["Turn out of the pan onto a rack."]).contains(.skillet))
    // The cooking verbs still cover the one reading of "pan" that meant a pan.
    #expect(required(["Pan-fry the fish for 3 minutes each side."]).contains(.skillet))
  }

  /// Longest phrase has to win *between* rules too. A bare "casserole" earlier
  /// in the table used to eat half of "casserole pot", leaving an orphaned
  /// "pot" for the generic saucepan rule: one vessel read as two, neither of
  /// them the one the step named.
  @Test func aCasserolePotIsOneDutchOvenAndNotTwoVessels() {
    let found = required(["Transfer to a casserole pot and bake for an hour."])
    #expect(found == [.dutchOven])
  }
}

// MARK: - Substitution

struct UtensilSubstitutionTests {

  @Test func prefersTheClosestOwnedStandIn() {
    let inventory = [
      OwnedUtensil(utensil: .skillet, inches: 12),
      OwnedUtensil(utensil: .grillPan, inches: 10),
    ]
    guard case .substitute(let applied) = UtensilSubstitution.resolve(
      requirement(.wok), inventory: inventory)
    else {
      Issue.record("expected a substitution")
      return
    }
    #expect(applied.stand.utensil == .skillet)
    #expect(applied.capacityFactor < 1)
    #expect(applied.timeFactor > 1)
    #expect(!applied.consequence.isEmpty)
  }

  @Test func neverSuggestsSomethingTheUserDoesNotOwn() {
    let resolution = UtensilSubstitution.resolve(requirement(.wok), inventory: [])
    guard case .missing(let advice) = resolution else {
      Issue.record("expected missing")
      return
    }
    #expect(!advice.isEmpty)
    #expect(UtensilSubstitution.candidates(for: requirement(.wok), inventory: []).isEmpty)
  }

  @Test func owningItOutrightBeatsAnySubstitution() {
    let inventory = [OwnedUtensil(utensil: .wok, inches: 14), OwnedUtensil(utensil: .skillet)]
    guard case .have(let owned) = UtensilSubstitution.resolve(requirement(.wok), inventory: inventory)
    else {
      Issue.record("expected have")
      return
    }
    #expect(owned.utensil == .wok)
  }

  /// Equivalents are the same job, not a downgrade: an inferred "oven vessel"
  /// is satisfied outright by the casserole dish the user owns.
  @Test func equivalentsSatisfyAnInferredNeed() {
    let inventory = [OwnedUtensil(utensil: .casseroleDish, litres: 3)]
    let need = requirement(.sheetPan, equivalents: [.roastingPan, .casseroleDish])
    guard case .have(let owned) = UtensilSubstitution.resolve(need, inventory: inventory) else {
      Issue.record("expected have")
      return
    }
    #expect(owned.utensil == .casseroleDish)
  }

  /// Two hops: no slow cooker, no dutch oven, but a heavy lidded pot — and the
  /// factors multiply along the chain instead of being taken from one edge.
  @Test func substitutionIsTransitiveAndComposesFactors() {
    let inventory = [OwnedUtensil(utensil: .heavyLiddedPot, litres: 5)]
    guard case .substitute(let applied) = UtensilSubstitution.resolve(
      requirement(.slowCooker), inventory: inventory)
    else {
      Issue.record("expected a substitution")
      return
    }
    #expect(applied.stand.utensil == .heavyLiddedPot)
    #expect(applied.hops == 2)
    #expect(abs(applied.timeFactor - 0.6) < 0.0001)
  }

  @Test func biggerOfTwoOfTheSameKindWins() {
    let inventory = [
      OwnedUtensil(utensil: .skillet, inches: 8),
      OwnedUtensil(utensil: .skillet, inches: 12),
    ]
    let owned = UtensilSubstitution.bestOwned(for: requirement(.skillet), inventory: inventory)
    #expect(owned?.inches == 12)
  }

  /// Roomiest wins across the equivalents, not merely within one kind. An
  /// implied pot requirement lists the saucepan first, but a kitchen with both
  /// a 2 L saucepan and a 6 L stockpot has a 6 L pot, and settling for the
  /// saucepan is what invents batching for a stew that fits in one go.
  @Test func theRoomiestAcceptableVesselWinsAcrossEquivalents() {
    let need = requirement(.saucepan, equivalents: [.stockpot, .dutchOven, .heavyLiddedPot])
    let owned = UtensilSubstitution.bestOwned(
      for: need, inventory: UtensilInventory.basicKitchen())
    #expect(owned?.utensil == .stockpot)
  }

  /// Order in `acceptable` still decides between things with no capacity to
  /// compare — the primary stays ahead of its equivalents.
  @Test func orderStillBreaksTiesBetweenUnsizedEquivalents() {
    let need = requirement(.sieve, equivalents: [.colander])
    let owned = UtensilSubstitution.bestOwned(
      for: need,
      inventory: [OwnedUtensil(utensil: .colander), OwnedUtensil(utensil: .sieve)])
    #expect(owned?.utensil == .sieve)
  }

  @Test func everyUtensilHasAdviceWhenNothingWillDo() {
    for utensil in Utensil.allCases {
      #expect(!UtensilSubstitution.advice(for: utensil).isEmpty)
    }
  }
}

// MARK: - Substitution memory

struct SubstitutionMemoryTests {

  private var candidates: [AppliedSubstitution] {
    UtensilSubstitution.candidates(
      for: requirement(.standMixer),
      inventory: [OwnedUtensil(utensil: .handMixer), OwnedUtensil(utensil: .whisk)])
  }

  @Test func anUnseenSubstitutionIsOffered() {
    guard case .offer(let applied) = SubstitutionJudgement.preferredSubstitute(
      for: .standMixer, among: candidates, memory: [])
    else {
      Issue.record("expected an offer")
      return
    }
    #expect(applied.stand.utensil == .handMixer)
  }

  @Test func anAcceptedSubstitutionIsAppliedSilentlyNextTime() {
    let memory = [
      SubstitutionVerdict(required: .standMixer, stand: .whisk, accepted: true, count: 2)
    ]
    guard case .silent(let applied) = SubstitutionJudgement.preferredSubstitute(
      for: .standMixer, among: candidates, memory: memory)
    else {
      Issue.record("expected a silent application")
      return
    }
    // The whisk is the worse stand-in and still wins: the user said so.
    #expect(applied.stand.utensil == .whisk)
  }

  @Test func aRejectedSubstitutionIsNeverOfferedAgain() {
    let memory = [
      SubstitutionVerdict(required: .standMixer, stand: .handMixer, accepted: false, count: 1)
    ]
    guard case .offer(let applied) = SubstitutionJudgement.preferredSubstitute(
      for: .standMixer, among: candidates, memory: memory)
    else {
      Issue.record("expected the next-best offer")
      return
    }
    #expect(applied.stand.utensil == .whisk)
  }

  @Test func rejectingEverythingLeavesNothingToOffer() {
    let memory = [
      SubstitutionVerdict(required: .standMixer, stand: .handMixer, accepted: false),
      SubstitutionVerdict(required: .standMixer, stand: .whisk, accepted: false),
    ]
    #expect(
      SubstitutionJudgement.preferredSubstitute(
        for: .standMixer, among: candidates, memory: memory) == .none)
  }
}

// MARK: - Time parsing

struct RecipeTimeEstimatorTests {

  private func minutes(_ step: String) -> Int? {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: [step])
    guard let first = estimate.steps.first, first.isTimed else { return nil }
    return first.minutes
  }

  @Test func readsPlainDurations() {
    #expect(minutes("Simmer for 20 minutes.") == 20)
    #expect(minutes("Bake 1 hour.") == 60)
    #expect(minutes("Rest for 45 mins.") == 45)
  }

  @Test func takesTheMidpointOfARange() {
    #expect(minutes("Cook for 10-12 minutes.") == 11)
    #expect(minutes("Grill for 4 to 6 minutes.") == 5)
  }

  @Test func readsMixedAndBareFractions() {
    #expect(minutes("Bake for 1 1/2 hours.") == 90)
    #expect(minutes("Boil for 1/2 hour.") == 30)
  }

  @Test func readsWrittenOutDurations() {
    #expect(minutes("Leave for half an hour.") == 30)
    #expect(minutes("Simmer for an hour.") == 60)
  }

  /// "half an hour" also contains "an hour"; taking the largest match without
  /// consuming the longer phrase first would double it.
  @Test func halfAnHourIsNotAnHour() {
    #expect(minutes("Chill for half an hour before serving.") != 60)
  }

  @Test func overnightIsCappedAndUnattended() {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: ["Marinate overnight."])
    #expect(estimate.steps.first?.minutes == RecipeTimeEstimator.overnightMinutes)
    #expect(estimate.steps.first?.isUnattended == true)
    #expect(estimate.activeMinutes == 0)
  }

  @Test func eachSideDoublesTheTime() {
    #expect(minutes("Fry for 4 minutes each side.") == 8)
  }

  /// The doubling belongs to the searing, not to whatever number happens to be
  /// the largest in the sentence. Ten minutes of resting is ten minutes.
  @Test func eachSideDoublesOnlyTheDurationItIsAttachedTo() {
    #expect(minutes("Fry the steaks 3 minutes each side, then rest for 10 minutes.") == 10)
    #expect(minutes("Sear for 2 minutes on each side.") == 4)
    #expect(minutes("Grill 3-4 minutes per side.") == 7)
  }

  /// "Leave" is a verb here. A bay leaf is not a wait — and the estimator used
  /// to draw an hourglass over a step that is nothing but knife work.
  @Test func bayLeavesAreNotWaitingAround() {
    let handsOn = RecipeTimeEstimator.nominalMinutes(
      steps: ["Remove the bay leaves and stir through the cream."])
    #expect(handsOn.steps.first?.isUnattended == false)
    #expect(handsOn.unattendedMinutes == 0)
    let waiting = RecipeTimeEstimator.nominalMinutes(steps: ["Leave for 20 minutes."])
    #expect(waiting.steps.first?.isUnattended == true)
  }

  /// A cadence is not more time.
  @Test func aStirringCadenceDoesNotAddTime() {
    #expect(minutes("Simmer for 20 minutes, stirring every 5 minutes.") == 20)
  }

  @Test func untimedStepsGetASmallAllowanceAndAreFlagged() {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: ["Cook until golden."])
    #expect(estimate.steps.first?.isTimed == false)
    #expect(estimate.steps.first?.minutes == RecipeTimeEstimator.untimedOtherMinutes)
    #expect(estimate.untimedStepCount == 1)
    #expect(estimate.isRough)
  }

  @Test func prepStepsGetTheLargerAllowance() {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: ["Chop the onions."])
    #expect(estimate.steps.first?.minutes == RecipeTimeEstimator.untimedPrepMinutes)
  }

  @Test func sequentialStepsSum() {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: [
      "Chop the onion.",
      "Fry for 10 minutes.",
      "Bake for 30 minutes.",
    ])
    #expect(estimate.totalMinutes == 44)
    #expect(estimate.unattendedMinutes == 30)
    #expect(estimate.activeMinutes == 14)
  }

  @Test func aRecipeWithNoNumbersStillProducesATotal() {
    let estimate = RecipeTimeEstimator.nominalMinutes(
      for: recipe(instructions: ["Mix.", "Cook until done.", "Serve."]))
    #expect(estimate.totalMinutes > 0)
    #expect(estimate.isRough)
  }

  /// A sentence stop used to be flattened to a plain space, which glued two
  /// sentences into one and let the "N hours M minutes" pattern read straight
  /// across the break — and it reported the result as a measured time.
  @Test func aCompoundDurationDoesNotCrossASentenceStop() {
    #expect(minutes("Bake for 1 hour. 30 minutes in, cover with foil.") == 60)
    #expect(minutes("Roast for 2 hours. 15 minutes before the end, add the potatoes.") == 120)
    // A decimal is not the start of a compound: "1.5 hours 10 minutes in"
    // matched at the "5" and reported 310 minutes for a ninety-minute boil.
    #expect(minutes("Boil 1.5 hours 10 minutes in, skim.") == 90)
  }

  @Test func aPunctuationOnlyStepIsNotAStep() {
    #expect(RecipeTimeEstimator.nominalMinutes(steps: ["."]).steps.isEmpty)
    #expect(RecipeTimeEstimator.nominalMinutes(steps: ["***"]).steps.isEmpty)
  }

  /// The untimed allowance used to be flat per step, so the same knife work
  /// cost four minutes or twenty depending only on where the source put its
  /// line breaks.
  @Test func theUntimedAllowanceFollowsHowMuchIsInTheStep() {
    let split = RecipeTimeEstimator.nominalMinutes(steps: [
      "Chop the onions.", "Slice the peppers.", "Dice the carrots.", "Mince the garlic.",
    ])
    let merged = RecipeTimeEstimator.nominalMinutes(steps: [
      "Chop the onions. Slice the peppers. Dice the carrots. Mince the garlic.",
    ])
    #expect(split.totalMinutes == 16)
    #expect(merged.totalMinutes == 16)
    // A decimal is not a sentence break: this is one instruction, not two.
    #expect(
      RecipeTimeEstimator.nominalMinutes(
        steps: ["Roll the dough to 0.5 cm thick and cut into rounds."]
      ).totalMinutes == RecipeTimeEstimator.untimedPrepMinutes)
  }

  /// Unattended is judged on the clause the duration came from, not on the
  /// whole step. One trailing waiting word used to take the entire step off
  /// the hands-on total.
  @Test func oneWaitingWordDoesNotMakeTheWholeStepHandsOff() {
    let frying = RecipeTimeEstimator.nominalMinutes(
      steps: ["Fry the onions for 10 minutes, then set aside."])
    #expect(frying.steps.first?.isUnattended == false)
    #expect(frying.activeMinutes == 10)

    let whisking = RecipeTimeEstimator.nominalMinutes(
      steps: ["Whisk the cream for 5 minutes and chill."])
    #expect(whisking.activeMinutes == 5)

    // The genuine waits still read as waits, including when the duration sits
    // in a trailing fragment of its own.
    let proving = RecipeTimeEstimator.nominalMinutes(
      steps: ["Leave until doubled in size, about 1 hour."])
    #expect(proving.steps.first?.isUnattended == true)
    #expect(proving.activeMinutes == 0)
  }

  /// `RecipeDetail.minutes` was decoded and then read by nothing at all, which
  /// is why a card said "35 min" and the screen it opened said "About 62 min".
  @Test func theRecipesOwnStatedTimeWins() {
    let stated = RecipeTimeEstimator.nominalMinutes(
      for: recipe(instructions: ["Mix.", "Cook until done.", "Serve."], minutes: 45))
    #expect(stated.totalMinutes == 45)
    #expect(stated.isStated)
    #expect(!stated.isRough, "the recipe's own figure is not a guess")
    #expect(stated.steps.reduce(0) { $0 + $1.minutes } == 45, "the breakdown adds up to it")
  }

  /// A stated total almost never counts the overnight soak, so taking it would
  /// turn an eight-hour marinade into a forty-five minute dinner.
  @Test func aStatedTimeDoesNotSwallowAnOvernightWait() {
    let marinade = RecipeTimeEstimator.nominalMinutes(
      for: recipe(
        instructions: ["Marinate overnight.", "Grill for 10 minutes."], minutes: 45))
    #expect(marinade.totalMinutes == RecipeTimeEstimator.overnightMinutes + 10)
    #expect(!marinade.isStated)
  }
}

// MARK: - Learned timing

struct CookTimingModelTests {

  @Test func oneSlowSundayDoesNotDoubleEveryEstimate() {
    var model = CookTimingModel()
    model.record(actualMinutes: 90, nominalMinutes: 45)
    // Raw ratio is 2.0; shrunk by 1/(1+3) it lands a quarter of the way.
    #expect(abs(model.factor - 1.25) < 0.001)
    #expect(model.confidence == .low)
  }

  @Test func itConvergesOnceThereIsEvidence() {
    var model = CookTimingModel()
    for _ in 0..<12 { model.record(actualMinutes: 90, nominalMinutes: 45) }
    #expect(model.factor > 1.6)
    #expect(model.factor <= CookTimingModel.maxFactor)
    #expect(model.confidence == .high)
  }

  @Test func theFactorIsClamped() {
    var model = CookTimingModel()
    for _ in 0..<40 { model.record(actualMinutes: 135, nominalMinutes: 45) }
    #expect(model.factor <= CookTimingModel.maxFactor)
    var quick = CookTimingModel()
    for _ in 0..<40 { quick.record(actualMinutes: 15, nominalMinutes: 45) }
    #expect(quick.factor >= CookTimingModel.minFactor)
  }

  /// The phone left face-up on the counter overnight.
  @Test func absurdDurationsAreDiscarded() {
    var model = CookTimingModel()
    #expect(model.record(actualMinutes: 660, nominalMinutes: 45) == false)
    #expect(model.record(actualMinutes: 0.2, nominalMinutes: 45) == false)
    #expect(model.samples == 0)
    #expect(model.factor == 1)
  }

  @Test func recipeEvidenceOutranksCategoryEvidence() {
    var profile = CookTimingProfile()
    for _ in 0..<6 {
      profile.record(recipeID: "1", category: "Chicken", nominalMinutes: 60, actualMinutes: 30)
    }
    for _ in 0..<6 {
      profile.record(recipeID: "2", category: "Chicken", nominalMinutes: 60, actualMinutes: 120)
    }
    let specific = profile.adjustedMinutes(nominal: 60, recipeID: "1", category: "Chicken")
    #expect(specific.source == .recipe)
    #expect(specific.minutes < 60)

    // A dish never cooked still benefits from the category.
    let borrowed = profile.adjustedMinutes(nominal: 60, recipeID: "99", category: "Chicken")
    #expect(borrowed.source == .category)
    #expect(borrowed.confidence < specific.confidence)
  }

  @Test func categoryEvidenceOutranksTheGlobalFactor() {
    var profile = CookTimingProfile()
    for _ in 0..<4 {
      profile.record(recipeID: "1", category: "Dessert", nominalMinutes: 60, actualMinutes: 90)
    }
    let global = profile.adjustedMinutes(nominal: 60, recipeID: "99", category: "Beef")
    #expect(global.source == .global)
    let category = profile.adjustedMinutes(nominal: 60, recipeID: "99", category: "Dessert")
    #expect(category.source == .category)
  }

  @Test func aFreshProfileChangesNothing() {
    let adjustment = CookTimingProfile().adjustedMinutes(
      nominal: 45, recipeID: "1", category: "Chicken")
    #expect(adjustment.minutes == 45)
    #expect(adjustment.source == .none)
    #expect(adjustment.copy == "About 45 min.")
  }

  @Test func theCopyNamesBothNumbersOnceItHasSomethingToSay() {
    var profile = CookTimingProfile()
    for _ in 0..<8 {
      profile.record(recipeID: "1", category: "Chicken", nominalMinutes: 45, actualMinutes: 60)
    }
    let adjustment = profile.adjustedMinutes(nominal: 45, recipeID: "1", category: "Chicken")
    #expect(adjustment.isMeaningful)
    #expect(adjustment.copy.contains("About 45 min"))
    #expect(adjustment.copy.contains("usually takes you"))
  }
}

// MARK: - The plan

struct CookPlanTests {

  private let searRecipe = recipe(
    instructions: [
      "Sear the chicken in a skillet for 8 minutes.",
      "Add the stock and simmer for 20 minutes.",
    ],
    ingredients: [("chicken breast", "900 g"), ("chicken stock", "500 ml"), ("salt", "1 tsp")]
  )

  /// 900 g of chicken into a 10" skillet is two batches, and two sears take
  /// longer than one.
  @Test func aPanTooSmallForTheRecipeBecomesBatches() {
    let inventory = [
      OwnedUtensil(utensil: .skillet, inches: 10),
      OwnedUtensil(utensil: .stockpot, litres: 6),
      OwnedUtensil(utensil: .measuringSpoons),
    ]
    let plan = CookPlan.build(detail: searRecipe, servings: 4, inventory: inventory)
    guard let note = plan.batches.first(where: { $0.utensil == .skillet }) else {
      Issue.record("expected a batch note for the skillet")
      return
    }
    #expect(note.batches == 2)
    #expect(abs(note.perBatchGrams - 450) < 1)
    #expect(plan.mise.first { $0.name == "chicken breast" }?.perBatchAmount == "450 g")

    let roomy = CookPlan.build(
      detail: searRecipe, servings: 4,
      inventory: [
        OwnedUtensil(utensil: .skillet, inches: 16),
        OwnedUtensil(utensil: .stockpot, litres: 6),
        OwnedUtensil(utensil: .measuringSpoons),
      ])
    #expect(roomy.batches.isEmpty)
    #expect(plan.totalMinutes > roomy.totalMinutes)
  }

  /// A kitchen with nothing in it must still produce a complete, honest brief.
  @Test func anEmptyKitchenStillGetsAWholeBrief() {
    let plan = CookPlan.build(detail: searRecipe, servings: 4, inventory: [])
    #expect(plan.mise.count == 3)
    #expect(!plan.equipment.isEmpty)
    #expect(plan.equipment.allSatisfy { !$0.detail.isEmpty })
    #expect(plan.missingEquipment.count == plan.equipment.count)
    #expect(plan.batches.isEmpty)
    #expect(plan.totalMinutes > 0)
    #expect(!CookNarrator.brief(plan).isEmpty)
  }

  @Test func misePlaceMarksWhatThePantryAlreadyHas() {
    let plan = CookPlan.build(
      detail: searRecipe, servings: 4, inventory: UtensilInventory.basicKitchen(),
      pantry: ["chicken breast", "salt"])
    #expect(plan.mise.first { $0.name == "chicken breast" }?.inPantry == true)
    #expect(plan.mise.first { $0.name == "chicken stock" }?.inPantry == false)
    #expect(plan.missingIngredients.map(\.name) == ["chicken stock"])
  }

  @Test func servingsScaleTheQuantities() {
    let plan = CookPlan.build(detail: searRecipe, servings: 8, inventory: [])
    #expect(plan.scale == 2)
    #expect(plan.mise.first { $0.name == "chicken breast" }?.grams == 1800)
  }

  /// An accepted substitution stretches the clock; one still being offered
  /// does not, because the user has not agreed to it yet.
  @Test func anAcceptedSubstitutionStretchesTheClock() {
    let wokRecipe = recipe(instructions: ["Stir-fry in a wok for 6 minutes."])
    let inventory = [OwnedUtensil(utensil: .skillet, inches: 10)]
    let offered = CookPlan.build(detail: wokRecipe, servings: 4, inventory: inventory)
    #expect(offered.equipmentTimeFactor == 1)
    #expect(offered.pendingDecisions.count == 1)

    let accepted = CookPlan.build(
      detail: wokRecipe, servings: 4, inventory: inventory,
      substitutionMemory: [SubstitutionVerdict(required: .wok, stand: .skillet, accepted: true)])
    #expect(accepted.equipmentTimeFactor > 1)
    #expect(accepted.pendingDecisions.isEmpty)
    #expect(accepted.totalMinutes >= offered.totalMinutes)
  }

  private let stew = recipe(
    instructions: ["Bring to the boil and simmer for 40 minutes."],
    ingredients: [("beef", "1000 g"), ("stock", "1 l"), ("potatoes", "500 g")]
  )

  /// The implied pot resolves to the roomiest thing that does the job. Reading
  /// it as the 2 L saucepan told a kitchen that owns a 6 L stockpot to cook the
  /// stew twice, and doubled the quoted time to go with it.
  /// The personal factor stretches the work, not the wait.
  ///
  /// It used to multiply the whole nominal total, so a cook who is 30% slower
  /// with a knife was told their eight-hour overnight soak would take ten and
  /// a half hours.
  @Test func aSlowCookDoesNotSlowDownTheMarinade() {
    var profile = CookTimingProfile()
    // Four cooks at twice the estimate, so the factor is near its ceiling.
    for _ in 0..<4 {
      profile.record(
        recipeID: "m", category: "Chicken", nominalMinutes: 20, actualMinutes: 40)
    }
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: [
      "Marinate overnight.",
      "Chop the onions.",
      "Fry for 10 minutes.",
    ])
    let adjusted = profile.adjustedMinutes(for: estimate, recipeID: "m", category: "Chicken")
    #expect(estimate.unattendedMinutes == RecipeTimeEstimator.overnightMinutes)
    // The waiting comes through untouched; only the hands-on part grew.
    #expect(adjusted.minutes > estimate.totalMinutes)
    #expect(adjusted.minutes - estimate.unattendedMinutes > estimate.activeMinutes)
    #expect(adjusted.minutes < Int(Double(estimate.totalMinutes) * 1.2))
  }

  /// A dish that is nothing but waiting has no hands-on part to stretch, and
  /// the one-minute floor on the whole-recipe call turned it into 41 minutes.
  @Test func aDishThatIsAllWaitingIsNotToppedUpByAMinute() {
    let estimate = RecipeTimeEstimator.nominalMinutes(
      steps: ["Bring to the boil and simmer for 40 minutes."])
    let adjusted = CookTimingProfile().adjustedMinutes(
      for: estimate, recipeID: nil, category: nil)
    #expect(estimate.activeMinutes == 0)
    #expect(adjusted.minutes == 40)
  }

  @Test func aStewThatFitsTheStockpotIsNotCookedInTwoGoes() {
    let plan = CookPlan.build(
      detail: stew, servings: 4, inventory: UtensilInventory.basicKitchen())
    #expect(plan.batches.isEmpty)
    #expect(plan.totalMinutes == 40)
  }

  /// The pot note is about the pot: "holds about" is the vessel's capacity, and
  /// no placeholder noun gets spliced into the sentence.
  @Test func aPotBatchNoteReadsAsEnglishAndQuotesTheRealCapacity() {
    let plan = CookPlan.build(
      detail: stew, servings: 4, inventory: [OwnedUtensil(utensil: .saucepan, litres: 2)])
    guard let note = plan.batches.first else {
      Issue.record("expected a batch note for the pot")
      return
    }
    #expect(note.ingredient == nil)
    #expect(note.batches == 2)
    #expect(abs(note.usableGrams - 1400) < 1)
    #expect(note.sentence.contains("1.4 kg"))
    #expect(note.sentence.contains("cook it in 2 batches"))
    #expect(!note.sentence.contains("everything"))
  }

  /// A slow stand-in costs the step it stands in on, not the whole evening. A
  /// whisk for a stand mixer is six more minutes of whipping; the hour the oven
  /// spends on its own does not care what whipped the cream.
  @Test func aSlowStandInOnlyStretchesTheStepThatUsesIt() {
    let baking = recipe(instructions: [
      "Whip the cream with a stand mixer for 3 minutes.",
      "Bake for 60 minutes.",
    ])
    let plan = CookPlan.build(
      detail: baking, servings: 4, inventory: [OwnedUtensil(utensil: .whisk)],
      substitutionMemory: [
        SubstitutionVerdict(required: .standMixer, stand: .whisk, accepted: true)
      ])
    #expect(plan.equipmentTimeFactor == 3)
    #expect(plan.totalMinutes == 69)
  }

  @Test func warningsComeFromTheExistingDietaryScreen() {
    let plan = CookPlan.build(
      detail: searRecipe, servings: 4, inventory: [], diets: [.vegetarian])
    #expect(plan.warnings.contains { $0.contains("not vegetarian") })
  }

  @Test func personalPaceMovesTheHeadlineTime() {
    var profile = CookTimingProfile()
    for _ in 0..<10 {
      profile.record(recipeID: "1", category: "Chicken", nominalMinutes: 30, actualMinutes: 60)
    }
    let base = CookPlan.build(detail: searRecipe, servings: 4, inventory: [])
    let personal = CookPlan.build(
      detail: searRecipe, servings: 4, inventory: [], timing: profile)
    #expect(personal.totalMinutes > base.totalMinutes)
    #expect(personal.timing.source == .recipe)
  }
}

// MARK: - The deterministic coach

struct CookNarratorTests {

  private let plan = CookPlan.build(
    detail: recipe(
      instructions: [
        "Chop the garlic.",
        "Fry the chicken in a skillet for 8 minutes.",
      ],
      ingredients: [("garlic", "3 cloves"), ("chicken breast", "400 g")]),
    servings: 4,
    inventory: UtensilInventory.basicKitchen(),
    pantry: ["garlic"]
  )

  @Test func theBriefNamesWhatYouHaveAndWhatYouAreShort() {
    let brief = CookNarrator.brief(plan)
    #expect(brief.contains("garlic"))
    #expect(brief.contains("chicken breast"))
    #expect(brief.lowercased().contains("short"))
  }

  @Test func itAnswersHowMuchFromThePlan() {
    let answer = CookNarrator.answer("how much chicken breast do I need?", plan: plan)
    #expect(answer.contains("400"))
  }

  @Test func itAnswersWhatIsNext() {
    let answer = CookNarrator.answer("what next?", plan: plan, currentStep: 0)
    #expect(answer.contains("Step 2"))
  }

  @Test func itAnswersEquipmentQuestions() {
    let answer = CookNarrator.answer("what do I need?", plan: plan)
    #expect(!answer.isEmpty)
    #expect(answer.lowercased().contains("skillet") || answer.lowercased().contains("knife"))
  }

  /// The floor has to admit what it does not know rather than guess.
  @Test func itSaysPlainlyWhenItCannotAnswer() {
    let answer = CookNarrator.answer("is my grandmother proud of me?", plan: plan)
    #expect(answer.contains("I can only answer from this recipe"))
  }

  @Test func theModelOnlyEverSeesThePlan() {
    let context = CookNarrator.context(plan)
    #expect(context.contains("400 g chicken breast"))
    #expect(context.contains("Timing:"))
  }

  /// The model is only ever allowed to rephrase. The instructions say so, and
  /// this is the test that notices if someone loosens them.
  @Test func theModelIsToldNotToInvent() {
    let instructions = CookCoach.instructions(for: plan)
    #expect(instructions.contains(plan.title))
    #expect(instructions.lowercased().contains("never invent"))
    #expect(instructions.lowercased().contains("say you do not know"))
  }

  /// The instructions are frozen into the session at `prepare()` time, so
  /// nothing that a tap on the servings stepper can change may appear in them —
  /// otherwise the standing instruction says four while the context says eight.
  @Test func theInstructionsFreezeNothingSecondThoughtsCanChange() {
    let dish = recipe(
      instructions: ["Chop the garlic."], ingredients: [("garlic", "3 cloves")])
    let four = CookPlan.build(detail: dish, servings: 4, inventory: [])
    let eight = CookPlan.build(detail: dish, servings: 8, inventory: [])
    #expect(CookCoach.instructions(for: four) == CookCoach.instructions(for: eight))
    // The count still reaches the model — once, from the per-request context.
    #expect(CookNarrator.context(eight).contains("8 servings"))
  }
}

// MARK: - The coach

@MainActor
struct CookCoachTests {

  private let plan = CookPlan.build(
    detail: recipe(
      instructions: [
        "Chop the garlic.",
        "Fry the chicken in a skillet for 8 minutes.",
      ],
      ingredients: [("garlic", "3 cloves"), ("chicken breast", "400 g")]),
    servings: 4,
    inventory: UtensilInventory.basicKitchen()
  )

  /// The ask box is used mid-cook, which is the only time "what next?" means
  /// anything. Answering it from step zero is answering a different question.
  @Test func theAskBoxAnswersFromWhereTheCookActuallyIs() async {
    let coach = CookCoach(plan: plan)
    #expect(await coach.answer("what next?", currentStep: 0).contains("Step 2"))
    #expect(await coach.answer("how long?", currentStep: 1).contains("8 min"))
  }

  /// A model that has refused three times running is not going to start
  /// working. Staying on `.appleIntelligence` leaves the UI rendering a model-only card
  /// that now holds a verbatim copy of the cards above it.
  @Test func theCoachStopsClaimingAModelThatNeverAnswers() {
    let coach = CookCoach(plan: plan, backend: .appleIntelligence)
    for _ in 0..<CookCoach.failuresBeforeGivingUp { coach.noteModelFailure() }
    #expect(coach.backend == .deterministic)
    #expect(coach.backendNote != nil)
  }

  /// One bad answer among good ones is not a broken model.
  @Test func anOccasionalFailureDoesNotLoseTheModel() {
    let coach = CookCoach(plan: plan, backend: .appleIntelligence)
    coach.noteModelFailure()
    coach.noteModelFailure()
    coach.noteModelSuccess()
    coach.noteModelFailure()
    #expect(coach.backend == .appleIntelligence)
  }
}
