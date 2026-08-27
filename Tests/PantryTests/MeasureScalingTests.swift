import Foundation
import Testing

@testable import Cookery

/// Portion scaling and metric conversion.
///
/// The user's report was two sentences: "When I change the portions everything
/// does not change. Most changes do not have metrics." Both halves were true,
/// and both were mostly a parsing failure — a measure the parser could not
/// read came back unscaled and unconverted, and the parser could only read
/// "2 cups". So most of what follows is the shapes real recipes are written
/// in, and the rest is the two rules that must not move: an amount nobody
/// wrote is never invented, and a number in a kitchen is never wrong.
struct MeasureParsingTests {

  // MARK: - Shapes the old parser could not read

  @Test func unicodeFractionsAreAmounts() {
    #expect(IngredientMeasure.parse("½ cup").amount == 0.5)
    #expect(IngredientMeasure.parse("¼ tsp").amount == 0.25)
    #expect(IngredientMeasure.parse("¾ cup").unit == "cup")
    let twoThirds = IngredientMeasure.parse("⅔ cup").amount ?? 0
    #expect(abs(twoThirds - 2.0 / 3.0) < 0.0001)
  }

  @Test func mixedNumbersReadBothWays() {
    // Closed up, which is how a scraper hands it over, and spaced, which is
    // how a person types it.
    #expect(IngredientMeasure.parse("1½ cups").amount == 1.5)
    #expect(IngredientMeasure.parse("1 1/2 cups").amount == 1.5)
    #expect(IngredientMeasure.parse("1½ cups").unit == "cups")
    #expect(IngredientMeasure.parse("2¼ cups").amount == 2.25)
  }

  @Test func rangesQuoteTheSmallerEnd() {
    // The low end everywhere, so a range never over-buys or over-deducts.
    // The full range still reaches the reader — see `aRangeKeepsItsShape`.
    for measure in ["2-3 tbsp", "2 to 3 tbsp", "2–3 tbsp"] {
      #expect(IngredientMeasure.parse(measure).amount == 2)
      #expect(IngredientMeasure.parse(measure).unit == "tbsp")
    }
  }

  @Test func wordNumbersCount() {
    #expect(IngredientMeasure.parse("one large onion").amount == 1)
    #expect(IngredientMeasure.parse("one large onion").unit == "onion")
    #expect(IngredientMeasure.parse("half an onion").amount == 0.5)
    #expect(IngredientMeasure.parse("half an onion").unit == "onion")
    #expect(IngredientMeasure.parse("two cloves garlic").amount == 2)
    #expect(IngredientMeasure.parse("two cloves garlic").unit == "cloves")
  }

  /// "a" is not a number. It reads as one, but nothing in the text says how
  /// much, and the pantry deduction and the shopping list both key off
  /// `amount` — so inventing a 1 here spends salt nobody measured.
  @Test func anArticleIsNotAWrittenAmount() {
    #expect(IngredientMeasure.parse("a pinch").amount == nil)
    #expect(IngredientMeasure.parse("a pinch").unit == "pinch")
    #expect(IngredientMeasure.parse("a handful of parsley").amount == nil)
    #expect(IngredientMeasure.parseDetailed("a pinch").impliedAmount == 1)
  }

  @Test func aUnitGluedToItsNumberIsStillAUnit() {
    #expect(IngredientMeasure.parse("200g").amount == 200)
    #expect(IngredientMeasure.parse("200g").unit == "g")
    #expect(IngredientMeasure.parse("5ml vanilla").unit == "ml")
    #expect(IngredientMeasure.toGrams(name: "flour", measure: "200g") == 200)
  }

  @Test func trailingQualifiersAreNotUnits() {
    #expect(IngredientMeasure.parse("2 large onions").unit == "onions")
    #expect(IngredientMeasure.parse("3 cloves garlic, minced").unit == "cloves")
    #expect(IngredientMeasure.parse("1 heaped tbsp").unit == "tbsp")
  }

  /// The measures with no number in them at all still parse the way they
  /// always did, because `PantryStore.deduction` reads a nil amount as "leave
  /// this row alone".
  @Test func unmeasuredLinesStayUnmeasured() {
    #expect(IngredientMeasure.parse("to taste").amount == nil)
    #expect(IngredientMeasure.parse("").amount == nil)
    #expect(IngredientMeasure.parse("   ").unit == nil)
    #expect(IngredientMeasure.parse("for dusting").amount == nil)
  }

  /// The fix this file must not undo: whitespace splitting made the unit "fl",
  /// so every fluid ounce in the corpus converted to nothing.
  @Test func fluidOuncesAreStillOneUnit() {
    #expect(IngredientMeasure.parse("4 fl oz").unit == "fl oz")
    let grams = IngredientMeasure.toGrams(name: "milk", measure: "4 fl oz")
    #expect((grams ?? 0) > 100 && (grams ?? 0) < 140)
  }

  @Test func anAbsurdMeasureDoesNotTrap() {
    for measure in ["1e400 g", "1e30 cups", "99999999999999999999999 ml", "0 cups", "-2 cups"] {
      _ = IngredientMeasure.parse(measure)
      _ = IngredientMeasure.scaled(measure, by: 6)
      _ = IngredientMeasure.scaledMeasure(name: "flour", measure: measure, by: 6)
    }
  }
}

// MARK: - How an amount is written back

struct PrettyAmountTests {

  @Test func simpleFractionsGetTheirOwnCharacter() {
    #expect(NumberText.pretty(0.5) == "½")
    #expect(NumberText.pretty(1.5) == "1½")
    #expect(NumberText.pretty(0.25) == "¼")
    #expect(NumberText.pretty(2.25) == "2¼")
    #expect(NumberText.pretty(0.75) == "¾")
    #expect(NumberText.pretty(0.125) == "⅛")
    #expect(NumberText.pretty(0.375) == "⅜")
    #expect(NumberText.pretty(1.0 / 3.0) == "⅓")
    #expect(NumberText.pretty(2.0 / 3.0) == "⅔")
  }

  @Test func wholeNumbersStayWhole() {
    #expect(NumberText.pretty(3) == "3")
    #expect(NumberText.pretty(1) == "1")
    #expect(NumberText.pretty(12) == "12")
    // Within 4%, so it is the number the cook meant.
    #expect(NumberText.pretty(1.99) == "2")
  }

  /// The point of the tolerance: 0.7 is not two thirds and is not three
  /// quarters, and printing either is a worse lie than printing 0.7.
  @Test func anAmountWithNoSimpleFractionPrintsAsADecimal() {
    #expect(NumberText.pretty(0.7) == "0.7")
    #expect(NumberText.pretty(0.6) == "0.6")
  }

  /// No measuring set has a sixth. 1.2 is what a five-serving recipe scaled to
  /// six gives you, and it used to print "1⅙ cups".
  @Test func sixthsAreNotOfferedBecauseNoKitchenHasOne() {
    #expect(NumberText.pretty(1.2) == "1.2")
    #expect(NumberText.pretty(1.0 / 6.0) == "0.2")
    #expect(NumberText.pretty(5.0 / 6.0) == "0.8")
    // The fractions a kitchen does have are untouched.
    #expect(NumberText.pretty(1.5) == "1½")
    #expect(NumberText.pretty(1.0 / 3.0) == "⅓")
    #expect(NumberText.pretty(0.125) == "⅛")
  }

  /// Above twenty of anything an eighth is below what a kitchen measures.
  @Test func largeAmountsRoundToWholeUnits() {
    #expect(NumberText.pretty(465.5) == "466")
    #expect(NumberText.pretty(37.5) == "38")
  }

  @Test func nonsenseIsDashedOutRatherThanGuessedAt() {
    #expect(NumberText.pretty(.infinity) == "—")
    #expect(NumberText.pretty(.nan) == "—")
  }

  @Test func pluralsAgreeWithTheirAmount() {
    #expect(Plural.agreeing("cups", with: 1) == "cup")
    #expect(Plural.agreeing("cup", with: 2) == "cups")
    #expect(Plural.agreeing("pinch", with: 3) == "pinches")
    #expect(Plural.agreeing("leaf", with: 2) == "leaves")
    #expect(Plural.agreeing("cherry", with: 2) == "cherries")
    #expect(Plural.agreeing("potato", with: 2) == "potatoes")
    // Abbreviations never take an "s", however many there are.
    #expect(Plural.agreeing("g", with: 200) == "g")
    #expect(Plural.agreeing("tbsp", with: 3) == "tbsp")
    #expect(Plural.agreeing("oz", with: 5) == "oz")
    // The recipe's own capitals survive.
    #expect(Plural.agreeing("Cups", with: 1) == "Cup")
  }
}

// MARK: - Scaling a measure

struct MeasureScalingTests {

  private func display(_ name: String, _ measure: String, _ factor: Double) -> String {
    IngredientMeasure.scaledMeasure(name: name, measure: measure, by: factor).display
  }

  @Test func everythingWithANumberInItScales() {
    #expect(display("flour", "2 cups", 1.5) == "3 cups")
    #expect(display("flour", "1½ cups", 2) == "3 cups")
    #expect(display("milk", "1 cup", 1.5) == "1½ cups")
    #expect(display("olive oil", "1 tbsp", 3) == "3 tbsp")
    #expect(display("flour", "200g", 2) == "400g")
  }

  @Test func aRangeKeepsItsShape() {
    #expect(display("olive oil", "2-3 tbsp", 2) == "4-6 tbsp")
    #expect(display("olive oil", "2 to 3 tbsp", 2) == "4 to 6 tbsp")
  }

  /// Counts come out whole. A cook cannot use four and a half cloves, and a
  /// noun that disagrees with its number reads as a bug on the screen.
  @Test func countsRoundAndAgree() {
    #expect(display("garlic", "3 cloves", 1.5) == "5 cloves")
    #expect(display("egg", "2 eggs", 0.5) == "1 egg")
    #expect(display("onion", "2 large onions", 0.5) == "1 large onion")
    #expect(display("onion", "one large onion", 2) == "2 large onions")
    #expect(display("onion", "half an onion", 2) == "1 onion")
  }

  /// Below one, a count keeps its fraction: half an onion is a real
  /// instruction and rounding it up doubles the onion.
  @Test func halfAnOnionStaysHalfAnOnion() {
    #expect(display("onion", "1 onion", 0.5) == "½ onion")
  }

  @Test func everythingAroundTheNumberIsLeftAlone() {
    #expect(display("flour", "2 cups (sifted)", 1.5) == "3 cups (sifted)")
    #expect(display("garlic", "3 cloves garlic, minced", 2) == "6 cloves garlic, minced")
    #expect(display("flour", "1 cup plus 2 tbsp", 2) == "2 cups plus 4 tbsp")
  }

  @Test func aVagueAmountStillFollowsTheStepper() {
    #expect(display("salt", "a pinch", 2) == "2 pinches")
    #expect(display("parsley", "a handful", 3) == "3 handfuls")
    // At the recipe's own size nothing is rewritten at all.
    #expect(display("salt", "a pinch", 1) == "a pinch")
  }

  @Test func nothingToScaleMeansNothingChanges() {
    #expect(display("salt", "to taste", 2) == "to taste")
    #expect(display("flour", "for dusting", 2) == "for dusting")
    #expect(display("flour", "", 2) == "")
  }

  /// The legacy entry point, which `RegressionTests` pins and half the app
  /// still calls. An amount the recipe did not write must come back exactly
  /// as it went in.
  @Test func theLegacyScalerLeavesUnwrittenAmountsAlone() {
    #expect(IngredientMeasure.scaled("a pinch", by: 2) == "a pinch")
    #expect(IngredientMeasure.scaled("to taste", by: 4) == "to taste")
    #expect(IngredientMeasure.scaled("2 cups", by: 1.5) == "3 cups")
    #expect(IngredientMeasure.scaled("1 tbsp", by: 2) == "2 tbsp")
  }

  @Test func scalingByOneIsTheIdentity() {
    for measure in ["2 cups", "a pinch", "3 cloves garlic", "1½ tsp", "2-3 tbsp", ""] {
      #expect(IngredientMeasure.scaled(measure, by: 1) == measure)
      #expect(display("flour", measure, 1) == measure)
    }
  }

  /// What one screen writes, the other screen has to be able to read: the
  /// grocery list adds two scaled measures together by parsing them back.
  @Test func aScaledMeasureParsesBackToItsOwnAmount() {
    let scaled = display("milk", "1 cup", 1.5)
    #expect(IngredientMeasure.parse(scaled).amount == 1.5)
    #expect(IngredientMeasure.parse(scaled).unit == "cups")
  }

  @Test func aNameCarryingTheCountScalesToo() {
    #expect(IngredientMeasure.scaledName("2 eggs", by: 2) == "4 eggs")
    #expect(IngredientMeasure.scaledName("Chicken breast", by: 2) == "Chicken breast")
    // A number that says what the thing IS rather than how much of it there
    // is. Doubling the portions must not ask for 4% milk.
    #expect(IngredientMeasure.scaledName("2% milk", by: 2) == "2% milk")
  }

  /// `Parsed.unit` is only "the first token after the number that is not a
  /// qualifier", which on a real corpus line is as often "x", "14" or "400g"
  /// as it is a unit. Putting an "s" on whatever landed there wrote nonsense
  /// onto the recipe screen, the mise en place and the shared grocery list —
  /// every line here is a confirmed output of the old rule.
  @Test func onlyARealUnitWordIsPluralised() {
    #expect(display("chopped tomatoes", "1 x 400g can", 2) == "2 x 400g cans")
    #expect(display("chopped tomatoes", "2 x 400g tins", 2) == "4 x 400g tins")
    #expect(display("chopped tomatoes", "1 (14 ounce) can", 2) == "2 (14 ounce) cans")
    #expect(display("chopped tomatoes", "1 400g tin", 2) == "2 400g tins")
    #expect(display("butter", "50g/2oz", 2) == "100g/2oz")
    #expect(display("garlic", "2 garlic cloves", 2) == "4 garlic cloves")
    // "cinnamon" is a word and it is not the unit, and nothing on the line
    // says "stick" is either. Left alone is not perfect English; "2 cinnamons
    // stick" was not English at all.
    #expect(display("cinnamon", "1 cinnamon stick", 2) == "2 cinnamon stick")
  }

  /// The other half of the same root cause. With "x" read as the unit the
  /// conversion fell through to what one tomato weighs, so two 400 g tins came
  /// out at "about 240 g" — and with "Lead with metric" on, that wrong figure
  /// is the line the cook reads first.
  @Test func aPackSizeIsMultipliedByItsCount() {
    let tins = IngredientMeasure.scaledMeasure(
      name: "chopped tomatoes", measure: "1 x 400g can", by: 2)
    #expect(tins.metric == "800 g")
    #expect(tins.grams == 800)
    #expect(IngredientMeasure.scaledMeasure(
      name: "chopped tomatoes", measure: "2 x 400g tins", by: 2).metric == "1.6 kg")
    #expect(IngredientMeasure.scaledMeasure(
      name: "chopped tomatoes", measure: "1 400g tin", by: 2).metric == "800 g")
    // 2 x 14 oz, which is what the line says, not the weight of one tomato.
    #expect(IngredientMeasure.scaledMeasure(
      name: "chopped tomatoes", measure: "1 (14 ounce) can", by: 2).metric == "795 g")
    // The pack size itself is not scaled: two tins are still 400 g each.
    #expect(IngredientMeasure.parse("2 x 400g tins").unit == "tins")
    #expect(IngredientMeasure.parse("2 x 400g tins").amount == 2)
  }

  /// The name is scaled and handed back with the measure, so a screen cannot
  /// draw one and the metric worked out from the other: `scaledMeasure` reads
  /// the count out of the name when the measure column is empty, and the row
  /// read "2 eggs ... about 200 g".
  @Test func theNameComesBackScaledWithTheRest() {
    let eggs = IngredientMeasure.scaledMeasure(name: "2 eggs", measure: "", by: 2)
    #expect(eggs.name == "4 eggs")
    #expect(eggs.metric == "about 200 g")
    #expect(eggs.display == "")
    // A name with no count in it is handed back exactly as the recipe wrote it.
    let flour = IngredientMeasure.scaledMeasure(name: "Plain flour", measure: "2 cups", by: 2)
    #expect(flour.name == "Plain flour")
    #expect(flour.display == "4 cups")
  }
}

// MARK: - Metric

struct MetricConversionTests {

  private func metric(_ name: String, _ measure: String, _ factor: Double = 1) -> String? {
    IngredientMeasure.scaledMeasure(name: name, measure: measure, by: factor).metric
  }

  private func grams(_ name: String, _ measure: String, _ factor: Double = 1) -> Double? {
    IngredientMeasure.scaledMeasure(name: name, measure: measure, by: factor).grams
  }

  /// A cup of water is 240 ml and a cup of flour is 127 g. The unit is the
  /// same in both; the food is what decides.
  @Test func volumeStaysVolumeForLiquids() {
    #expect(metric("water", "1 cup") == "240 ml")
    #expect(metric("milk", "1 cup") == "240 ml")
    #expect(metric("olive oil", "2 tbsp") == "30 ml")
    #expect(metric("chicken stock", "1 cup", 1.5) == "360 ml")
  }

  @Test func volumeBecomesWeightForSolids() {
    let flour = metric("flour", "1 cup") ?? ""
    #expect(flour.hasSuffix(" g"))
    #expect(flour.hasPrefix("about "))
    #expect(abs((grams("flour", "1 cup") ?? 0) - 127.2) < 0.5)
    #expect((grams("sugar", "1 cup") ?? 0) > 150)
  }

  /// An ingredient nothing is known about takes the honest answer, not a
  /// weight worked out from a density of one that was never measured. The
  /// name is invented on purpose: it has to miss every table there is.
  @Test func anUnknownIngredientKeepsItsVolume() {
    #expect(metric("zorbleaf", "2 tbsp") == "30 ml")
  }

  @Test func thingsYouCountHaveATypicalWeight() {
    #expect(grams("egg", "2") == 100)
    #expect(grams("garlic", "3 cloves") == 15)
    #expect(grams("bread", "2 slices") == 70)
    #expect(grams("butter", "1 stick") == 113)
    #expect(grams("celery", "1 stick") == 40)
    #expect(grams("chopped tomatoes", "1 can") == 400)
    #expect(grams("onion", "2 large onions") == 300)
    #expect(metric("onion", "2 large onions") == "about 300 g")
  }

  /// The same word, two foods, two very different answers. Reading the piece
  /// word alone gets one of them out by nearly three times.
  @Test func thePieceWordIsNotEnoughOnItsOwn() {
    #expect(grams("butter", "1 stick") != grams("celery", "1 stick"))
  }

  @Test func vagueAmountsGetAUsableNumber() {
    #expect(metric("salt", "a pinch") == "about 0.4 g")
    #expect(metric("parsley", "a handful") == "about 30 g")
    #expect(metric("butter", "a knob") == "about 15 g")
  }

  /// "to taste" means the cook decides. A number here would be invented.
  @Test func someLinesCorrectlyHaveNoMetricAtAll() {
    #expect(metric("salt", "to taste") == nil)
    #expect(metric("flour", "for dusting") == nil)
    #expect(metric("love", "a sprinkling") == nil)
  }

  /// A line already written in metric does not need the same sentence twice.
  @Test func aMetricLineIsNotConvertedToItself() {
    #expect(metric("flour", "200 g") == nil)
    #expect(metric("milk", "500 ml") == nil)
    #expect(grams("flour", "200 g") == 200)
  }

  @Test func figuresRoundToWhatAKitchenCanUse() {
    #expect(MeasureConversion.gramsText(0.42, approximate: true) == "about 0.4 g")
    #expect(MeasureConversion.gramsText(24.6, approximate: false) == "25 g")
    #expect(MeasureConversion.gramsText(382, approximate: false) == "380 g")
    #expect(MeasureConversion.gramsText(1500, approximate: false) == "1.5 kg")
    #expect(MeasureConversion.millilitersText(240, approximate: false) == "240 ml")
    #expect(MeasureConversion.millilitersText(1500, approximate: false) == "1.5 L")
    // Never "0 g": an amount too small to round to is no figure at all.
    #expect(MeasureConversion.gramsText(0, approximate: false) == nil)
    #expect(MeasureConversion.gramsText(0.0001, approximate: false) == nil)
    #expect(MeasureConversion.millilitersText(0, approximate: false) == nil)
  }

  @Test func theMetricFigureFollowsTheStepper() {
    #expect(metric("water", "1 cup", 2) == "480 ml")
    #expect(grams("egg", "2 eggs", 1.5) == 150)
  }

  /// `PantryStore.unitFamily` asks `toGrams` whether a unit has a weight, and
  /// answers "these two rows are the same kind of thing" with it. A container
  /// word that suddenly has a weight stops "2 cans" merging with "1 can" and
  /// starts subtracting invented amounts off counted pantry rows.
  @Test func toGramsStillRefusesTheCountedUnits() {
    #expect(IngredientMeasure.toGrams(name: "garlic", measure: "3 cloves") == nil)
    #expect(IngredientMeasure.toGrams(name: "bread", measure: "2 slices") == nil)
    #expect(IngredientMeasure.toGrams(name: "tomatoes", measure: "1 can") == nil)
    #expect(IngredientMeasure.toGrams(name: "butter", measure: "1 stick") == nil)
    #expect(IngredientMeasure.toGrams(name: "milk", measure: "1 carton") == nil)
    #expect(IngredientMeasure.toGrams(name: "eggs", measure: "1 items") == nil)
  }

  /// The coverage it does gain, which the mise en place and the pantry
  /// arithmetic both get for free.
  @Test func toGramsReadsTheShapesItUsedToMiss() {
    #expect(IngredientMeasure.toGrams(name: "water", measure: "1 1/2 cups") == 360)
    #expect(IngredientMeasure.toGrams(name: "water", measure: "1½ cups") == 360)
    #expect(IngredientMeasure.toGrams(name: "water", measure: "1 pint") == 473)
    #expect((IngredientMeasure.toGrams(name: "salt", measure: "2 pinches") ?? 0) > 0)
    #expect(IngredientMeasure.toGrams(name: "water", measure: "1 cup") == 240)
  }
}

// MARK: - The method text

struct StepTextScalingTests {

  @Test func amountsInProseFollowTheIngredientList() {
    #expect(
      StepTextScaler.scaled("Sift the 2 cups of flour.", by: 1.5) == "Sift the 3 cups of flour.")
    #expect(StepTextScaler.scaled("Add 1 tbsp of oil.", by: 3) == "Add 3 tbsp of oil.")
    #expect(StepTextScaler.scaled("Stir in 1/2 cup of milk.", by: 2) == "Stir in 1 cup of milk.")
    #expect(StepTextScaler.scaled("Weigh out 200g of butter.", by: 2) == "Weigh out 400g of butter.")
    #expect(StepTextScaler.scaled("Use 2-3 tbsp of oil.", by: 2) == "Use 4-6 tbsp of oil.")
  }

  /// Every one of these is a number in a method that must never move, and
  /// every one of them sits exactly where an amount would.
  @Test func temperaturesAreNeverScaled() {
    let hot = "Preheat the oven to 180C, or 350 F, gas mark 4."
    #expect(StepTextScaler.scaled(hot, by: 2) == hot)
    #expect(StepTextScaler.scaled("Heat to 200 degrees.", by: 2) == "Heat to 200 degrees.")
    #expect(StepTextScaler.scaled("Bake at 180°C.", by: 3) == "Bake at 180°C.")
  }

  @Test func durationsAreNeverScaled() {
    let slow = "Simmer for 20 minutes, then rest 1 hour and chill 2 days."
    #expect(StepTextScaler.scaled(slow, by: 2) == slow)
    #expect(StepTextScaler.scaled("Leave overnight, about 8 hrs.", by: 2)
      == "Leave overnight, about 8 hrs.")
  }

  @Test func panSizesAndOrdinalsAndYearsAreNeverScaled() {
    for step in [
      "Bake in a 9-inch tin.", "Use a 23cm cake tin.", "Roll to 5 mm thick.",
      "Return to step 3.", "On the 2nd rise, knock it back.", "A 1950s method.",
      "Reduce by 50%.", "Use a 9 x 13 dish.", "Serves 4.",
    ] {
      #expect(StepTextScaler.scaled(step, by: 2) == step)
    }
  }

  /// Without the ingredient list a bare count is left alone: in prose it is
  /// as likely to be a tin size as an amount. With it, the noun vouches for
  /// the number.
  @Test func bareCountsNeedTheIngredientListToVouchForThem() {
    #expect(StepTextScaler.scaled("Beat 2 eggs.", by: 2) == "Beat 2 eggs.")
    #expect(
      StepTextScaler.scaled("Beat 2 eggs.", by: 2, ingredients: ["Eggs"]) == "Beat 4 eggs.")
    #expect(
      StepTextScaler.scaled("Beat 1 egg.", by: 2, ingredients: ["Eggs"]) == "Beat 2 eggs.")
    // A noun the recipe does not use is still not vouched for.
    #expect(
      StepTextScaler.scaled("Cut 3 onions.", by: 2, ingredients: ["Eggs"]) == "Cut 3 onions.")
  }

  @Test func scalingByOneChangesNothing() {
    let step = "Add 2 cups of flour and bake for 30 minutes at 180C."
    #expect(StepTextScaler.scaled(step, by: 1) == step)
    #expect(StepTextScaler.scaled(step, by: 0) == step)
    #expect(StepTextScaler.scaled(step, by: .nan) == step)
    #expect(StepTextScaler.scaled(steps: [step], by: 1) == [step])
  }

  @Test func theArrayFormScalesEveryStep() {
    let steps = ["Add 2 cups of flour.", "Bake for 20 minutes."]
    let scaled = StepTextScaler.scaled(steps: steps, by: 2)
    #expect(scaled == ["Add 4 cups of flour.", "Bake for 20 minutes."])
  }

  @Test func casingAndPunctuationSurvive() {
    #expect(
      StepTextScaler.scaled("Add 1 Cup of stock, slowly.", by: 2)
        == "Add 2 Cups of stock, slowly.")
  }
}

// MARK: - What to scale from

struct BaseServingsTests {

  private func recipe(servings: Int?) -> RecipeDetail {
    RecipeDetail(
      id: "1", name: "Dish", category: "Misc", area: "",
      instructions: "Cook it.", thumbnailURL: nil, youtubeURL: nil, tags: [],
      ingredients: [RecipeIngredient(name: "Flour", measure: "2 cups")],
      servings: servings)
  }

  @Test func aRecipeThatSaysItsYieldIsScaledFromIt() {
    #expect(recipe(servings: 2).baseServings == 2)
    #expect(recipe(servings: 6).baseServings == 6)
  }

  /// Four stays the fallback, because a recipe that says nothing still has to
  /// be assumed to feed somebody.
  @Test func aRecipeThatSaysNothingFallsBackToFour() {
    #expect(recipe(servings: nil).baseServings == CookPlan.assumedServings)
    #expect(recipe(servings: nil).baseServings == 4)
  }

  /// The yield comes out of scraped text, so it can say anything at all.
  @Test func anImpossibleYieldIsNotDividedBy() {
    #expect(recipe(servings: 0).baseServings == 4)
    #expect(recipe(servings: -3).baseServings == 4)
    #expect(recipe(servings: 5000).baseServings == 100)
  }

  @Test func theYieldSurvivesTheLegacyJsonShape() {
    let raw: [String: Any?] = [
      "idMeal": "9", "strMeal": "Dish", "strServings": "2", "strMinutes": "45",
      "strInstructions": "Cook it.",
    ]
    let detail = RecipeDetail(from: raw)
    #expect(detail.servings == 2)
    #expect(detail.minutes == 45)
    #expect(detail.baseServings == 2)
  }

  @Test func aMissingOrUnreadableYieldIsNil() {
    let raw: [String: Any?] = ["idMeal": "9", "strMeal": "Dish", "strServings": ""]
    let detail = RecipeDetail(from: raw)
    #expect(detail.servings == nil)
    #expect(detail.minutes == nil)
    #expect(RecipeDetail.wholeNumber("Serves 6") == 6)
    #expect(RecipeDetail.wholeNumber("4-6") == 4)
    #expect(RecipeDetail.wholeNumber("about 45 minutes") == 45)
    #expect(RecipeDetail.wholeNumber("plenty") == nil)
    #expect(RecipeDetail.wholeNumber(nil) == nil)
    #expect(RecipeDetail.wholeNumber(8) == 8)
  }

  /// Recipes saved to disk before the yield existed have no such key. An
  /// optional decodes a missing key as nil; anything stricter would empty a
  /// user's saved recipes on update.
  @Test func recipesSavedBeforeTheYieldExistedStillDecode() throws {
    let old = """
      {"id":"7","name":"Old Dish","category":"Side","area":"","instructions":"Cook.",
       "tags":[],"ingredients":[{"name":"Flour","measure":"2 cups"}]}
      """
    let detail = try JSONDecoder().decode(RecipeDetail.self, from: Data(old.utf8))
    #expect(detail.servings == nil)
    #expect(detail.baseServings == 4)
    #expect(detail.ingredients.count == 1)
  }

  /// The whole point of the base: at four servings a recipe written for two
  /// has to double, and it used to stay exactly as written.
  @Test func aRecipeForTwoDoublesWhenFourAreEating() {
    let dish = recipe(servings: 2)
    let scale = 4.0 / dish.baseServings
    #expect(scale == 2)
    #expect(
      IngredientMeasure.scaledMeasure(name: "Flour", measure: "2 cups", by: scale).display
        == "4 cups")
  }
}


// MARK: - Imperial

/// The other half of the measurement setting. `MeasureConversion` could only
/// ever convert *to* metric, so a US cook with the setting switched on read
/// grams either way.
struct ImperialConversionTests {
  private func imperial(_ name: String, _ measure: String) -> String? {
    IngredientMeasure.scaledMeasure(name: name, measure: measure, by: 1, system: .imperial).metric
  }

  @Test func gramsBecomeOuncesAndPounds() {
    #expect(imperial("cheddar cheese", "375 g") == "13 oz")
    #expect(imperial("flour", "1 kg") == "2¼ lb")
  }

  /// 250 ml is 1.0417 cups, which `NumberText.pretty` correctly refuses to
  /// call one — and then printed as "1.0 cups", plural, for a single cup.
  /// Nobody owns a 1.0417 measure, so the figure is snapped first.
  @Test func millilitresBecomeCupsAKitchenCanMeasure() {
    #expect(imperial("milk", "250 ml") == "1 cup")
    // 500 ml really is a shade over two cups, and an eighth is the smallest
    // thing a cup set can show.
    #expect(imperial("water", "500 ml") == "2⅛ cups")
    #expect(imperial("stock", "1 l") == "1 quart")
  }

  @Test func smallVolumesFallBackToSpoons() {
    #expect(imperial("vanilla", "15 ml") == "1 tbsp")
    #expect(imperial("vanilla", "5 ml") == "1 tsp")
  }

  /// Under Metric — and under As written, whose second line is also metric —
  /// a recipe already in grams needs nothing underneath it. Under Imperial
  /// that is exactly the row that wants an ounce figure, and the check this
  /// replaced suppressed it.
  @Test func aRecipeAlreadyInGramsStillGetsItsOunces() {
    #expect(
      IngredientMeasure.scaledMeasure(
        name: "flour", measure: "200 g", by: 1, system: .metric).metric == nil)
    #expect(
      IngredientMeasure.scaledMeasure(
        name: "flour", measure: "200 g", by: 1, system: .asWritten).metric == nil)
    #expect(imperial("flour", "200 g") == "7 oz")
  }

  /// The other direction: a recipe written in cups says nothing new under
  /// Imperial, and still gets its metric line under the other two.
  @Test func aRecipeAlreadyInCupsSaysNothingTwice() {
    #expect(imperial("flour", "2 cups") == nil)
    #expect(
      IngredientMeasure.scaledMeasure(
        name: "flour", measure: "2 cups", by: 1, system: .metric).metric != nil)
  }

  @Test func anAmountTooSmallToSpellHasNoImperialFigure() {
    #expect(MeasureConversion.ouncesText(1, approximate: false) == nil)
    #expect(MeasureConversion.cupsText(0.5, approximate: false) == nil)
  }
}
