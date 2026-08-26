import Foundation

/// How far ahead of dinner a dish has to be started.
///
/// The corpus has no "prep ahead" field, so this reads the prose — the same
/// place `RecipeTimeEstimator` reads cook times from. It asks a different
/// question, though. The estimator budgets the time you *spend*, and caps any
/// single wait at eight hours because it has to end up with a number a coach
/// can quote. This one only cares whether a wait is too long to fit inside the
/// day the dish is due: an overnight soak, a marinade, a prove, a long chill,
/// a brine.
///
/// Durations come from `RecipeTimeEstimator.duration(in:)` rather than from a
/// parser of its own, so the two can never read the same sentence differently.
/// The one thing added here is the figure past the estimator's cap: a
/// twenty-four hour ferment comes back from the estimator as eight hours, and
/// a card that says "start this the night before" for a two-day cure is worse
/// than saying nothing. So the "N hours"/"N days" the estimator already
/// matched is re-read, and only used to lift the cap — never to disagree about
/// which number in the sentence is the duration.
enum PrepLead {

  /// A wait of this many hours or more cannot be started and finished on the
  /// day the dish is due.
  ///
  /// Eight, not twenty-four, and the difference matters. The dish this is for
  /// is the one with an overnight soak: eight or twelve hours, not twenty-five.
  /// By breakfast on the day it is due it is already too late to start it. The
  /// question is whether the wait fits inside the day, not whether it crosses a
  /// calendar boundary.
  static let sameDayLimitHours = 8

  /// One wait long enough to matter.
  struct Wait: Equatable, Sendable {
    var hours: Int
    /// A whole clause — "it marinates overnight", "the dough proves for 12
    /// hours" — so a caller can drop it into a sentence of its own without
    /// knowing what kind of wait it is.
    var reason: String

    /// The same clause as a sentence on its own.
    var sentence: String {
      guard let first = reason.first else { return "" }
      return first.uppercased() + reason.dropFirst() + "."
    }
  }

  // MARK: - The contract

  /// Hours of lead time before this dish can be on the table. 0 when it can be
  /// started and finished in one sitting.
  static func hours(for detail: RecipeDetail) -> Int {
    longestWait(in: detail)?.hours ?? 0
  }

  /// "Start this the night before — it marinates for 8 hours." nil when there
  /// is no lead time.
  static func advice(for detail: RecipeDetail) -> String? {
    guard let wait = longestWait(in: detail) else { return nil }
    return advice(for: wait)
  }

  static func advice(for wait: Wait) -> String {
    "\(opening(hours: wait.hours)) — \(wait.reason)."
  }

  /// The longest wait in the recipe, or nil when nothing in it has to be
  /// started early.
  static func longestWait(in detail: RecipeDetail) -> Wait? {
    lines(of: detail).compactMap(wait(in:)).max { $0.hours < $1.hours }
  }

  // MARK: - Reading the recipe

  /// Ingredients as well as method.
  ///
  /// "200g dried chickpeas, soaked overnight" is where a great many recipes
  /// keep the one instruction that has to happen a day early. The method then
  /// opens with "drain the chickpeas" and never mentions the soak at all, so a
  /// scan of the steps alone reads the dish as a weeknight dinner.
  private static func lines(of detail: RecipeDetail) -> [String] {
    detail.steps + detail.ingredients.map { "\($0.measure) \($0.name)" }
  }

  /// The wait named in one line, if it is long enough to count.
  ///
  /// A clause at a time, and the longest of them. A keyword at one end of a
  /// line and a figure at the other are usually not about each other: "smoke
  /// the brisket for 8 hours, then chill for 20 minutes before slicing" read
  /// as an eight-hour chill, because the kind came from the second half and
  /// the number from the first. The card then told people to start the night
  /// before for a dish that is smoked on the day.
  private static func wait(in raw: String) -> Wait? {
    // The whole line's kind, worked out once and handed down. A clause on its
    // own cannot tell "marinate for up to 24 hours" from "freeze for up to 3
    // days" — see `isKeepingAdvice`.
    let lineKind = kind(in: RecipeTimeEstimator.flatten(raw))
    return clauses(of: raw)
      .compactMap { wait(inClause: $0, lineKind: lineKind) }
      .max { $0.hours < $1.hours }
  }

  /// One line split at its clause and sentence breaks.
  ///
  /// Split on the raw text, before `RecipeTimeEstimator.flatten` folds
  /// sentence periods into spaces, and flattened one clause at a time —
  /// `flatten` pads what it is given with spaces, and every `phrase` test
  /// needs that padding at both ends of the clause.
  ///
  /// Sentence stops count as breaks, not only commas: `RecipeDetail.steps`
  /// merges short sentences into steps of about 180 characters, so a real
  /// instruction and the line about the leftovers routinely share a step.
  private static func clauses(of raw: String) -> [String] {
    // A period between digits is a decimal point — "1.5 hours" — not a stop.
    // The same distinction `flatten` makes.
    let broken = raw.replacingOccurrences(
      of: "(?<![0-9])\\.|\\.(?![0-9])", with: ";", options: .regularExpression)
    return broken
      .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
      .map { RecipeTimeEstimator.flatten(String($0)) }
      .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
  }

  /// The wait named in one clause. `text` is already flattened and padded.
  /// `lineKind` is the kind read off the whole line, which is what decides
  /// whether a "up to" ceiling is storage advice or a real make-ahead.
  private static func wait(inClause text: String, lineKind: Kind?) -> Wait? {
    let waitKind = kind(in: text)
    let overnight = sawOvernight(text, kind: waitKind)

    // "Store in the fridge for up to 3 days" is where to put what is left, not
    // a three-day chill — but "fridge" is a kind and "3 days" is a figure, so
    // it used to produce a card at the top of the tab telling someone to start
    // a forty-minute dish three days early. Closing prose like this is common
    // in the Gutenberg and Wikibooks side of the corpus.
    //
    // "Store in the fridge overnight" is the other side of the line and stays:
    // nobody describes how long leftovers keep by saying "overnight", so the
    // word is enough to read the clause as an instruction again.
    if !overnight && isKeepingAdvice(text, lineKind: lineKind) { return nil }

    // The estimator's answer first. At the cap it means "eight hours or more,
    // or the word overnight", which is exactly the line this cares about.
    let capped = RecipeTimeEstimator.duration(in: text)
      .map { $0 >= Double(RecipeTimeEstimator.overnightMinutes) } ?? false
    let named = namedLongHours(in: text) ?? 0
    let hours = max(named, capped ? RecipeTimeEstimator.overnightMinutes / 60 : 0)
    guard hours >= sameDayLimitHours else { return nil }

    // A long number on its own is not a lead time. "Smoke the brisket for 8
    // hours" is a long day in the kitchen, not something to start last night,
    // and surfacing it the evening before would be wrong every time. So the
    // line has to either name the kind of wait it is, say "overnight", or run
    // to a full day.
    guard waitKind != nil || overnight || hours >= 24 else { return nil }

    let time = overnight && hours <= 12 ? "overnight" : timePhrase(hours: hours)
    return Wait(hours: hours, reason: (waitKind ?? .wait).clause(time))
  }

  /// "for 12 hours", "for a day", "for 2 days".
  private static func timePhrase(hours: Int) -> String {
    if hours == 24 { return "for a day" }
    if hours >= 48, hours % 24 == 0 { return "for \(hours / 24) days" }
    return "for \(hours) hours"
  }

  private static func opening(hours: Int) -> String {
    guard hours >= 24 else { return "Start this the night before" }
    let days = Int((Double(hours) / 24).rounded(.up))
    switch days {
    case ...1: return "Start this the day before"
    case 2: return "Start this two days ahead"
    case 3: return "Start this three days ahead"
    default: return "Start this \(days) days ahead"
    }
  }

  // MARK: - What kind of wait

  private enum Kind {
    case marinade, brine, soak, prove, ferment, freeze, chill, wait

    /// Written so it reads with either time phrase: "it marinates overnight"
    /// and "it marinates for 12 hours" are both sentences.
    func clause(_ time: String) -> String {
      switch self {
      case .marinade: "it marinates \(time)"
      case .brine: "it brines \(time)"
      case .soak: "it soaks \(time)"
      case .prove: "the dough proves \(time)"
      case .ferment: "it ferments \(time)"
      case .freeze: "it freezes \(time)"
      case .chill: "it chills \(time)"
      case .wait: "it sits \(time)"
      }
    }
  }

  /// Checked in this order, and the order is deliberate: "marinate, then chill
  /// overnight" is a marinade, and `chill` turns up alongside most of the
  /// others, so it is asked last.
  private static let kindWords: [(Kind, [String])] = [
    (.marinade, ["marinate", "marinated", "marinating", "marinade", "marinades"]),
    (.brine, ["brine", "brined", "brining"]),
    (.soak, ["soak", "soaked", "soaking"]),
    (.prove, ["prove", "proved", "proving", "proof", "proofed", "proofing", "rise", "rising"]),
    (.ferment, ["ferment", "fermented", "fermenting", "fermentation"]),
    (.freeze, ["freeze", "frozen", "freezing"]),
    (.chill, ["chill", "chilled", "chilling", "refrigerate", "refrigerated", "refrigerating", "fridge"]),
  ]

  private static func kind(in text: String) -> Kind? {
    kindWords.first { _, words in words.contains { phrase(text, $0) } }?.0
  }

  /// Words that turn a clause from an instruction into advice about the
  /// leftovers.
  private static let keepingWords = [
    "keep", "keeps", "keeping", "store", "stores", "stored", "storing",
    "leftover", "leftovers", "lasts", "will last",
  ]

  /// Whether this clause is telling you how long the food survives rather than
  /// how long to wait before you eat it.
  ///
  /// The keeping words are unconditional. "Up to" is not, and getting that
  /// wrong cost real waits: "freeze for up to 3 days" names no keeping word at
  /// all, so the ceiling is the only thing that gives it away — but "marinate
  /// the beef for up to 24 hours" and "soak the beans for 8 hours or up to 12"
  /// are the standard way to write the far end of a genuine make-ahead, and
  /// suppressing those threw away exactly the recipes this type exists to
  /// surface. So a ceiling only reads as storage on a line whose kind is a
  /// storage kind — chilling, freezing, or no named kind at all.
  private static func isKeepingAdvice(_ text: String, lineKind: Kind?) -> Bool {
    if keepingWords.contains(where: { phrase(text, $0) }) { return true }
    guard lineKind == nil || lineKind == .freeze || lineKind == .chill else { return false }
    return phrase(text, "up to")
  }

  /// Phrases that mean "not today" on their own.
  private static let overnightPhrases = [
    "overnight", "the night before", "night before", "the day before", "day before",
  ]

  /// Phrases that mean "not today" only next to a wait we recognise. On their
  /// own they are as likely to be "even better the next day", which is praise
  /// for the leftovers rather than an instruction.
  private static let nextDayPhrases = [
    "the next day", "next day", "the following day", "following day",
  ]

  private static func sawOvernight(_ text: String, kind: Kind?) -> Bool {
    if overnightPhrases.contains(where: { phrase(text, $0) }) { return true }
    return kind != nil && nextDayPhrases.contains { phrase(text, $0) }
  }

  /// The longest "N hours" or "N days" written in the line, in hours.
  ///
  /// This exists only to see past `RecipeTimeEstimator`'s eight-hour cap, and
  /// days are a unit it does not read at all — its scale runs seconds to
  /// hours. Nothing here decides *whether* there is a wait; that is still the
  /// estimator's answer.
  private static func namedLongHours(in text: String) -> Int? {
    var best: Int?
    for (pattern, scale) in [("([0-9]+) *days?", 24), ("([0-9]+) *(?:hours?|hrs?)", 1)] {
      guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
      let ns = text as NSString
      for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        let range = match.range(at: 1)
        guard range.location != NSNotFound, let value = Int(ns.substring(with: range)) else {
          continue
        }
        let hours = value * scale
        best = max(best ?? 0, hours)
      }
    }
    return best
  }

  // MARK: - Matching

  /// Word-bounded and exactly as written — no auto-pluralising, which is why
  /// every form is spelled out in `kindWords` above. `RecipeTimeEstimator`
  /// learned this the hard way: a keyword matched with a `(s|es|d|ed|ing)?`
  /// suffix turns "leave" into "bay leaves".
  ///
  /// `RecipeTimeEstimator.flatten` pads the text with spaces and strips
  /// sentence periods, so "soak overnight." still matches at the end of a
  /// step.
  private static func phrase(_ text: String, _ keyword: String) -> Bool {
    let pattern = "(^| )" + NSRegularExpression.escapedPattern(for: keyword) + "($| )"
    return text.range(of: pattern, options: .regularExpression) != nil
  }
}
