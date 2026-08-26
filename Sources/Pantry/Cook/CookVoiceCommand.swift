import Foundation

/// What the cook just said, understood.
///
/// Pure, `nonisolated`, and deliberately separate from the microphone: the
/// hard part of hands-free cooking is not capturing audio, it is deciding
/// whether "what's next?" means *advance the recipe* or *tell me what is
/// coming*. That decision is a string function, so it is testable without a
/// device, a permission prompt, or a person talking into a laptop.
enum CookVoiceCommand: Equatable, Sendable {
  case next
  case back
  case repeatStep
  case start
  case finish
  case quiet
  /// Anything that is not an instruction to the screen: pass it to the coach.
  case question(String)

  /// Words that open a question. A phrase starting with one of these is asking
  /// for an answer, never driving the screen — which is the whole reason
  /// "what's next?" does not skip a step. Getting that backwards is expensive:
  /// the user asks what is coming, the recipe jumps forward, and they have lost
  /// their place with their hands full.
  static let questionOpeners: Set<String> = [
    "what", "whats", "what's", "how", "when", "where", "why", "which", "who",
    "can", "could", "should", "do", "does", "did", "is", "are", "am", "was",
    "tell", "remind", "say",
  ]

  /// Phrases that move the recipe on. Matched as whole phrases against the
  /// *entire* utterance rather than searched for inside it: "add the next
  /// handful of spinach" contains "next" and is a step being read back, not an
  /// instruction to skip one.
  private static let exact: [(phrase: String, command: CookVoiceCommand)] = [
    ("next", .next), ("next step", .next), ("go on", .next), ("carry on", .next),
    ("continue", .next), ("move on", .next), ("done", .next), ("ok next", .next),
    ("okay next", .next), ("got it", .next), ("finished", .next),

    ("back", .back), ("go back", .back), ("previous", .back), ("previous step", .back),
    ("last step", .back), ("step back", .back),

    ("repeat", .repeatStep), ("again", .repeatStep), ("say that again", .repeatStep),
    ("repeat that", .repeatStep), ("one more time", .repeatStep),
    ("read that again", .repeatStep), ("sorry what", .repeatStep),

    ("start", .start), ("start cooking", .start), ("lets go", .start), ("let's go", .start),
    ("begin", .start), ("start the recipe", .start),

    ("finish", .finish), ("im done", .finish), ("i'm done", .finish),
    ("all done", .finish), ("thats it", .finish), ("that's it", .finish),

    ("stop", .quiet), ("quiet", .quiet), ("be quiet", .quiet), ("shush", .quiet),
    ("stop talking", .quiet), ("hush", .quiet), ("shut up", .quiet),
  ]

  /// Reads one utterance.
  ///
  /// Returns nil for silence or noise, so a caller can ignore it rather than
  /// asking the coach a question made of nothing.
  static func parse(_ heard: String) -> CookVoiceCommand? {
    let normalized = normalize(heard)
    guard !normalized.isEmpty else { return nil }

    // A phrase that *is* a command is a command, whatever it starts with.
    // Checked first because two of them open with a question word — "say that
    // again" and "sorry what" are both requests to repeat — and the opener
    // rule below would file them as questions for the coach to answer.
    if let hit = exact.first(where: { $0.phrase == normalized }) { return hit.command }

    // Otherwise a question opener settles it. Nothing in the phrase list
    // above is a prefix of a real question, so this cannot swallow one.
    if let first = normalized.split(separator: " ").first,
      questionOpeners.contains(String(first))
    {
      return .question(cleaned(heard))
    }

    // Politeness and filler around a bare command: "ok, next please".
    let stripped = strippingFiller(normalized)
    if stripped != normalized, !stripped.isEmpty,
      let hit = exact.first(where: { $0.phrase == stripped })
    {
      return hit.command
    }

    // Too short to be a question and not a command: almost always a misheard
    // fragment of the kitchen rather than something addressed to the phone.
    guard normalized.count >= 4 else { return nil }
    return .question(cleaned(heard))
  }

  /// Lowercased, punctuation dropped, whitespace collapsed.
  ///
  /// Its own function rather than `UtensilExtractor.normalize` because that one
  /// also strips apostrophes, and "what's" losing its apostrophe is fine while
  /// "let's" and "i'm" have to survive to match the phrase list above.
  static func normalize(_ raw: String) -> String {
    let lowered = raw.lowercased()
    var out = ""
    out.reserveCapacity(lowered.count)
    var lastWasSpace = true
    for character in lowered {
      if character.isLetter || character.isNumber || character == "'" || character == "\u{2019}" {
        // Curly apostrophes come out of dictation; fold them so one spelling
        // reaches the phrase list.
        out.append(character == "\u{2019}" ? "'" : character)
        lastWasSpace = false
      } else if !lastWasSpace {
        out.append(" ")
        lastWasSpace = true
      }
    }
    return out.trimmingCharacters(in: .whitespaces)
  }

  private static let filler: Set<String> = [
    "ok", "okay", "please", "now", "then", "just", "um", "uh", "er", "so", "yeah", "yep",
    "right", "alright", "hey", "cookery", "and",
  ]

  private static func strippingFiller(_ normalized: String) -> String {
    normalized
      .split(separator: " ")
      .filter { !filler.contains(String($0)) }
      .joined(separator: " ")
  }

  /// The question as the coach should see it: trimmed, with dictation's
  /// trailing punctuation left alone because `CookNarrator` copes with it.
  private static func cleaned(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
