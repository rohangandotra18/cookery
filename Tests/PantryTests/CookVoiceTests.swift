import Foundation
import Testing

@testable import Cookery

/// The grammar behind hands-free cooking.
///
/// Worth testing hard and worth testing here rather than on a device: this is
/// the part that decides whether "what's next?" *answers* or *skips a step*,
/// and getting that backwards loses the user's place in a recipe with their
/// hands full. Nothing in this file needs a microphone.
struct CookVoiceCommandTests {

  @Test func bareCommandsDriveTheScreen() {
    #expect(CookVoiceCommand.parse("next") == .next)
    #expect(CookVoiceCommand.parse("Next step") == .next)
    #expect(CookVoiceCommand.parse("carry on") == .next)
    #expect(CookVoiceCommand.parse("go back") == .back)
    #expect(CookVoiceCommand.parse("previous step") == .back)
    #expect(CookVoiceCommand.parse("repeat that") == .repeatStep)
    #expect(CookVoiceCommand.parse("say that again") == .repeatStep)
    #expect(CookVoiceCommand.parse("start cooking") == .start)
    #expect(CookVoiceCommand.parse("stop talking") == .quiet)
    #expect(CookVoiceCommand.parse("I'm done") == .finish)
  }

  /// The distinction the whole type exists for.
  @Test func aQuestionAboutWhatIsNextDoesNotSkipAStep() {
    #expect(CookVoiceCommand.parse("what's next?") == .question("what's next?"))
    #expect(CookVoiceCommand.parse("what is the next step") == .question("what is the next step"))
    #expect(CookVoiceCommand.parse("how long do I leave it") != .next)
  }

  @Test func everyQuestionOpenerRoutesToTheCoach() {
    for opener in ["what", "how", "when", "why", "which", "can", "should", "is", "are"] {
      let asked = "\(opener) do I need for this"
      #expect(CookVoiceCommand.parse(asked) == .question(asked), "opener: \(opener)")
    }
  }

  /// Dictation puts politeness and filler around everything.
  @Test func fillerAroundACommandIsStripped() {
    #expect(CookVoiceCommand.parse("ok next please") == .next)
    #expect(CookVoiceCommand.parse("right, go back") == .back)
    #expect(CookVoiceCommand.parse("um, repeat") == .repeatStep)
  }

  /// A step being read back contains command words. Matching them anywhere in
  /// the utterance would make the recipe drive itself.
  @Test func aCommandWordInsideASentenceIsNotACommand() {
    #expect(CookVoiceCommand.parse("add the next handful of spinach") != .next)
    #expect(CookVoiceCommand.parse("stir in the rest of the cream") != .back)
    #expect(CookVoiceCommand.parse("put it back in the oven") != .back)
  }

  @Test func silenceAndNoiseAreIgnored() {
    #expect(CookVoiceCommand.parse("") == nil)
    #expect(CookVoiceCommand.parse("   ") == nil)
    #expect(CookVoiceCommand.parse("...") == nil)
    // Too short to be a question and not a command: a fragment of the kitchen,
    // not something addressed to the phone.
    #expect(CookVoiceCommand.parse("mm") == nil)
    #expect(CookVoiceCommand.parse("uh") == nil)
  }

  /// Dictation emits curly apostrophes; the phrase list is written with
  /// straight ones.
  @Test func curlyAndStraightApostrophesAreOneSpelling() {
    #expect(CookVoiceCommand.parse("let\u{2019}s go") == .start)
    #expect(CookVoiceCommand.parse("let's go") == .start)
    #expect(CookVoiceCommand.parse("that\u{2019}s it") == .finish)
  }

  @Test func normalizeKeepsWordsAndDropsPunctuation() {
    #expect(CookVoiceCommand.normalize("Next, step!") == "next step")
    #expect(CookVoiceCommand.normalize("  HOW  LONG?  ") == "how long")
    #expect(CookVoiceCommand.normalize("don't") == "don't")
  }

  /// The question text handed to the coach is what the cook actually said, not
  /// the normalized form — `CookNarrator` does its own normalizing and reads
  /// better prose out of the original.
  @Test func theQuestionKeepsItsOriginalWording() {
    guard case .question(let asked)? = CookVoiceCommand.parse("How much garlic do I need?") else {
      Issue.record("expected a question")
      return
    }
    #expect(asked == "How much garlic do I need?")
  }
}

/// The routes the ask box takes for a spoken question.
struct CookNarratorRoutingTests {

  private func plan() -> CookPlan {
    CookPlan.build(
      detail: RecipeDetail(
        id: "1",
        name: "Stir fry",
        category: "Chicken",
        area: "Test",
        instructions: "Heat the wok until it smokes.\r\nAdd the garlic and fry for 2 minutes.",
        thumbnailURL: nil,
        youtubeURL: nil,
        tags: [],
        ingredients: [
          RecipeIngredient(name: "Garlic", measure: "3 cloves"),
          RecipeIngredient(name: "Chicken thigh", measure: "400 g"),
        ]),
      servings: 2,
      inventory: UtensilInventory.basicKitchen())
  }

  /// The commonest way anyone phrases this, and it used to fall through to the
  /// catch-all: `UtensilExtractor.normalize` keeps apostrophes, so the
  /// apostrophe-free needle never matched "don't have".
  @Test func everySpellingOfDontHaveReachesTheEquipmentAnswer() {
    let plan = plan()
    let catchAll = "I can only answer"
    for asked in [
      "I don't have a wok", "I dont have a wok", "I do not have a wok",
      "I haven't got a wok",
    ] {
      let answer = CookNarrator.answer(asked, plan: plan)
      #expect(!answer.hasPrefix(catchAll), "fell through: \(asked)")
    }
  }

  @Test func askingHowMuchOfAnIngredientQuotesThePlan() {
    let answer = CookNarrator.answer("how much garlic?", plan: plan())
    #expect(answer.lowercased().contains("garlic"))
    #expect(!answer.hasPrefix("I can only answer"))
  }
}
