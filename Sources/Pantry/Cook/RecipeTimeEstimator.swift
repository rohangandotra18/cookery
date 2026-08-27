import Foundation

/// One step, and how long it is likely to take.
struct StepTimeEstimate: Identifiable, Equatable, Sendable {
  var index: Int
  var text: String
  var minutes: Int
  /// True when a duration was actually read out of the prose. False means the
  /// number below is a house guess, and the UI should not offer a timer.
  var isTimed: Bool
  /// True when the clock runs without you: proving, marinating, a long braise.
  var isUnattended: Bool

  var id: Int { index }
}

/// A whole-recipe estimate, honest about which parts are real.
struct TimeEstimate: Equatable, Sendable {
  var totalMinutes: Int
  var activeMinutes: Int
  var unattendedMinutes: Int
  var steps: [StepTimeEstimate]
  /// Steps we could not find a number in.
  var untimedStepCount: Int

  /// True when the total is the recipe's own stated time rather than a parse
  /// of its prose. The UI stops calling it a guess when this is set.
  var isStated = false

  /// True when the prose gave us almost nothing and the total is mostly
  /// house guesses. The UI leans on this to soften the wording.
  var isRough: Bool {
    if isStated { return false }
    return steps.isEmpty || untimedStepCount * 2 > steps.count
  }
}

/// Derives a nominal cook time from instruction prose.
///
/// **This is a guess, and it is worth being clear about how rough a guess.**
/// Where a recipe states its own time, `reconciled(_:statedTotal:)` uses that
/// instead and marks the estimate `isStated`. Most do not — the corpus carried
/// no time at all until the server backfill — so the usual evidence is
/// sentences written for humans. "Simmer for 20 minutes" is a fact; "cook until
/// golden" is not, and no amount of parsing turns it into one.
///
/// So the contract is deliberately modest: read every number that is attached
/// to a unit of time, sum the steps in sequence, attribute a small handling
/// allowance to the steps with no number at all, and mark those steps as
/// untimed so nothing downstream pretends they are measured. The result is a
/// starting point. `CookTimingMemory` is what makes it personal, and after two
/// or three cooks its correction matters far more than this parse does.
enum RecipeTimeEstimator {

  /// Longest single duration we will believe from one step, in minutes.
  /// "Leave overnight" lands here; a 14-hour number is a typo or a smoker.
  static let overnightMinutes = 480

  /// Handling allowance for a step with no number in it.
  static let untimedPrepMinutes = 4
  static let untimedOtherMinutes = 2

  /// The most instructions one step is billed the untimed allowance for.
  ///
  /// `RecipeDetail.steps` merges sentences into steps of about 180 characters,
  /// so one card is routinely three or four things to do. A flat allowance per
  /// step meant a five-sentence prep paragraph cost four minutes while the
  /// same five sentences on their own lines cost twenty — identical work,
  /// priced by where the source happened to put its line breaks. The cap stops
  /// a long paragraph running away in the other direction.
  static let maxUntimedInstructions = 4

  /// How many separate instructions one step holds.
  ///
  /// Counted on the raw text, before `flatten` turns sentence periods into
  /// tokens — the same decimal-safe break `PrepLead.clauses(of:)` makes, so
  /// "1.5 hours" is one instruction and not two. Fragments under twelve
  /// characters are list numbers and abbreviations ("1.", "Mrs."), not
  /// instructions; `RecipeDetail.sentenceSteps` makes the same judgement with
  /// its own length floor.
  static func instructionCount(in raw: String) -> Int {
    let broken = raw.replacingOccurrences(
      of: "(?<![0-9])\\.|\\.(?![0-9])|[!?;]", with: "\n", options: .regularExpression)
    let count = broken
      .split(separator: "\n")
      .filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 }
      .count
    return max(1, min(maxUntimedInstructions, count))
  }

  // MARK: - Public

  static func nominalMinutes(for detail: RecipeDetail) -> TimeEstimate {
    reconciled(nominalMinutes(steps: detail.steps), statedTotal: detail.minutes)
  }

  /// Fits the parsed breakdown to the recipe's own total.
  ///
  /// `RecipeDetail.minutes` was decoded, stored and then read by nothing at
  /// all. That is the reason a recipe card said "35 min" and the screen it
  /// opened said "About 62 min": the card showed the recipe's own figure and
  /// the screen showed this file's guess at it, and neither knew about the
  /// other. The recipe's own figure wins, because it is the one the rest of
  /// the app already shows.
  ///
  /// Two things it will not do. A step that names a number in its own prose
  /// keeps that number — the guided cook puts a timer on it, and a timer that
  /// disagrees with the sentence beside it is worse than no timer. And a
  /// recipe whose prose found real waiting is left alone: a stated total
  /// almost never counts the overnight marinade, so taking it would turn
  /// "about 8 hours, 20 minutes of it hands-on" into "about 45 minutes, none
  /// of it hands-on".
  static func reconciled(_ parsed: TimeEstimate, statedTotal: Int?) -> TimeEstimate {
    guard let stated = statedTotal, stated > 0, stated != parsed.totalMinutes,
      parsed.unattendedMinutes == 0
    else { return parsed }
    var out = parsed
    out.totalMinutes = stated
    out.isStated = true
    let timed = parsed.steps.filter(\.isTimed).reduce(0) { $0 + $1.minutes }
    let guesses = parsed.steps.filter { !$0.isTimed }
    let budget = stated - timed
    // The slack lands on the steps that were house guesses, so the breakdown
    // still adds up to the headline. When there is no slack to spread the
    // header is the recipe's word and the steps stay this file's guess —
    // saying so is better than inventing a distribution.
    guard !guesses.isEmpty, budget >= guesses.count else {
      out.activeMinutes = stated
      return out
    }
    let each = budget / guesses.count
    var remainder = budget % guesses.count
    out.steps = parsed.steps.map { step in
      guard !step.isTimed else { return step }
      var spread = step
      spread.minutes = each + (remainder > 0 ? 1 : 0)
      if remainder > 0 { remainder -= 1 }
      return spread
    }
    out.activeMinutes = stated
    return out
  }

  static func nominalMinutes(steps: [String]) -> TimeEstimate {
    var estimates: [StepTimeEstimate] = []
    for (index, raw) in steps.enumerated() {
      let text = flatten(raw)
      // `flatten` space-pads its result, so a blank line comes back as two
      // spaces — emptiness has to be tested on the content, or the blank step
      // is kept and billed the untimed allowance. Tested on the alphanumerics
      // rather than on whitespace, because a sentence stop now survives
      // flattening: a step of "." would otherwise read as content.
      guard text.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
      let parsed = duration(in: text)
      let unattended = isUnattended(raw, flattened: text, minutes: parsed)
      let minutes: Int
      if let parsed {
        minutes = max(1, Int(parsed.rounded()))
      } else {
        let per = isPrep(text) ? untimedPrepMinutes : untimedOtherMinutes
        minutes = per * instructionCount(in: raw)
      }
      estimates.append(
        StepTimeEstimate(
          index: index,
          text: raw,
          minutes: minutes,
          isTimed: parsed != nil,
          isUnattended: unattended
        ))
    }
    let unattended = estimates.filter(\.isUnattended).reduce(0) { $0 + $1.minutes }
    let total = estimates.reduce(0) { $0 + $1.minutes }
    return TimeEstimate(
      totalMinutes: total,
      activeMinutes: total - unattended,
      unattendedMinutes: unattended,
      steps: estimates,
      untimedStepCount: estimates.filter { !$0.isTimed }.count
    )
  }

  // MARK: - Duration parsing

  /// The longest duration in one step, in minutes, or nil if there is none.
  ///
  /// Longest rather than sum, on purpose. "Simmer for 20 minutes, stirring
  /// every 5" is a twenty-minute step: the second number is a cadence, not
  /// more time, and summing them is how an estimator quietly drifts high.
  static func duration(in flattened: String) -> Double? {
    var text = flattened
    var found: [Double] = []

    if text.range(of: "(^| )overnight($| )", options: .regularExpression) != nil {
      // Capped, because "overnight" means "until you get up" and the estimate
      // has to stay a number. Flagged unattended, so it never inflates the
      // active time the user is actually being asked to spend.
      found.append(Double(overnightMinutes))
    }

    // Ranges first — "10-12 minutes" must not be read as a bare "10" and a
    // bare "12". Each pattern blanks what it consumed for the same reason.
    for value in matches(
      &text,
      pattern: "([0-9]+(?:\\.[0-9]+)?) *(?:-|to) *([0-9]+(?:\\.[0-9]+)?) *(minutes?|mins?|hours?|hrs?)"
        + perSideSuffix,
      transform: { groups in
        guard let low = Double(groups[1]), let high = Double(groups[2]) else { return nil }
        return ((low + high) / 2) * unitScale(groups[3]) * sideMultiplier(groups[4])
      })
    {
      found.append(value)
    }

    // Mixed fractions: "1 1/2 hours".
    for value in matches(
      &text, pattern: "([0-9]+) +([0-9]+) */ *([0-9]+) *(minutes?|mins?|hours?|hrs?)",
      transform: { groups in
        guard let whole = Double(groups[1]), let n = Double(groups[2]), let d = Double(groups[3]),
          d != 0
        else { return nil }
        return (whole + n / d) * unitScale(groups[4])
      })
    {
      found.append(value)
    }

    // Bare fractions: "1/2 hour".
    for value in matches(
      &text, pattern: "([0-9]+) */ *([0-9]+) *(minutes?|mins?|hours?|hrs?)",
      transform: { groups in
        guard let n = Double(groups[1]), let d = Double(groups[2]), d != 0 else { return nil }
        return (n / d) * unitScale(groups[3])
      })
    {
      found.append(value)
    }

    // "1 hour 30 minutes" is one duration in two units, not two durations.
    //
    // It has to run before the plain-number pattern, because `matches` blanks
    // what it consumes: otherwise the loose pattern below sees "1 hour" and
    // "30 minutes" as two separate durations and `found.max()` picks sixty
    // minutes. Every recipe that writes a braise as "2 hours 30 minutes" was
    // being planned, timed and learned from as two hours.
    for value in matches(
      &text,
      // `(?<![0-9.])` so the pattern cannot start inside a decimal. Without it
      // "boil 1.5 hours 10 minutes in" matched at the "5" and read five hours
      // ten minutes — 310 minutes for a ninety-minute boil.
      pattern: "(?<![0-9.])([0-9]+) *(?:hours?|hrs?) *(?:and +)?([0-9]+) *(?:minutes?|mins?)",
      transform: { groups in
        guard let hours = Double(groups[1]), let mins = Double(groups[2]) else { return nil }
        return hours * 60 + mins
      })
    {
      found.append(value)
    }

    // Plain numbers.
    for value in matches(
      &text,
      pattern: "([0-9]+(?:\\.[0-9]+)?) *(minutes?|mins?|hours?|hrs?|seconds?|secs?)"
        + perSideSuffix,
      transform: { groups in
        guard let amount = Double(groups[1]) else { return nil }
        return amount * unitScale(groups[2]) * sideMultiplier(groups[3])
      })
    {
      found.append(value)
    }

    // Written-out durations. Recipe prose is full of them and they carry real
    // information — "half an hour" is as precise as "30 minutes".
    // Longest phrase first, and each match is blanked: otherwise "half an
    // hour" also satisfies "an hour" and max() quietly turns thirty minutes
    // into sixty.
    for (phrase, minutes) in wordedDurations {
      while let range = text.range(of: "(^| )" + phrase + "($| )", options: .regularExpression) {
        found.append(minutes)
        text.replaceSubrange(range, with: String(repeating: " ", count: text[range].count))
      }
    }

    guard let best = found.max() else { return nil }
    return min(best, Double(overnightMinutes))
  }

  /// Trailing "each side" and friends, captured as an optional group so the
  /// doubling lands on the duration the phrase is actually attached to.
  ///
  /// Doubling `found.max()` after the fact was wrong in any sentence carrying
  /// more than one number: "fry 3 minutes each side, then rest for 10 minutes"
  /// doubled the resting, not the frying, and reported twenty.
  private static let perSideSuffix =
    "( *(?:on )?(?:each|per|both) sides?| *on each)?"

  private static func sideMultiplier(_ suffix: String) -> Double {
    suffix.trimmingCharacters(in: .whitespaces).isEmpty ? 1 : 2
  }

  private static let wordedDurations: [(String, Double)] = [
    ("half an hour", 30),
    ("quarter of an hour", 15),
    ("an hour", 60),
    ("a couple of minutes", 2),
    ("a few minutes", 3),
    ("a minute", 1),
    ("a moment", 1),
  ]

  private static func unitScale(_ unit: String) -> Double {
    if unit.hasPrefix("h") { return 60 }
    if unit.hasPrefix("s") { return 1.0 / 60 }
    return 1
  }

  /// Runs `pattern` over `text`, blanking every match so a later, looser
  /// pattern cannot claim the same digits twice.
  private static func matches(
    _ text: inout String, pattern: String, transform: ([String]) -> Double?
  ) -> [Double] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    let results = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !results.isEmpty else { return [] }
    var values: [Double] = []
    var mutable = text
    // Back to front, so the earlier ranges stay valid as we blank the later ones.
    for result in results.reversed() {
      var groups: [String] = []
      for i in 0..<result.numberOfRanges {
        let range = result.range(at: i)
        groups.append(range.location == NSNotFound ? "" : ns.substring(with: range))
      }
      if let value = transform(groups), let swiftRange = Range(result.range, in: mutable) {
        values.append(value)
        mutable.replaceSubrange(
          swiftRange, with: String(repeating: " ", count: mutable[swiftRange].count))
      }
    }
    text = mutable
    return values
  }

  // MARK: - Classification

  /// Steps where the clock runs without you.
  ///
  /// No bare "leave" here: `word(_:_:)` appends an optional plural, so "leave"
  /// also matches "bay leaves", "coriander leaves" and "basil leaves" — and a
  /// step that is entirely hands-on would be drawn with an hourglass and
  /// subtracted from the active time. The verb forms live in
  /// `unattendedPhrases` instead, where nothing can pluralise them.
  private static let unattendedWords = [
    "overnight", "marinate", "marinated", "marinating", "marinade", "chill", "chilled",
    "chilling", "refrigerate", "refrigerated", "cool", "cooled",
    "cooling", "soak", "soaked", "soaking", "rise", "rising", "prove", "proving", "freeze",
    "set aside",
    // "rest", "resting", "stand" and "frozen" used to be here and are not any
    // more. Each is a false friend in ordinary hands-on prose: "stir in the
    // rest of the cream", "beat in a stand mixer", "add the frozen peas" — all
    // of them drew an hourglass on a step the cook has to be present for, and
    // subtracted its minutes from the active time the coach quotes. The verb
    // senses are matched as bounded phrases below, where nothing can widen
    // them.
  ]

  /// Matched literally, with word boundaries and no suffix expansion.
  private static let unattendedPhrases = [
    "leave to", "leave it", "leave them", "leave for", "leave in", "leave until",
    "leave overnight", "leave the dough", "leaving it", "left to",
    // The resting and standing senses, each pinned to a following word so the
    // noun "the rest" and the compound "stand mixer" cannot match.
    "rest for", "rest in", "rest until", "rest at", "to rest", "let it rest",
    "let them rest", "leave to rest", "resting for", "rested for",
    "stand for", "stand until", "stand at", "to stand", "let it stand",
    "let them stand", "standing for",
  ]

  /// Long, low, lid-on cooking. Unattended once it is long enough to walk away
  /// from — five minutes of simmering is stirring, ninety is not.
  private static let passiveCookingWords = [
    "simmer", "simmering", "bake", "baking", "roast", "roasting", "braise", "braising", "stew",
    "stewing", "steep", "steeping", "slow cook", "poach", "poaching",
  ]

  private static let prepWords = [
    "chop", "chopped", "slice", "sliced", "dice", "diced", "mince", "minced", "peel", "peeled",
    "grate", "grated", "whisk", "mix", "combine", "stir", "season", "preheat", "arrange",
    "drain", "transfer", "spread", "sprinkle", "toss", "beat", "knead", "roll", "assemble",
    "garnish", "serve", "pour", "measure", "wash", "rinse", "trim",
  ]

  /// Filler that carries no instruction of its own: "about 20 minutes" is the
  /// tail of the clause before it, not a clause.
  private static let clauseFiller: Set<String> = [
    "about", "around", "approximately", "roughly", "at", "least", "up", "to",
    "or", "so", "a", "an", "the", "for", "another", "further", "more", "then",
    "and", "plus", "extra", "longer", "of", "in", "-",
  ]

  /// True when a clause is nothing but a duration and filler.
  private static func isBareDuration(_ clause: String) -> Bool {
    let words = clause.split(separator: " ").map(String.init)
    guard !words.isEmpty else { return false }
    var sawDuration = false
    for word in words {
      if word.first?.isNumber == true { continue }
      if ["minute", "minutes", "min", "mins", "hour", "hours", "hr", "hrs"].contains(word) {
        sawDuration = true
        continue
      }
      if clauseFiller.contains(word) { continue }
      return false
    }
    return sawDuration
  }

  /// One step split at its clause and sentence breaks.
  ///
  /// Split on the RAW text, before `flatten` folds commas away, and flattened
  /// one clause at a time — `flatten` pads what it is given, and every
  /// `word`/`phrase` test needs that padding at both ends.
  ///
  /// Not split on "until" or "before": `unattendedPhrases` contains "leave
  /// until", "rest until" and "stand until", and breaking there would destroy
  /// the phrases this exists to read correctly.
  static func clauses(of raw: String) -> [String] {
    let stopped = raw.replacingOccurrences(
      of: "(?<![0-9])\\.|\\.(?![0-9])", with: ";", options: .regularExpression)
    // "and" and "then" join two actions as often as a comma does: "fry for 10
    // minutes and set aside".
    let joined = stopped.replacingOccurrences(
      of: "(?i)\\b(?:and then|then|and)\\b", with: ";", options: .regularExpression)
    let pieces = joined
      .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" })
      .map { flatten(String($0)) }
      .filter { $0.rangeOfCharacter(from: .alphanumerics) != nil }
    // Recipes routinely park the duration in a trailing fragment — "leave
    // until doubled in size, about 1 hour". Split alone, that fragment loses
    // the word that says what kind of wait it is, so it merges back.
    var merged: [String] = []
    for piece in pieces {
      if isBareDuration(piece), let last = merged.last {
        merged[merged.count - 1] = flatten(last + " " + piece)
      } else {
        merged.append(piece)
      }
    }
    return merged
  }

  /// Whether the clock runs without you.
  ///
  /// Judged on the clause the duration actually came from, not on the whole
  /// step. A step is routinely several sentences — `RecipeDetail.steps` packs
  /// them to about 180 characters on purpose — and asking the whole step meant
  /// one trailing waiting word took the entire step off the hands-on total.
  /// "Fry the onions for 10 minutes, then set aside" is ten minutes of frying;
  /// it used to report zero minutes hands-on, because setting something aside
  /// is unattended and takes no time at all.
  private static func isUnattended(_ raw: String, flattened text: String, minutes: Double?) -> Bool {
    let pieces = clauses(of: raw)
    // One clause, or none we could split out: the old whole-step test is the
    // right answer and the only one available.
    guard pieces.count > 1 else { return isUnattended(clause: text, minutes: minutes) }
    // The clause carrying the step's duration is the one that decides. A step
    // with no duration falls back to "does any clause say to walk away".
    if let minutes {
      for piece in pieces {
        guard let own = duration(in: piece), abs(own - minutes) < 0.5 else { continue }
        return isUnattended(clause: piece, minutes: own)
      }
    }
    return pieces.contains { isUnattended(clause: $0, minutes: nil) }
  }

  private static func isUnattended(clause text: String, minutes: Double?) -> Bool {
    if unattendedWords.contains(where: { word(text, $0) }) { return true }
    if unattendedPhrases.contains(where: { phrase(text, $0) }) { return true }
    guard let minutes, minutes >= 15 else { return false }
    return passiveCookingWords.contains { word(text, $0) }
  }

  private static func isPrep(_ text: String) -> Bool {
    prepWords.contains { word(text, $0) }
  }

  private static func word(_ text: String, _ keyword: String) -> Bool {
    let pattern = "(^| )" + NSRegularExpression.escapedPattern(for: keyword) + "(s|es|d|ed|ing)?($| )"
    return text.range(of: pattern, options: .regularExpression) != nil
  }

  /// Word-bounded, and exactly as written — no auto-pluralising.
  private static func phrase(_ text: String, _ keyword: String) -> Bool {
    let pattern = "(^| )" + NSRegularExpression.escapedPattern(for: keyword) + "($| )"
    return text.range(of: pattern, options: .regularExpression) != nil
  }

  /// Lowercase, accent-folded, dash-normalised, space-padded. Digits, slashes
  /// and dashes survive because the durations are made of them ("1/2 hour",
  /// "10-12 minutes").
  ///
  /// A decimal point stays attached to its digits; a sentence stop becomes a
  /// token of its own. Both halves of that are load-bearing.
  ///
  /// The stop has to stop being part of the word, or "leave overnight." with
  /// its period still attached fails a `(^| )overnight($| )` boundary test and
  /// the whole step silently becomes untimed. But it cannot vanish either: it
  /// used to be replaced with a plain space, which glued two sentences into
  /// one and let the "N hours M minutes" pattern read straight across the
  /// break. "Bake for 1 hour. 30 minutes in, cover with foil." became
  /// " bake for 1 hour 30 minutes in cover with foil " and was reported as a
  /// ninety-minute bake — presented as a measured time, not a guess.
  static func flatten(_ raw: String) -> String {
    let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
      .replacingOccurrences(of: "\u{2013}", with: "-")
      .replacingOccurrences(of: "\u{2014}", with: "-")
    let withoutSentencePeriods = folded.replacingOccurrences(
      of: "(?<![0-9])\\.|\\.(?![0-9])", with: " . ", options: .regularExpression)
    let flattened = withoutSentencePeriods.replacingOccurrences(
      of: "[^a-z0-9'./ -]+", with: " ", options: .regularExpression)
    let collapsed = flattened.replacingOccurrences(
      of: " +", with: " ", options: .regularExpression)
    return " " + collapsed.trimmingCharacters(in: .whitespaces) + " "
  }
}
