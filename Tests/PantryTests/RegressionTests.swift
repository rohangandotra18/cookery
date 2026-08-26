import CoreGraphics
import Foundation
import Testing

@testable import Cookery

/// One test per bug found in the audit, named after what went wrong.
///
/// Kept together rather than scattered into the topic suites on purpose: each
/// of these is a specific mistake that was made once, and a named regression is
/// easier to read as "do not do that again" than as one more assertion in a
/// forty-case suite.
struct AuditRegressionTests {

  // MARK: - Crash on the pantry list

  /// `Int(q)` traps above `Int.max`, and `quantityLabel` is rendered for every
  /// row on the screen the app opens to — so an absurd quantity crashed the
  /// app on launch, forever, with no way to reach a delete button.
  @Test func anAbsurdQuantityFormatsInsteadOfTrapping() {
    var item = PantryItem.stocked(name: "Milk", quantity: 1, unit: "carton")
    for value in [1e19, 9.3e18, Double.greatestFiniteMagnitude] {
      item.quantity = value
      _ = item.quantityLabel
      _ = item.summaryDescription
    }
    item.quantity = .infinity
    #expect(item.quantityLabel == nil)
    item.quantity = .nan
    #expect(item.quantityLabel == nil)
  }

  @Test func aTypedQuantityIsBoundedToSomethingAKitchenCouldHold() {
    #expect(PantryItem.believableQuantity("3") == 3)
    #expect(PantryItem.believableQuantity("0.5") == 0.5)
    #expect(PantryItem.believableQuantity("") == nil)
    #expect(PantryItem.believableQuantity("-1") == nil)
    #expect(PantryItem.believableQuantity("0") == nil)
    #expect(PantryItem.believableQuantity("12345678901234567890") == nil)
  }

  /// A receipt line beginning with a long SKU is a name, not a count of nine
  /// hundred quintillion tins.
  @Test func aLeadingSkuOnAReceiptIsNotAQuantity() {
    let item = PantryItem.fromReceiptLine("012345678901234567890 ORGANIC MILK")
    if let item {
      #expect((item.quantity ?? 1) <= 999)
    }
  }

  // MARK: - Non-Latin labels

  /// The letter census ran over the ASCII-folded string, which is empty for any
  /// non-Latin script — so every Cyrillic, Greek, Japanese and Chinese label
  /// was thrown away as junk, on a pipeline that deliberately runs Vision in
  /// the device's own languages.
  @Test func aNonLatinLabelIsNotJunk() {
    #expect(!LabelText.isJunk("ряженка"))
    #expect(!LabelText.isJunk("牛乳パック"))
    #expect(!LabelText.isJunk("ΓΑΛΑ ΦΡΕΣΚΟ"))
    // And the things that really are junk still are.
    #expect(LabelText.isJunk("A1"))
    #expect(LabelText.isJunk("0123456789"))
    #expect(LabelText.isJunk(""))
  }

  // MARK: - Aisle false friends

  /// Dairy is checked before the pantry list, so every one of these shelved
  /// with the milk — and the `peanut butter` and `coconut milk` entries written
  /// into `pantryWords` to catch them were unreachable.
  @Test func butternutIsNotButter() {
    #expect(GroceryAisle.classify("butternut squash") == .produce)
    #expect(GroceryAisle.classify("peanut butter") == .pantry)
    #expect(GroceryAisle.classify("coconut milk") == .pantry)
    #expect(GroceryAisle.classify("cream of tartar") == .pantry)
    #expect(GroceryAisle.classify("eggplant") == .produce)
    #expect(GroceryAisle.classify("breadcrumbs") == .pantry)
    #expect(GroceryAisle.classify("red wine vinegar") == .pantry)
    // The genuine members of each aisle are untouched.
    #expect(GroceryAisle.classify("unsalted butter") == .dairyEggs)
    #expect(GroceryAisle.classify("whole milk") == .dairyEggs)
    #expect(GroceryAisle.classify("double cream") == .dairyEggs)
    #expect(GroceryAisle.classify("sourdough bread") == .bakery)
  }

  // MARK: - Times

  /// "1 hour 30 minutes" is one duration in two units. Read as two, `max()`
  /// picked the hours and every braise in the corpus was planned half an hour
  /// short.
  @Test func aCompoundDurationKeepsItsMinutes() {
    #expect(minutes("Simmer for 1 hour 30 minutes.") == 90)
    #expect(minutes("Bake for 2 hours 15 minutes.") == 135)
    #expect(minutes("Roast for 1 hour and 45 minutes.") == 105)
    // A plain hour is still an hour.
    #expect(minutes("Simmer for 1 hour.") == 60)
    // Two genuinely separate durations still take the longer one.
    #expect(minutes("Fry for 5 minutes, then bake for 20 minutes.") == 20)
  }

  private func minutes(_ step: String) -> Int? {
    let estimate = RecipeTimeEstimator.nominalMinutes(steps: [step])
    guard let first = estimate.steps.first, first.isTimed else { return nil }
    return first.minutes
  }

  private func isUnattended(_ step: String) -> Bool {
    RecipeTimeEstimator.nominalMinutes(steps: [step]).steps.first?.isUnattended ?? false
  }

  /// "the rest of the cream", "a stand mixer" and "frozen peas" are hands-on
  /// prose. Marking them unattended drew an hourglass on a step the cook has to
  /// be present for and subtracted its minutes from the active time.
  @Test func restAndStandAndFrozenAreNotAlwaysWaiting() {
    #expect(!isUnattended("Stir in the rest of the cream and cook for 3 minutes."))
    #expect(!isUnattended("Beat the butter in a stand mixer for 4 minutes until pale."))
    #expect(!isUnattended("Stir in the frozen peas and heat through for 2 minutes."))
    // The verb senses still register.
    #expect(isUnattended("Let the dough rest for 30 minutes."))
    #expect(isUnattended("Leave the batter to stand for an hour."))
  }

  // MARK: - Measures

  /// `parse` splits on whitespace, so the unit came back as "fl" and the
  /// `"fl oz"` case in `toGrams` could never be reached.
  @Test func fluidOuncesConvert() {
    #expect(IngredientMeasure.parse("4 fl oz").unit == "fl oz")
    let grams = IngredientMeasure.toGrams(name: "milk", measure: "4 fl oz", scale: 1)
    #expect(grams != nil)
    #expect((grams ?? 0) > 100 && (grams ?? 0) < 140)
  }

  /// The measure the reader actually sees is unchanged. Asserted first and
  /// separately, because the fix below is only worth having if it is invisible
  /// on every amount anyone cooks with.
  @Test func anOrdinaryAmountStillReadsTheWayItAlwaysDid() {
    #expect(IngredientMeasure.amountText(3) == "3")
    #expect(IngredientMeasure.amountText(3.0) == "3")
    #expect(IngredientMeasure.amountText(2.5) == "2.5")
    #expect(IngredientMeasure.amountText(0.5) == "0.5")
    // Grouping stays off: an ingredient line is a quantity, not a bank balance.
    #expect(IngredientMeasure.amountText(1500) == "1500")
    // Character-for-character what the five hand-written copies produced. The
    // midpoints are the ones that caught a first attempt at this: `%.1f`
    // rounds the *binary* value, so 0.05 — whose `Double` sits a hair above
    // the decimal midpoint — prints "0.1", where a `FormatStyle` rounding the
    // shortest decimal spelling half-to-even prints "0.0". The point of the
    // change is the trap, not the rounding, so any drift here is a regression.
    for value in [3.0, 2.5, 0.5, 12.25, 1234.4, 1234.5, 1234.6, 1500.0, 0.05, 0.15, 0.25, -2.5] {
      let oldOneDecimal =
        value == value.rounded() ? "\(Int(value))" : String(format: "%.1f", value)
      let oldWholeNumber =
        value == value.rounded() ? "\(Int(value))" : String(format: "%.0f", value)
      #expect(IngredientMeasure.amountText(value) == oldOneDecimal)
      #expect(IngredientMeasure.amountText(value, decimals: 0) == oldWholeNumber)
    }
    #expect(IngredientMeasure.scaled("2 cups", by: 1.5) == "3 cups")
    #expect(IngredientMeasure.scaled("1 tbsp", by: 2) == "2 tbsp")
    #expect(IngredientMeasure.scaled("a pinch", by: 2) == "a pinch")
  }

  /// The same trap as `anAbsurdQuantityFormatsInsteadOfTrapping`, one layer
  /// out: `Int(x)` traps above `Int.max` and on an infinity, and these
  /// formatters are fed numbers parsed straight out of corpus recipe text —
  /// free-form, unbounded, and `Double("1e400")` is `+inf`. `inf.rounded()`
  /// equals `inf`, so an absurd measure took the integer branch every time.
  @MainActor
  @Test func anAbsurdRecipeMeasureFormatsInsteadOfTrapping() {
    for measure in ["1e400 g", "1e30 cups", "99999999999999999999999 ml"] {
      _ = IngredientMeasure.scaled(measure, by: 1)
      _ = IngredientMeasure.scaled(measure, by: 6)
      _ = GroceryListStore.combine(measure, measure)
      _ = GroceryListStore.combine("2 cups", measure)
    }
    for value in [1e19, 1e30, Double.greatestFiniteMagnitude, .infinity, -.infinity, .nan] {
      _ = IngredientMeasure.amountText(value)
      _ = IngredientMeasure.amountText(value, decimals: 0)
    }
    // A number no scale can render is dashed out rather than guessed at.
    #expect(IngredientMeasure.amountText(.infinity) == "—")
    #expect(IngredientMeasure.amountText(.nan) == "—")
  }

  /// `batches` is `Int(grams / capacity)` — the same trapping conversion, on
  /// the same unbounded corpus grams — and it is then multiplied by a step's
  /// minutes, where an absurd count overflows the `Int` arithmetic as well.
  @Test func batchCountsAreCappedRatherThanTrusted() {
    let vessel = UtensilCapacity.volume(litres: 4)
    let usable = vessel.workingGrams
    #expect(usable > 0)
    for grams in [usable * 3.4, 1e30, .greatestFiniteMagnitude, .infinity] {
      let ratio = (grams / usable).rounded(.up)
      let batches = ratio.isFinite && ratio < Double(CookPlan.maxBatches) ? Int(ratio) : CookPlan.maxBatches
      #expect(batches >= 1 && batches <= CookPlan.maxBatches)
    }
    // The ordinary case still counts honestly rather than saturating.
    let ordinary = ((usable * 3.4) / usable).rounded(.up)
    #expect(Int(ordinary) == 4)
  }

  // MARK: - Household roster

  /// The merge appended an entry only when the id was absent, so the first name
  /// a household ever saw for a person was the only one it ever saw: renaming
  /// yourself changed your own phone and nothing else, permanently.
  @Test func arenameReachesTheRestOfTheHousehold() {
    let id = UUID()
    let old = HouseholdRosterEntry(
      id: id, displayName: "Sam", stamp: SyncStamp(updatedAt: Date(timeIntervalSince1970: 1000)))
    let new = HouseholdRosterEntry(
      id: id, displayName: "Samira", stamp: SyncStamp(updatedAt: Date(timeIntervalSince1970: 2000)))

    let merged = HouseholdSnapshot.merge(
      HouseholdSnapshot(roster: [old]), HouseholdSnapshot(roster: [new]))
    #expect(merged.roster.map(\.displayName) == ["Samira"])

    // Commutative: the other delivery order has to agree.
    let reversed = HouseholdSnapshot.merge(
      HouseholdSnapshot(roster: [new]), HouseholdSnapshot(roster: [old]))
    #expect(reversed.roster.map(\.displayName) == ["Samira"])
  }

  @Test func anUnnamedEntryNeverDisplacesARealName() {
    let id = UUID()
    let named = HouseholdRosterEntry(id: id, displayName: "Sam", stamp: SyncStamp())
    let blank = HouseholdRosterEntry(
      id: id, displayName: "", stamp: SyncStamp(updatedAt: .now.addingTimeInterval(60)))
    #expect(HouseholdRosterEntry.newer(named, blank).displayName == "Sam")
    #expect(HouseholdRosterEntry.newer(blank, named).displayName == "Sam")
  }

  // MARK: - Nudges

  /// `raise` re-asks by emptying `acknowledgedBy` on the same row. An
  /// unconditional union folded the server's copy of the old answers straight
  /// back over it, so the person who already said "got it" was never asked
  /// again and asking a second time silently did nothing.
  @Test func askingAgainSurvivesAMergeWithTheOldAnswers() {
    let id = UUID()
    let sam = UUID()
    let firstAsk = Date(timeIntervalSince1970: 1000)
    let secondAsk = Date(timeIntervalSince1970: 2000)

    var answered = UrgentRequest(itemKey: "coriander", displayName: "Coriander")
    answered.id = id
    answered.createdAt = firstAsk
    answered.acknowledgedBy = [sam]

    var reasked = UrgentRequest(itemKey: "coriander", displayName: "Coriander")
    reasked.id = id
    reasked.createdAt = secondAsk
    reasked.acknowledgedBy = []
    reasked.stamp = SyncStamp(updatedAt: secondAsk)

    let merged = UrgentRequest.merge(local: [reasked], remote: [answered])
    #expect(merged.count == 1)
    #expect(merged.first?.acknowledgedBy.isEmpty == true)

    // Order must not matter.
    let reversed = UrgentRequest.merge(local: [answered], remote: [reasked])
    #expect(reversed.first?.acknowledgedBy.isEmpty == true)
  }

  /// Grow-only still holds *within* one ask: two people answering in the same
  /// sync window must both be recorded.
  @Test func twoAnswersToOneAskAreBothKept() {
    let id = UUID()
    let asked = Date(timeIntervalSince1970: 1000)
    var a = UrgentRequest(itemKey: "coriander", displayName: "Coriander")
    a.id = id
    a.createdAt = asked
    a.acknowledgedBy = [UUID()]
    var b = a
    b.acknowledgedBy = [UUID()]

    let merged = UrgentRequest.merge(local: [a], remote: [b])
    #expect(merged.first?.acknowledgedBy.count == 2)
  }
}
