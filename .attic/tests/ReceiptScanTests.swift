import CoreGraphics
import Foundation
import Testing

@testable import Pantry

// MARK: - Helpers

/// A frame's worth of readings. `y` is the Vision-normalized bottom edge of the
/// line, so a larger `y` sits higher up the frame.
private func reading(
  _ text: String, y: Double, confidence: Double = 0.9, height: Double = 0.03
) -> ReceiptLineLedger.Observation {
  ReceiptLineLedger.Observation(
    text: text,
    confidence: confidence,
    box: CGRect(x: 0.1, y: y, width: 0.8, height: height)
  )
}

/// The frames a pan down one virtual receipt produces.
///
/// The receipt's lines are printed `spacing` apart in frame heights and the
/// paper travels `step` up the frame between passes, so a line keeps its
/// identity while its position changes — which is the only thing that tells the
/// ledger the camera has moved rather than the paper having said something new.
private func panFrames(
  lines: Int, frames: Int, spacing: Double = 0.045, step: Double = 0.1
) -> [[ReceiptLineLedger.Observation]] {
  (0..<frames).map { frame in
    (0..<lines).compactMap { index -> ReceiptLineLedger.Observation? in
      let y = 1.0 - spacing * Double(index) + step * Double(frame)
      guard y >= 0.02, y <= 0.94 else { return nil }
      return reading("AISLE \(index) OATCAKES", y: y, height: 0.02)
    }
  }
}

/// A fixed calendar so date tests do not depend on where the machine is.
private let utc: Calendar = {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
  return calendar
}()

private func moment(
  _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0, _ second: Int = 0
) -> Date {
  var components = DateComponents()
  components.year = year
  components.month = month
  components.day = day
  components.hour = hour
  components.minute = minute
  components.second = second
  return utc.date(from: components) ?? .distantPast
}

/// The instant every date test is measured against: Wed 19 Aug 2026, 18:00 UTC.
private let scanTime = moment(2026, 8, 19, 18)

private func parsed(_ lines: [String], locale: String = "en_US") -> Date? {
  ReceiptDateParser.purchaseDate(
    in: lines, now: scanTime, calendar: utc, locale: Locale(identifier: locale))
}

// MARK: - Ledger

struct ReceiptLineLedgerTests {
  @Test func oneFrameIsNotEnoughToCapture() {
    var ledger = ReceiptLineLedger()
    let promoted = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    #expect(promoted.isEmpty)
    #expect(ledger.captured.isEmpty)
  }

  @Test func twoFramesAgreeAndCaptureExactlyOnce() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    let promoted = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 2)
    #expect(promoted.count == 1)
    #expect(ledger.captured.count == 1)
    #expect(ledger.captured.first?.text == "WHOLE MILK 3.49")

    // Thirty more sightings must not add thirty more rows.
    for frame in 3...30 {
      let again = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: frame)
      #expect(again.isEmpty)
    }
    #expect(ledger.captured.count == 1)
  }

  @Test func twoReadsOnTheSameFrameAreOneOpinion() {
    var ledger = ReceiptLineLedger()
    // Vision occasionally hands back the same line twice in one frame. That is
    // one look at the paper, not two, so it must not clear the window.
    _ = ledger.observe(
      [reading("WHOLE MILK 3.49", y: 0.5), reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    #expect(ledger.captured.isEmpty)
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 2)
    #expect(ledger.captured.count == 1)
  }

  @Test func nearMissOCRVariantsCollapseToOneLine() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    _ = ledger.observe([reading("WH0LE MILK 3.49", y: 0.5)], at: 2)
    #expect(ledger.captured.count == 1)
  }

  @Test func aDisagreeingPriceIsStillTheSameLine() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    _ = ledger.observe([reading("WHOLE MILK 349", y: 0.5)], at: 2)
    #expect(ledger.captured.count == 1)
  }

  @Test func oneEditApartButDifferentProductsStayApart() {
    // The trap the fuzzy match has to survive: "MILK 1%" and "MILK 2%" are a
    // single edit apart and are two different purchases.
    var ledger = ReceiptLineLedger()
    let frame = [reading("MILK 1% 3.49", y: 0.6), reading("MILK 2% 3.79", y: 0.5)]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.captured.count == 2)
  }

  @Test func productsOneEditApartStayApart() {
    // `key(for:)` is careful to keep the trailing letter, and the whole-line
    // fuzzy match used to throw that care away: both lines are one edit apart
    // with no digits left after normalization, so the second was dropped as a
    // duplicate and a purchased item never reached the pantry.
    var ledger = ReceiptLineLedger()
    let frame = [reading("MILK VIT D 3.49", y: 0.6), reading("MILK VIT A 3.29", y: 0.5)]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.capturedTexts == ["MILK VIT D 3.49", "MILK VIT A 3.29"])
  }

  @Test func theButterTrapInItsReceiptForm() {
    // The codebase's own butter/butternut rule, one aisle over: two real words
    // a single character apart are two purchases.
    var ledger = ReceiptLineLedger()
    let frame = [reading("BUTTER 3.99", y: 0.6), reading("BATTER 2.49", y: 0.5)]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.capturedTexts == ["BUTTER 3.99", "BATTER 2.49"])
  }

  @Test func aSwapOCRActuallyMakesIsStillOneLine() {
    // Being strict must not cost the merge the tolerance exists for: `n` read
    // as `h` is a swap OCR makes, and one line must not become two rows.
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("CHICKEN THIGHS 8.99", y: 0.5)], at: 1)
    _ = ledger.observe([reading("CHICKEH THIGHS 8.99", y: 0.5)], at: 2)
    #expect(ledger.captured.count == 1)
  }

  @Test func aWordVisionSplitInTwoIsStillOneLine() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("SOURDOUGH LOAF 4.10", y: 0.5)], at: 1)
    _ = ledger.observe([reading("SOURDOUGHLOAF 4.10", y: 0.5)], at: 2)
    #expect(ledger.captured.count == 1)
  }

  @Test func differentPackSizesAreDifferentProducts() {
    // The size and the number in front of it used to be eaten a token at a
    // time — unit first, then the quantity read as a bare price — leaving both
    // bottles keyed as plain "coke" and the smaller one thrown away.
    #expect(ReceiptLineLedger.key(for: "COKE 2 L 2.99") == "coke 2l")
    #expect(ReceiptLineLedger.key(for: "COKE 12 PK 5.99") == "coke 12pk")
    var ledger = ReceiptLineLedger()
    let frame = [reading("COKE 2 L 2.99", y: 0.6), reading("COKE 1 L 1.79", y: 0.5)]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.capturedTexts == ["COKE 2 L 2.99", "COKE 1 L 1.79"])
  }

  @Test func capturedOrderMatchesThePaper() {
    var ledger = ReceiptLineLedger()
    // Deliberately shuffled: Vision returns regions in no useful order.
    let frame = [
      reading("BANANAS 1.20", y: 0.4),
      reading("WHOLE MILK 3.49", y: 0.8),
      reading("SOURDOUGH 4.10", y: 0.6),
    ]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.capturedTexts == ["WHOLE MILK 3.49", "SOURDOUGH 4.10", "BANANAS 1.20"])
  }

  @Test func aLateSecondLookStillReadsInPrintedOrder() {
    // The normal case during a real pan: with `.accurate` throttled, a line
    // clipped at the frame edge on one pass gets its second read *after* a line
    // printed below it. Capture order is promotion order unless something makes
    // it otherwise, and promotion order here is upside down.
    var ledger = ReceiptLineLedger()
    let apples = reading("APPLES ROYAL GALA 4.99", y: 0.9)
    let bread = reading("BREAD SOURDOUGH 3.20", y: 0.8)
    _ = ledger.observe([apples], at: 1)
    _ = ledger.observe([bread], at: 2)
    _ = ledger.observe([bread], at: 3)
    _ = ledger.observe([apples], at: 4)
    #expect(ledger.capturedTexts == ["APPLES ROYAL GALA 4.99", "BREAD SOURDOUGH 3.20"])
  }

  @Test func coverageMergesOverlappingBands() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("TOP", y: 0.0, height: 0.5)], at: 1)
    _ = ledger.observe([reading("BOTTOM", y: 0.4, height: 0.5)], at: 2)
    // 0.0–0.5 merged with 0.4–0.9 is 0.9 of a frame height, not 1.0.
    #expect(abs(ledger.sweptExtent - 0.9) < 0.0001)
  }

  @Test func coverageDoesNotSaturateOnTheFirstFrame() {
    // A receipt filling the viewfinder covers the whole *frame* immediately. A
    // bar that reads that as a swept receipt snaps to full before the user has
    // panned at all and then sits there for the rest of the sweep, which is the
    // opposite of the feedback it exists to give.
    var ledger = ReceiptLineLedger()
    let frame = (0..<25).map { index in
      reading("AISLE \(index) OATCAKES", y: 0.05 + Double(index) * 0.036, height: 0.03)
    }
    _ = ledger.observe(frame, at: 1)
    let afterOne = ledger.coverage
    #expect(afterOne < 0.5)
    // And twenty more frames of the same view is a camera that has not moved.
    for index in 2...20 { _ = ledger.observe(frame, at: index) }
    #expect(abs(ledger.coverage - afterOne) < 0.0001)
  }

  @Test func coverageFillsAsThePaperTravelsPastTheCamera() {
    var ledger = ReceiptLineLedger()
    var readings: [Double] = []
    // A hundred lines, so the paper does not run out before the sweep does.
    for (index, frame) in panFrames(lines: 100, frames: 20).enumerated() {
      _ = ledger.observe(frame, at: index + 1)
      readings.append(ledger.coverage)
    }
    #expect((readings.first ?? 1) < 0.5)
    #expect((readings.last ?? 0) > 0.95)
    // Monotonic: a sweep never un-sweeps.
    #expect(zip(readings, readings.dropFirst()).allSatisfy { $0 <= $1 + 0.0001 })
  }

  @Test func coverageNeverExceedsOneWhenPanningBackUp() {
    var ledger = ReceiptLineLedger()
    let down = panFrames(lines: 60, frames: 10)
    for (index, frame) in down.enumerated() { _ = ledger.observe(frame, at: index + 1) }
    let swept = ledger.sweptExtent
    for (index, frame) in down.reversed().enumerated() {
      _ = ledger.observe(frame, at: 11 + index)
    }
    // Ground already covered is ground already covered.
    #expect(abs(ledger.sweptExtent - swept) < 0.0001)
    #expect(ledger.coverage <= 1.0)
  }

  @Test func capturedSetIsCapped() {
    // A camera left running must not grow the ledger without bound. Same rule
    // as production, at a size a test can feed through it.
    var ledger = ReceiptLineLedger(capacity: 12)
    // Names, not trailing numbers: a trailing bare number is a price and is
    // normalized away, which would make all twenty lines one line.
    let frame = (0..<20).map { index in
      reading("AISLE \(index) OATCAKES", y: Double(index % 10) / 10.0)
    }
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)
    #expect(ledger.captured.count == 12)
  }

  @Test func normalizationDropsCurrencyAndTrailingPrice() {
    #expect(ReceiptLineLedger.key(for: "WHOLE MILK $3.49") == "whole milk")
    #expect(ReceiptLineLedger.key(for: "GREEN PEPPERS 2 @ 0.99 F") == "green peppers")
    #expect(ReceiptLineLedger.key(for: "  Sourdough   Loaf  ") == "sourdough loaf")
    // A lone letter that is not sitting on a price is part of the name.
    #expect(ReceiptLineLedger.key(for: "MILK VIT D") == "milk vit d")
    // A bare price is not a line worth keeping at all.
    #expect(ReceiptLineLedger.key(for: "4.99").isEmpty)
  }

  @Test func heldLinesAreRecognisedForTheLiveOverlay() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    #expect(!ledger.holds("WHOLE MILK 3.49"))
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 2)
    #expect(ledger.holds("WHOLE MILK 3.49"))
    #expect(ledger.holds("WH0LE MILK $3.49"))
    #expect(!ledger.holds("SOURDOUGH 4.10"))
  }

  @Test func theOverlayRecognisesACapturedLineThroughFastPassGarble() {
    // What the live overlay actually asks: the ledger's keys are built from the
    // `.accurate` pass, and the string handed to `holds` comes from `.fast`,
    // which garbles characters — receipts being mostly digits, a single misread
    // one used to leave a captured line rendering as "not captured" for the
    // rest of the scan.
    var ledger = ReceiptLineLedger()
    let line = reading("WHOLE MILK 2% 12OZ 3.49", y: 0.5)
    _ = ledger.observe([line], at: 1)
    _ = ledger.observe([line], at: 2)
    #expect(ledger.holds("WH0LE MILK 27 12OL 3.49"))
    #expect(!ledger.holds("SOURDOUGH LOAF 4.10"))
  }

  @Test func capturedBoxStaysPinnedWhereItWasRead() {
    var ledger = ReceiptLineLedger()
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 1)
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.5)], at: 2)
    let pinned = ledger.captured.first?.box
    // The user pans; the same line now sits somewhere else in frame.
    _ = ledger.observe([reading("WHOLE MILK 3.49", y: 0.1)], at: 3)
    #expect(ledger.captured.first?.box == pinned)
  }
}

// MARK: - Date parsing

struct ReceiptDateParserTests {
  @Test func slashDateWithTwentyFourHourClock() {
    #expect(parsed(["08/19/26 14:32"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func slashDateWithMeridiem() {
    #expect(parsed(["08/19/2026 2:32 PM"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func isoDateWithSeconds() {
    #expect(parsed(["2026-08-19 14:32:07"]) == moment(2026, 8, 19, 14, 32, 7))
  }

  @Test func dayFirstWhenTheDayGivesItAway() {
    #expect(parsed(["19/08/2026"]) == moment(2026, 8, 19))
  }

  @Test func spelledMonthFirst() {
    #expect(parsed(["AUG 19, 2026 2:32PM"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func spelledMonthAfterTheDay() {
    #expect(parsed(["19 AUG 2026"]) == moment(2026, 8, 19))
  }

  @Test func dashedTwoDigitYear() {
    #expect(parsed(["08-19-26"]) == moment(2026, 8, 19))
  }

  @Test func labelledDateAndTimeOnOneLine() {
    #expect(parsed(["Date: 08/19/2026  Time: 14:32"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func dateAndTimeOnSeparateLines() {
    #expect(parsed(["Date: 08/19/2026", "Time: 14:32"]) == moment(2026, 8, 19, 14, 32))
    // And the other way round, since tills print it both ways.
    #expect(parsed(["Time: 14:32", "Date: 08/19/2026"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func missingTimeLandsAtMidday() {
    // Midday, not midnight: it is the one hour a timezone wobble in either
    // direction cannot drag onto the wrong calendar day.
    let date = parsed(["08/19/2026"])
    #expect(utc.component(.hour, from: date ?? .distantPast) == 12)
  }

  @Test func aReceiptWithNoClockTimeSaysSo() {
    let dated = ReceiptDateParser.purchaseInstant(
      in: ["08/19/2026"], now: scanTime, calendar: utc, locale: Locale(identifier: "en_US"))
    #expect(dated?.hasTime == false)
    let stamped = ReceiptDateParser.purchaseInstant(
      in: ["08/19/2026 14:32"], now: scanTime, calendar: utc,
      locale: Locale(identifier: "en_US"))
    #expect(stamped?.hasTime == true)
  }

  @Test func theStampNeverShowsAnHourTheReceiptDidNotPrint() {
    // Midday is the parser's neutral fallback, not something read off the
    // paper, and reporting it as a till time invents data the user is being
    // asked to check.
    let noon = moment(2026, 8, 16, 12)
    let guessed = ReceiptPipeline.stamp(noon, hasTime: false)
    let printed = ReceiptPipeline.stamp(noon, hasTime: true)
    #expect(!guessed.contains(":"))
    #expect(printed != guessed)
    #expect(printed.count > guessed.count)
  }

  @Test func twoDigitYearsAreThisCentury() {
    let date = parsed(["08/19/26 14:32"])
    #expect(utc.component(.year, from: date ?? .distantPast) == 2026)
  }

  @Test func cardExpiryIsNotAPurchaseDate() {
    #expect(parsed(["VISA ************1234", "EXP 08/19/26"]) == nil)
    #expect(parsed(["GOOD THRU 08/19/26"]) == nil)
  }

  @Test func phoneNumbersAreNotDates() {
    #expect(parsed(["(555) 123-4567"]) == nil)
    #expect(parsed(["TEL 555-123-4567 08/19/26"]) == nil)
  }

  @Test func expiryMatchingIsWordBounded() {
    // "EXPRESSO" starts with "exp" and is a product, not a card expiry. Bare
    // `contains` here would throw away the line carrying the real date — the
    // same class of bug as butternut squash matching butter.
    #expect(!ReceiptDateParser.disqualifies("EXPRESSO BEANS 08/19/26"))
    #expect(parsed(["EXPRESSO BEANS 4.99", "08/19/2026 14:32"]) == moment(2026, 8, 19, 14, 32))
  }

  @Test func futureDatesAreRejected() {
    #expect(parsed(["12/25/2026"]) == nil)
    // Small clock skew on the till is still forgiven.
    #expect(parsed(["08/20/2026 09:00"]) == moment(2026, 8, 20, 9, 0))
  }

  @Test func ancientDatesAreRejected() {
    #expect(parsed(["08/19/2020"]) == nil)
  }

  @Test func impossibleDatesAreRejected() {
    #expect(parsed(["02/30/2026"]) == nil)
  }

  @Test func ambiguousNumericDatesFollowTheLocale() {
    // Neither field is above 12, so only the locale can decide.
    let american = parsed(["05/06/2026"], locale: "en_US")
    #expect(utc.component(.month, from: american ?? .distantPast) == 5)
    #expect(utc.component(.day, from: american ?? .distantPast) == 6)

    let british = parsed(["05/06/2026"], locale: "en_GB")
    #expect(utc.component(.month, from: british ?? .distantPast) == 6)
    #expect(utc.component(.day, from: british ?? .distantPast) == 5)
  }

  @Test func localeDateOrderIsDerivedNotHardcoded() {
    #expect(ReceiptDateParser.localePrefersDayFirst(Locale(identifier: "en_GB")))
    #expect(!ReceiptDateParser.localePrefersDayFirst(Locale(identifier: "en_US")))
  }

  @Test func latestPlausibleCandidateWins() {
    // A coupon dated in the past sits above the transaction line; the sale is
    // the most recent thing on the paper that has actually happened.
    let lines = ["SAVE 1.00 OFF 03/15/2026", "WHOLE MILK 3.49", "08/19/2026 14:32"]
    #expect(parsed(lines) == moment(2026, 8, 19, 14, 32))
  }

  @Test func nothingParseableReturnsNil() {
    #expect(parsed([]) == nil)
    #expect(parsed(["WHOLE MILK 3.49", "TOTAL 13.42"]) == nil)
  }
}

// MARK: - Blur gate

struct ScanSharpnessGateTests {
  @Test func aSharpFrameSetsTheBaselineAndIsRead() {
    var gate = ScanSharpnessGate()
    let read = gate.tooBlurred(sharpness: 1.0)
    #expect(!read)
  }

  @Test func aSmearedFrameIsSkipped() {
    var gate = ScanSharpnessGate()
    _ = gate.tooBlurred(sharpness: 1.0)
    let skipped = gate.tooBlurred(sharpness: 0.05)
    #expect(skipped)
  }

  @Test func aBlankSceneIsNotMistakenForBlur() {
    // No detail anywhere is not the same as smeared detail.
    var gate = ScanSharpnessGate()
    let first = gate.tooBlurred(sharpness: 0)
    let second = gate.tooBlurred(sharpness: 0)
    #expect(!first)
    #expect(!second)
  }

  @Test func theHoldSteadyHintSurvivesTheForcedReadFrame() {
    // The gate never skips more than `maxBlurSkips` in a row, so a phone in
    // continuous motion still forces one frame in five through. Clearing the
    // warning on that frame strobes it on and off instead of showing it.
    var hint = ScanSteadinessHint()
    for _ in 0..<12 {
      for _ in 0..<ScanSharpnessGate.maxBlurSkips { hint.note(blurred: true) }
      hint.note(blurred: false)
      #expect(hint.holdSteady)
    }
    // Genuinely steady again: the warning goes.
    for _ in 0..<ScanSteadinessHint.clearAfter { hint.note(blurred: false) }
    #expect(!hint.holdSteady)
    // And one jostle is not a moving phone.
    hint.note(blurred: true)
    #expect(!hint.holdSteady)
  }

  @Test func aUserWhoseFramesAreAllSkippedIsToldWhy() {
    // The status the top bar shows on a blurred frame, not the one left over
    // from the last readable one.
    var hint = ScanSteadinessHint()
    hint.note(blurred: true)
    hint.note(blurred: true)
    #expect(hint.holdSteady)
    #expect(
      ReceiptPipeline.status(
        holdSteady: hint.holdSteady, captured: 12, purchasedAt: nil, purchaseHasTime: false)
        == ReceiptPipeline.holdSteadyStatus)
    #expect(
      ReceiptPipeline.status(
        holdSteady: false, captured: 12, purchasedAt: nil, purchaseHasTime: false)
        == "12 lines captured")
  }

  @Test func neverSkipsMoreThanFourInARow() {
    var gate = ScanSharpnessGate()
    _ = gate.tooBlurred(sharpness: 1.0)
    var run = 0
    var longest = 0
    for _ in 0..<40 {
      if gate.tooBlurred(sharpness: 0.001) {
        run += 1
        longest = max(longest, run)
      } else {
        run = 0
      }
    }
    #expect(longest == ScanSharpnessGate.maxBlurSkips)
  }
}

// MARK: - Purchase time driving expiry

struct ReceiptPurchaseTimeTests {
  @Test func purchaseDateShortensRemainingShelfLife() {
    let fiveDaysAgo = Date.now.addingTimeInterval(-5 * 86_400)
    let today = PantryItem.stocked(name: "whole milk")
    let earlier = PantryItem.stocked(name: "whole milk", purchasedAt: fiveDaysAgo)
    guard let fresh = today.expiryDate, let stale = earlier.expiryDate else {
      Issue.record("dairy should carry a default shelf life")
      return
    }
    #expect(abs(fresh.timeIntervalSince(stale) - 5 * 86_400) < 2)
  }

  @Test func addedAtIsNotThePurchaseDate() {
    // They are different facts: when it was bought, and when it entered the app.
    let saturday = Date.now.addingTimeInterval(-3 * 86_400)
    let item = PantryItem.stocked(name: "whole milk", purchasedAt: saturday)
    #expect(item.purchasedAt == saturday)
    #expect(item.addedAt.timeIntervalSinceNow > -5)
  }

  @Test func receiptLinesCarryThePurchaseDate() {
    let bought = Date.now.addingTimeInterval(-2 * 86_400)
    let item = PantryItem.fromReceiptLine("WHOLE MILK 3.49", purchasedAt: bought)
    #expect(item?.name == "whole milk")
    #expect(item?.purchasedAt == bought)
  }

  @Test func purchaseLabelOnlyAppearsWhenKnown() {
    #expect(PantryItem.stocked(name: "whole milk").purchaseLabel == nil)
    let item = PantryItem.stocked(name: "whole milk", purchasedAt: .now)
    #expect(item.purchaseLabel?.hasPrefix("Bought ") == true)
    // Kept out of the dense line that renders on every pantry row.
    #expect(!item.summaryDescription.contains("Bought"))
  }

  @Test func aHandSetExpiryIsNotOverwrittenByACategoryGuess() {
    // The user read the use-by off the pack and typed it in: tomorrow. Then
    // they tick the same thing off the grocery list, which carries no purchase
    // date and no knowledge — only `PantryShelfLife`'s category guess, three
    // days out. A blanket "expiry only moves later" hands the guess the win and
    // the app stops warning about meat that has actually turned.
    let handSet = Date.now.addingTimeInterval(86_400)
    let checkedOff = PantryItem.stocked(name: "ground beef")
    #expect(PantryStore.toppedUpExpiry(existing: handSet, incoming: checkedOff) == handSet)
    // A row with no expiry at all still gets one.
    #expect(
      PantryStore.toppedUpExpiry(existing: nil, incoming: checkedOff) == checkedOff.expiryDate)
    // And a line that does know when it was bought still pushes the date out.
    let bought = PantryItem.stocked(name: "ground beef", purchasedAt: .now)
    guard let fromReceipt = bought.expiryDate else {
      Issue.record("meat should carry a default shelf life")
      return
    }
    #expect(fromReceipt > handSet)
    #expect(PantryStore.toppedUpExpiry(existing: handSet, incoming: bought) == fromReceipt)
  }

  @Test func topUpMovesExpiryLaterButNeverEarlier() {
    let older = Date.now.addingTimeInterval(-4 * 86_400)
    let newer = Date.now.addingTimeInterval(+4 * 86_400)
    // Fresher stock pushes the date out.
    #expect(PantryStore.extended(older, with: newer) == newer)
    // A receipt scanned late must not shorten what is already in the fridge.
    #expect(PantryStore.extended(newer, with: older) == newer)
    // And a nil on either side is not a date at all.
    #expect(PantryStore.extended(nil, with: newer) == newer)
    #expect(PantryStore.extended(newer, with: nil) == newer)
    #expect(PantryStore.extended(nil, with: nil) == nil)
  }
}

// MARK: - Receipt to pantry, end to end

struct ReceiptToPantryTests {
  @Test func totalsAndPaymentRowsNeverBecomeFood() {
    let lines = [
      "WHOLE MILK 3.49", "SUBTOTAL 12.40", "TAX 1.02", "TOTAL 13.42",
      "VISA DEBIT 13.42", "CHANGE 0.00", "THANK YOU FOR SHOPPING",
    ]
    let items = PantryReceiptOCR.itemLines(from: lines)
    #expect(items == ["WHOLE MILK 3.49"])
    // The store header reads exactly like an item row and is not one.
    #expect(PantryReceiptOCR.itemLines(from: ["SAFEWAY #1123", "REG #04"]).isEmpty)
    #expect(PantryReceiptOCR.parse(lines: items).candidates.map(\.name) == ["whole milk"])
  }

  @Test func aSweptReceiptBecomesDatedPantryRows() {
    // Two passes down the same receipt, as the live scanner would deliver it.
    var ledger = ReceiptLineLedger()
    let frame = [
      reading("SAFEWAY #1123", y: 0.92),
      reading("08/16/2026 09:14", y: 0.86),
      reading("WHOLE MILK 3.49", y: 0.70),
      reading("SOURDOUGH LOAF 4.10", y: 0.62),
      reading("TOTAL 7.59", y: 0.30),
    ]
    _ = ledger.observe(frame, at: 1)
    _ = ledger.observe(frame, at: 2)

    let bought = ReceiptDateParser.purchaseDate(
      in: ledger.capturedTexts, now: scanTime, calendar: utc, locale: Locale(identifier: "en_US"))
    #expect(bought == moment(2026, 8, 16, 9, 14))

    let parsedItems = PantryReceiptOCR.parse(
      lines: PantryReceiptOCR.itemLines(from: ledger.capturedTexts), purchasedAt: bought)
    #expect(parsedItems.candidates.map(\.name) == ["whole milk", "sourdough loaf"])
    #expect(parsedItems.candidates.allSatisfy { $0.purchasedAt == bought })
    // Milk bought three days before the scan expires three days sooner.
    let milk = parsedItems.candidates.first
    let sameDayMilk = PantryItem.stocked(name: "whole milk", purchasedAt: scanTime)
    guard let dated = milk?.expiryDate, let undated = sameDayMilk.expiryDate else {
      Issue.record("dairy should carry a default shelf life")
      return
    }
    #expect(undated > dated)
  }

  @Test func aScanThatReadOnlyTheTotalsProducesNothingRatherThanGuessing() {
    // The failure that actually happens: the sweep worked, the lines are real,
    // and not one of them is food. Nothing may be invented from them.
    let result = ReceiptScanResult(
      lines: [
        "SAFEWAY #1123", "REG #04 TRN 8891", "SUBTOTAL 12.40", "TAX 1.02",
        "TOTAL 13.42", "VISA DEBIT 13.42", "CHANGE 0.00", "THANK YOU FOR SHOPPING",
      ],
      purchasedAt: nil,
      coverage: 0.4
    )
    #expect(!result.isEmpty)
    #expect(PantryReceiptOCR.itemLines(from: result.lines).isEmpty)
    #expect(PantryReceiptOCR.parse(lines: PantryReceiptOCR.itemLines(from: result.lines))
      .candidates.isEmpty)
    // And a scan that read nothing at all is still empty.
    #expect(ReceiptScanResult(lines: [], purchasedAt: nil, coverage: 0).isEmpty)
  }
}
