import Foundation

/// Finds the moment a receipt was rung up.
///
/// Pure, and deliberately suspicious: a receipt is covered in numbers that look
/// like dates and are not — the card expiry, the store's phone number, a coupon
/// that runs to the end of next month. Returning nil is a good outcome. The
/// caller falls back to "now", which is at worst the behaviour before any of
/// this; a *wrong* purchase date silently mis-dates every expiry on the receipt.
enum ReceiptDateParser {

  /// Clock skew we forgive on the future side. A till whose clock is a few
  /// minutes ahead is ordinary; a date a week out is not this transaction.
  private static let futureTolerance: TimeInterval = 24 * 60 * 60

  /// How far back a purchase date can plausibly sit. Beyond this the match is
  /// something else printed on the paper — a "member since" line, a card
  /// expiry, a phone number that happened to parse.
  private static let maxAgeInYears = 2

  /// A purchase moment, and whether the paper actually carried a clock time.
  ///
  /// The flag travels with the date because the fallback below invents an hour
  /// — midday — and a receipt that printed only a date must not be reported
  /// back to the user as if the till had stamped it at 12:00.
  struct Instant: Equatable, Sendable {
    var date: Date
    var hasTime: Bool
  }

  static func purchaseDate(
    in lines: [String],
    now: Date = .now,
    calendar: Calendar = .current,
    locale: Locale = .current
  ) -> Date? {
    purchaseInstant(in: lines, now: now, calendar: calendar, locale: locale)?.date
  }

  static func purchaseInstant(
    in lines: [String],
    now: Date = .now,
    calendar: Calendar = .current,
    locale: Locale = .current
  ) -> Instant? {
    let dayFirst = localePrefersDayFirst(locale)
    // One lowercased copy per line, shared by both scans. `String.Index` values
    // are only meaningful against the exact string they came from, and the date
    // and time ranges are compared against each other below.
    let lowered = lines.map { $0.lowercased() }
    let disqualified = lowered.map(disqualifies)
    let times = lowered.map(timeMatches)

    var candidates: [(date: Date, hasTime: Bool)] = []
    for (index, line) in lowered.enumerated() where !disqualified[index] {
      for found in dateMatches(in: line) {
        // Time on the same line wins; a till that splits "Date:" and "Time:"
        // across two lines is common enough that the neighbours are worth a
        // look, but only neighbours that are not themselves suspect.
        let sameLine = times[index].first { !$0.range.overlaps(found.range) }
        let neighbour =
          sameLine
          ?? time(atLine: index + 1, in: times, disqualified: disqualified)
          ?? time(atLine: index - 1, in: times, disqualified: disqualified)
        let resolved = resolve(
          found, time: neighbour, dayFirst: dayFirst, calendar: calendar, now: now)
        if let resolved { candidates.append((resolved, neighbour != nil)) }
      }
    }
    guard !candidates.isEmpty else { return nil }

    // Receipts print the transaction near the top or the bottom and coupon
    // dates in between, and a coupon is almost always dated *later* than the
    // purchase — but a later coupon date is in the future and has already been
    // thrown out above. What is left is history, and the latest surviving
    // instant is the most recent thing that actually happened: the sale.
    let latestDay = candidates.map { calendar.startOfDay(for: $0.date) }.max()
    let sameDay = candidates.filter { calendar.startOfDay(for: $0.date) == latestDay }
    // Within one day, a reading that carried a real clock time beats one that
    // fell back to the neutral hour — it is strictly more information about the
    // same sale, not a later one.
    if sameDay.contains(where: \.hasTime) {
      guard let latest = sameDay.filter(\.hasTime).map(\.date).max() else { return nil }
      return Instant(date: latest, hasTime: true)
    }
    guard let latest = sameDay.map(\.date).max() else { return nil }
    return Instant(date: latest, hasTime: false)
  }

  private static func time(
    atLine index: Int, in times: [[TimeMatch]], disqualified: [Bool]
  ) -> TimeMatch? {
    guard times.indices.contains(index), !disqualified[index] else { return nil }
    return times[index].first
  }

  // MARK: - Disqualifying lines

  /// Lines whose numbers are certainly not a purchase date.
  ///
  /// Word-boundary matched, not `contains`: "exp" inside "expensive" and "thru"
  /// inside a product name would otherwise throw away the line that carries the
  /// real date.
  static func disqualifies(_ line: String) -> Bool {
    let lower = line.lowercased()
    if cardMasks.contains(where: { lower.contains($0) }) { return true }
    if lower.contains("••••") { return true }
    if expiryWords.firstMatch(in: lower) != nil { return true }
    if phoneShapes.firstMatch(in: lower) != nil { return true }
    return false
  }

  /// Digit runs a card number is printed as. Any date on such a line belongs to
  /// the card, not the sale.
  private static let cardMasks = ["xxxx", "****", "####", "x-xxxx"]

  private static let expiryWords = Pattern(
    #"(^|[^a-z])(exp|expy|expires|expiry|expiration|valid\s+thru|valid\s+through|good\s+thru|thru)([^a-z]|$)"#
  )

  /// North-American and international phone shapes, plus the words that label
  /// them. `555-1234` has no colon so it never looks like a time, but
  /// `(555) 123-4567` does contain something a loose date regex would eat.
  private static let phoneShapes = Pattern(
    #"(\(?\d{3}\)?[\s.\-]\d{3}[\s.\-]\d{4})|(^|[^a-z])(tel|phone|fax|ph)([^a-z]|$)"#
  )

  // MARK: - Date shapes

  private struct DateMatch {
    var range: Range<String.Index>
    /// Raw numeric fields, in the order they were printed.
    var first: Int
    var second: Int
    var third: Int
    /// Which field is unambiguous, when the shape says so.
    var order: Order
  }

  private enum Order {
    /// `2026-08-19` — year, month, day, no ambiguity.
    case yearMonthDay
    /// `08/19/26` or `19/08/26` — the first two fields are the ambiguous pair.
    case ambiguousDayMonth
    /// `AUG 19, 2026` — month named, day and year known.
    case monthDayYear
    /// `19 AUG 2026`.
    case dayMonthYear
  }

  private static let isoShape = Pattern(#"(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})"#)
  private static let numericShape = Pattern(#"(\d{1,2})[-/.](\d{1,2})[-/.](\d{2,4})"#)
  private static let monthFirstShape = Pattern(
    #"(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?,?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{2,4})"#
  )
  private static let dayFirstShape = Pattern(
    #"(\d{1,2})(?:st|nd|rd|th)?[\s\-.]+(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?,?[\s\-.]+(\d{2,4})"#
  )

  private static func dateMatches(in lower: String) -> [DateMatch] {
    var found: [DateMatch] = []

    func add(_ match: DateMatch) {
      // A four-digit year shape can be re-read as a two-digit one starting a
      // character later. First shape to claim a span keeps it.
      guard !found.contains(where: { $0.range.overlaps(match.range) }) else { return }
      found.append(match)
    }

    for match in isoShape.matches(in: lower) {
      guard let y = match.int(1), let m = match.int(2), let d = match.int(3) else { continue }
      add(DateMatch(range: match.range, first: y, second: m, third: d, order: .yearMonthDay))
    }
    for match in monthFirstShape.matches(in: lower) {
      guard let m = month(match.text(1)), let d = match.int(2), let y = match.int(3) else { continue }
      add(DateMatch(range: match.range, first: m, second: d, third: y, order: .monthDayYear))
    }
    for match in dayFirstShape.matches(in: lower) {
      guard let d = match.int(1), let m = month(match.text(2)), let y = match.int(3) else { continue }
      add(DateMatch(range: match.range, first: d, second: m, third: y, order: .dayMonthYear))
    }
    for match in numericShape.matches(in: lower) {
      guard let a = match.int(1), let b = match.int(2), let y = match.int(3) else { continue }
      add(DateMatch(range: match.range, first: a, second: b, third: y, order: .ambiguousDayMonth))
    }
    return found
  }

  private static func month(_ name: String?) -> Int? {
    guard let name else { return nil }
    return monthNames[String(name.prefix(3))]
  }

  private static let monthNames: [String: Int] = [
    "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
    "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
  ]

  // MARK: - Time

  private struct TimeMatch {
    var range: Range<String.Index>
    var hour: Int
    var minute: Int
    var second: Int
  }

  private static let timeShape = Pattern(
    #"(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(a\.?m\.?|p\.?m\.?)?"#
  )

  private static func timeMatches(in lower: String) -> [TimeMatch] {
    timeShape.matches(in: lower).compactMap { match in
      guard var hour = match.int(1), let minute = match.int(2) else { return nil }
      let second = match.int(3) ?? 0
      let meridiem = match.text(4)?.replacingOccurrences(of: ".", with: "")
      if let meridiem, !meridiem.isEmpty {
        guard hour >= 1, hour <= 12 else { return nil }
        if meridiem.hasPrefix("p"), hour < 12 { hour += 12 }
        if meridiem.hasPrefix("a"), hour == 12 { hour = 0 }
      }
      guard hour < 24, minute < 60, second < 60 else { return nil }
      return TimeMatch(range: match.range, hour: hour, minute: minute, second: second)
    }
  }

  // MARK: - Resolution

  private static func resolve(
    _ match: DateMatch, time: TimeMatch?, dayFirst: Bool, calendar: Calendar, now: Date
  ) -> Date? {
    var day = 0
    var month = 0
    var year = 0
    switch match.order {
    case .yearMonthDay:
      year = match.first
      month = match.second
      day = match.third
    case .monthDayYear:
      month = match.first
      day = match.second
      year = match.third
    case .dayMonthYear:
      day = match.first
      month = match.second
      year = match.third
    case .ambiguousDayMonth:
      year = match.third
      // DD/MM and MM/DD are genuinely undecidable from the digits alone, and
      // guessing wrong moves a purchase by up to eleven months. A component
      // above 12 settles it; when neither does, fall back to the order this
      // device's locale writes dates in — derived from the locale rather than
      // hardcoded to US, because a receipt is almost always printed in the
      // country the phone is set up for.
      if match.first > 12 {
        day = match.first
        month = match.second
      } else if match.second > 12 {
        month = match.first
        day = match.second
      } else if dayFirst {
        day = match.first
        month = match.second
      } else {
        month = match.first
        day = match.second
      }
    }
    // Two-digit years are this century. A till printing "26" in 2026 means
    // 2026; 1926 is not a grocery receipt, and the plausibility window below
    // throws out anything that lands somewhere silly regardless.
    if year < 100 { year += 2000 }

    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    // No time on the paper: midday, not midnight. The date is what matters and
    // midday is the one hour a timezone wobble in either direction cannot drag
    // onto the wrong calendar day.
    components.hour = time?.hour ?? 12
    components.minute = time?.minute ?? 0
    components.second = time?.second ?? 0
    guard let date = calendar.date(from: components) else { return nil }
    // `Calendar` is lenient and rolls 02/30 into March. Round-tripping rejects
    // impossible dates instead of quietly moving them.
    let round = calendar.dateComponents([.year, .month, .day], from: date)
    guard round.year == year, round.month == month, round.day == day else { return nil }
    guard date <= now.addingTimeInterval(futureTolerance) else { return nil }
    guard let floor = calendar.date(byAdding: .year, value: -maxAgeInYears, to: now),
      date >= floor
    else { return nil }
    return date
  }

  /// Whether this locale writes the day before the month in a short numeric
  /// date. Read out of the locale's own format string rather than a country
  /// list, so it follows whatever the user actually set.
  static func localePrefersDayFirst(_ locale: Locale) -> Bool {
    let template = DateFormatter.dateFormat(fromTemplate: "yMd", options: 0, locale: locale)
      ?? "M/d/y"
    guard let day = template.firstIndex(of: "d"), let month = template.firstIndex(of: "M")
    else { return false }
    return day < month
  }
}

/// A very small `NSRegularExpression` wrapper: builds once, hands back typed
/// capture groups, and never traps on a bad pattern.
private struct Pattern {
  private let regex: NSRegularExpression?

  init(_ pattern: String) {
    regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
  }

  struct Match {
    let range: Range<String.Index>
    private let source: String
    private let result: NSTextCheckingResult

    init?(_ result: NSTextCheckingResult, in source: String) {
      guard let range = Range(result.range, in: source) else { return nil }
      self.range = range
      self.source = source
      self.result = result
    }

    func text(_ group: Int) -> String? {
      guard group < result.numberOfRanges,
        let range = Range(result.range(at: group), in: source)
      else { return nil }
      return String(source[range])
    }

    func int(_ group: Int) -> Int? {
      guard let text = text(group) else { return nil }
      return Int(text)
    }
  }

  func matches(in source: String) -> [Match] {
    guard let regex else { return [] }
    let full = NSRange(source.startIndex..., in: source)
    return regex.matches(in: source, options: [], range: full).compactMap { Match($0, in: source) }
  }

  func firstMatch(in source: String) -> Match? { matches(in: source).first }
}
