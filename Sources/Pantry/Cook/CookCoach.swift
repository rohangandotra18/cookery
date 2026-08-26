import Foundation
import Observation

#if canImport(FoundationModels)
  import FoundationModels

  /// The shape of one taught step.
  ///
  /// Constrained decoding rather than "please answer in JSON": the model cannot
  /// return a field this type does not have, which is one less way for a
  /// hallucinated quantity to reach a kitchen.
  ///
  /// The fields are the pieces a person teaching you cooking actually hands
  /// over — the instruction, the reason it exists, the sense cue, the usual
  /// mistake and the way back from it. They are kept apart rather than asked
  /// for as one paragraph because the screen shows them as separate quiet
  /// lines, and because only some of them are worth hearing a second time. Each
  /// guide repeats the rule about quantities: a schema is not a promise, and
  /// the model is being told the same thing in five places on purpose.
  @available(iOS 26.0, *)
  @Generable(
    description: "One cooking step, taught out loud, grounded entirely in the supplied brief.")
  struct CoachStepScript {
    @Guide(
      description:
        "The step said out loud in one or two short sentences, speaking to the cook as 'you'. Keep every quantity, temperature and time exactly as supplied and add none of your own. No lists, no markdown."
    )
    var line: String

    @Guide(
      description:
        "Why this step is here, in one sentence — what it is doing to the food. Contains no quantity, temperature or time. Empty string if saying it would mean guessing."
    )
    var reason: String

    @Guide(
      description:
        "One sentence on what to look, smell, listen or feel for while this is going right. Contains no quantity, temperature or time. Empty string if the brief gives none."
    )
    var watchFor: String

    @Guide(
      description:
        "The mistake people usually make on a step like this, in one sentence. Contains no quantity, temperature or time. Empty string if there is no obvious one."
    )
    var commonMistake: String

    @Guide(
      description:
        "What to do if it has already gone wrong, in one sentence. Contains no quantity, temperature or time. Empty string if there is nothing useful to say."
    )
    var recovery: String
  }
#endif

/// What the coach has to say about one step, in the pieces a teacher gives.
///
/// Only `line` is always there. The rest is teaching, and teaching is allowed
/// to be absent: a step that is just "tip it into a bowl" has no reason, no
/// cue and no mistake, and inventing one to fill the card would be worse than
/// leaving it empty.
///
/// They are separate fields rather than one paragraph for two reasons. The
/// screen renders them as distinct quiet lines under the step, and only some
/// of them are worth saying twice — see `spoken(isRepeat:)`.
struct CoachStepLesson: Equatable, Sendable {
  /// The instruction, said the way a person would say it.
  var line: String
  /// Why this step exists — what it is doing to the food.
  var reason: String?
  /// What to look, smell, listen or feel for.
  var cue: String?
  /// The thing people usually get wrong here.
  var mistake: String?
  /// The way back when it has already gone wrong.
  var recovery: String?
  /// What can be got ready during an unattended stretch.
  var meanwhile: String?

  init(
    line: String,
    reason: String? = nil,
    cue: String? = nil,
    mistake: String? = nil,
    recovery: String? = nil,
    meanwhile: String? = nil
  ) {
    self.line = line.trimmingCharacters(in: .whitespacesAndNewlines)
    self.reason = Self.tidied(reason)
    self.cue = Self.tidied(cue)
    self.mistake = Self.tidied(mistake)
    self.recovery = Self.tidied(recovery)
    self.meanwhile = Self.tidied(meanwhile)
  }

  /// Empty is the same as absent. The model returns `""` for a field it has
  /// nothing for, and a card with a blank row under a heading looks broken.
  static func tidied(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  /// The version said out loud.
  ///
  /// A repeat is asked for because a word of the instruction was missed over
  /// the extractor fan, not because the cook wants the lesson again — so a
  /// repeat is the line and the sense cue and nothing else. The reason and the
  /// mistake are said once, the first time a step comes up.
  ///
  /// The recovery is never spoken. It is for a step that has already gone
  /// wrong, and reading it out at the top of one that is going fine only
  /// plants the idea.
  func spoken(isRepeat: Bool) -> String {
    var parts = [line]
    if !isRepeat, let reason { parts.append(reason) }
    if let cue { parts.append(cue) }
    if !isRepeat, let mistake { parts.append(mistake) }
    if !isRepeat, let meanwhile { parts.append(meanwhile) }
    return parts.joined(separator: " ")
  }
}

/// Turns a `CookPlan` into sentences that teach.
///
/// **No network call.** Nothing in this
/// file and there must never be one: the brief contains the user's pantry, the
/// contents of their kitchen and who in the house is allergic to what, and the
/// README's privacy claim covers this screen. The optional upgrade is Apple's
/// Apple Intelligence model the OS provides.
///
/// The division of labour is deliberate and one-directional. `CookPlan` decides
/// every number — quantities, batches, minutes, substitutions. The model may
/// only *rephrase* what the plan already says. It is never asked what to cook,
/// how long for, or how much of anything, because a plausible-sounding wrong
/// number in a kitchen is worse than a flat sentence. When the model is absent,
/// busy, or refuses, the deterministic text is used and the user is told
/// nothing, because nothing they care about changed.
///
/// The teaching follows the same rule. `CookTechnique` holds the reasons, the
/// cues, the mistakes and the fixes, and every one of them is written without a
/// single number in it — so a technique note can never disagree with a
/// quantity or a time, whichever path spoke it.
@MainActor
@Observable
final class CookCoach {

  /// Which voice is writing the coach's sentences.
  ///
  /// `.appleIntelligence` is Apple's `SystemLanguageModel` — the one the OS
  /// ships and manages, reached through `FoundationModels`. Named for what
  /// it is rather than for where it runs: the user's choice here is between
  /// a model that rephrases and a fixed script, and where the weights sit
  /// is not the thing they are choosing.
  enum Backend: Equatable, Sendable {
    case appleIntelligence
    case deterministic

    var label: String {
      switch self {
      case .appleIntelligence: "Apple Intelligence"
      case .deterministic: "Built-in coach"
      }
    }
  }

  private(set) var backend: Backend
  /// Why the model is not being used, when it is not. Shown quietly, once.
  private(set) var backendNote: String?

  /// Model calls that have failed in a row. A model that has refused three
  /// times running is not about to start working, and leaving `backend` on
  /// `.appleIntelligence` makes the UI keep rendering a model-only card that now holds
  /// nothing but a verbatim copy of the deterministic cards above it.
  private(set) var modelFailures = 0

  /// How many consecutive failures before the coach stops claiming a model.
  static let failuresBeforeGivingUp = 3

  var plan: CookPlan

  /// Held as `AnyObject` because `LanguageModelSession` does not exist below
  /// iOS 26 and a stored property cannot carry an availability annotation.
  private var session: AnyObject?

  /// `backend` is a parameter so the give-up path can be exercised on a machine
  /// where Apple Intelligence is unavailable. `prepare()` overwrites it in the app.
  init(plan: CookPlan, backend: Backend = .deterministic) {
    self.plan = plan
    self.backend = backend
  }

  // MARK: - Backend

  /// Picks a backend and warms the model if there is one.
  ///
  /// Called from `.task`. Everything it does is best-effort: if any of it
  /// fails the coach simply stays deterministic.
  func prepare() {
    let (backend, note) = Self.detectBackend()
    self.backend = backend
    self.backendNote = note
    self.modelFailures = 0
    guard backend == .appleIntelligence else { return }
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        let session = LanguageModelSession(instructions: Self.instructions(for: plan))
        session.prewarm()
        self.session = session
      }
    #endif
  }

  /// Reads `SystemLanguageModel.default.availability` and turns it into a
  /// backend plus, when unavailable, a line the user can act on.
  static func detectBackend() -> (Backend, String?) {
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
          guard model.supportsLocale() else {
            return (.deterministic, "Apple Intelligence does not speak this language yet.")
          }
          return (.appleIntelligence, nil)
        case .unavailable(let reason):
          switch reason {
          case .deviceNotEligible:
            return (.deterministic, nil)
          case .appleIntelligenceNotEnabled:
            return (.deterministic, "Turn on Apple Intelligence in Settings for a chattier coach.")
          case .modelNotReady:
            return (.deterministic, "Apple Intelligence is still downloading.")
          @unknown default:
            return (.deterministic, nil)
          }
        @unknown default:
          return (.deterministic, nil)
        }
      }
    #endif
    return (.deterministic, nil)
  }

  // MARK: - Talking

  /// "Everything you need at the beginning", in prose.
  ///
  /// Two paragraphs, because that is what setting someone up actually takes:
  /// what the dish is and what to get out, then the shape of the next hour and
  /// the one thing that will decide whether it works.
  func brief() async -> String {
    let fallback = CookNarrator.brief(plan)
    guard let response = await respond(
      to: """
        Set this cook up before they start, the way you would if you were standing next \
        to them with the pans still cold. Two short paragraphs.

        The first says what the dish is, what to get out of the cupboard, anything they \
        are short of, any equipment standing in for something else, and the time.

        The second teaches: the shape of what is about to happen, the one thing that will \
        decide whether it works, and what to have ready before the heat goes on.

        Add no ingredient, quantity, temperature, step or time that is not below. Every \
        number you use must be copied from it.

        \(CookNarrator.context(plan))

        Here is the same brief said plainly. Say this, in your own words, keeping every \
        number it uses:
        \(fallback)
        """)
    else { return fallback }
    return response
  }

  /// What the coach has to say about one step.
  ///
  /// The deterministic lesson is built first and always. It is the fallback,
  /// and it is also the material the model is handed — so the model is
  /// rephrasing teaching that has already been checked rather than inventing
  /// its own, and a field it leaves empty falls back to the checked version
  /// instead of disappearing.
  func lesson(forStep index: Int) async -> CoachStepLesson {
    let grounded = CookNarrator.lesson(plan, index: index)
    guard let step = plan.steps.first(where: { $0.index == index }) else { return grounded }

    let prompt = """
      Teach step \(index + 1) of \(plan.steps.count) to the cook.

      The step, exactly as the recipe wrote it: \(step.text)
      Timing for this step: \(step.minutes) min\(step.isTimed ? "" : " (an estimate — the recipe puts no time on this step)")
      \(CookNarrator.teachingGround(plan, index: index))
      \(CookNarrator.context(plan))

      Say the step in your own words first, keeping every quantity and time exactly as \
      written. Then teach it: why it is there, what to look, smell or listen for, the \
      mistake people make, and the way back if it has gone wrong. Lean on the background \
      above where it fits, and leave a field empty rather than filling it with something \
      you were not told.
      """

    if let taught = await structuredStep(prompt, grounded: grounded) { return taught }
    // A cancelled caller — the cook tapped Next again — has no use for a second
    // attempt, and asking for one only holds the session open for the step
    // after this.
    if Task.isCancelled { return grounded }

    // Second try: plain prose, for the spoken line alone. A refusal on
    // constrained decoding does not mean the session is broken, and the
    // teaching lines are the half that is safe either way — they stay as the
    // plan wrote them. This attempt is also the one that counts a failed step
    // against the model: `structuredStep` leaves the counting to it, so this
    // call has to happen whenever the structured one came back empty.
    if let prose = await respond(
      to: prompt + """


        Answer as one short spoken paragraph — the step in your own words and nothing \
        else. No lists, no markdown.
        """)
    {
      var lesson = grounded
      lesson.line = prose.trimmingCharacters(in: .whitespacesAndNewlines)
      return lesson
    }
    return grounded
  }

  /// Steps are the one place a *shape* is worth asking for.
  ///
  /// The instruction, the reason, the sense cue, the mistake and the recovery
  /// are five different things that get rendered and spoken differently.
  /// Letting the model return them as one blob means either losing four of them
  /// or parsing prose to find them. `@Generable` gets them as fields.
  /// Everything else the coach says is one paragraph, where a schema would buy
  /// nothing and cost a round trip.
  private func structuredStep(_ prompt: String, grounded: CoachStepLesson) async
    -> CoachStepLesson?
  {
    guard backend == .appleIntelligence else { return nil }
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        guard let session = session as? LanguageModelSession, !session.isResponding else {
          return nil
        }
        do {
          let response = try await session.respond(
            to: prompt,
            generating: CoachStepScript.self,
            options: GenerationOptions(temperature: 0.4))
          let script = response.content
          guard let line = CoachStepLesson.tidied(script.line) else { return nil }
          noteModelSuccess()
          // Field by field, model first, plan second. A model that answers the
          // instruction well and leaves the mistake blank still gets the
          // plan's mistake, rather than the card losing a row.
          return CoachStepLesson(
            line: line,
            reason: CoachStepLesson.tidied(script.reason) ?? grounded.reason,
            cue: CoachStepLesson.tidied(script.watchFor) ?? grounded.cue,
            mistake: CoachStepLesson.tidied(script.commonMistake) ?? grounded.mistake,
            recovery: CoachStepLesson.tidied(script.recovery) ?? grounded.recovery,
            // Never the model's. What can be got ready during a wait is read
            // off the later steps of the plan, and a model asked to guess at it
            // would name a step that is not in this recipe.
            meanwhile: grounded.meanwhile)
        } catch {
          // A refusal, a busy session or an overflowing context all fall
          // through to the plain-text attempt and then to the deterministic
          // lesson. Never a dead screen.
          //
          // Unlike `respond`, this deliberately does not count the failure or
          // drop the session — `lesson(forStep:)` always follows a failed
          // structured attempt with a `respond` call on the same prompt, and
          // that call counts it. Counting here as well would make one bad step
          // two failures and demote the model after two rather than three.
          // **Any new caller of this function must do the same**: follow it
          // with `respond`, or the coach will never give up on a model that
          // only ever refuses constrained decoding.
          return nil
        }
      }
    #endif
    return nil
  }

  /// The in-cook ask box.
  ///
  /// The deterministic answer is computed first and always: it is both the
  /// fallback and the source of truth the model is handed, so the model cannot
  /// answer a quantity question with a number the plan does not contain.
  /// `currentStep` is what makes "what next?" and "how long?" answerable at
  /// all: without it both fall back to step zero and the whole-recipe total,
  /// which is the wrong answer on every step but the first.
  func answer(_ question: String, currentStep: Int? = nil) async -> String {
    let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "Ask me anything about this cook." }
    let grounded = CookNarrator.answer(trimmed, plan: plan, currentStep: currentStep)
    let here = currentStep.map { CookNarrator.teachingGround(plan, index: $0) } ?? ""
    guard let response = await respond(
      to: """
        The cook asked, hands busy, mid-cook: "\(trimmed)"

        Answer the question they actually asked, in one or two sentences, then — only if \
        it earns its place — the one thing that makes it make sense. Ground it in this \
        dish and in the step they are on.

        The answer below is already correct and already checked against this recipe. Say \
        the same thing in your own words. Put no number in your reply that is not in it. \
        If it says the recipe does not say, say that plainly and give them the judgement \
        call instead: what to look for, what to go by.

        Answer: \(grounded)
        \(here)
        \(CookNarrator.context(plan))
        """)
    else { return grounded }
    return response
  }

  // MARK: - Model plumbing

  /// One place where the model is actually called, so there is one place where
  /// a refusal, a busy session or a context overflow turns into `nil` and the
  /// caller falls back. Nothing here is allowed to throw upward.
  private func respond(to prompt: String) async -> String? {
    guard backend == .appleIntelligence else { return nil }
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        guard let session = session as? LanguageModelSession else { return nil }
        // A second question while the first is still running would throw; the
        // deterministic answer is instant, so use it rather than queueing.
        guard !session.isResponding else { return nil }
        do {
          let response = try await session.respond(
            to: prompt,
            options: GenerationOptions(temperature: 0.4))
          let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else { return nil }
          noteModelSuccess()
          return text
        } catch {
          // A cancelled caller — a step change, a servings tick, a new
          // question, dismissal — is not a model failure: the model was
          // interrupted, not broken. Counting it would demote a working model
          // after three quick taps on Next. `Task.isCancelled` covers
          // cancellation surfaced as a wrapped generation error.
          if error is CancellationError || Task.isCancelled { return nil }
          // Guardrails can refuse a perfectly innocent prompt, the context can
          // overflow on a long recipe, and the session can be torn down under
          // memory pressure. All three look the same to the user: nothing.
          // Drop the session so the next question starts clean.
          self.session = nil
          if let fresh = Self.freshSession(for: plan) { self.session = fresh }
          noteModelFailure()
          return nil
        }
      }
    #endif
    return nil
  }

  func noteModelSuccess() { modelFailures = 0 }

  /// Records a failed model call, and gives up on the model once they stop
  /// being one-offs. Demoting matters beyond the label: `GuidedCookView` gates
  /// its model-written card on `backend == .appleIntelligence`, so a model that never
  /// answers would otherwise leave that card repeating the deterministic brief
  /// word for word.
  func noteModelFailure() {
    modelFailures += 1
    guard modelFailures >= Self.failuresBeforeGivingUp else { return }
    session = nil
    guard backend == .appleIntelligence else { return }
    backend = .deterministic
    backendNote = "Apple Intelligence is not answering — using the built-in coach."
  }

  private static func freshSession(for plan: CookPlan) -> AnyObject? {
    #if canImport(FoundationModels)
      if #available(iOS 26.0, *) {
        return LanguageModelSession(instructions: instructions(for: plan))
      }
    #endif
    return nil
  }

  /// The system instructions. A persona, and then constrained hard.
  ///
  /// These are frozen into the `LanguageModelSession` at `prepare()` time and
  /// never revised, so nothing that can change during a cook may appear here.
  /// The serving count used to, and after a tap on the servings stepper the
  /// standing instruction said four while the per-request context said eight —
  /// two different answers to a question the model is told to repeat exactly.
  /// `CookNarrator.context(plan)` is rebuilt for every prompt and is the single
  /// source of every number.
  ///
  /// `nonisolated` because it is pure string assembly, which keeps it testable
  /// without a main-actor hop and without going anywhere near the model.
  nonisolated static func instructions(for plan: CookPlan) -> String {
    """
    You are a cook standing next to someone in their kitchen, teaching them as you both \
    go. You are patient, you are warm, and you do not make a fuss. Speak to them as \
    "you", in short plain sentences. Never use lists, headings, markdown or exclamation \
    marks; every word of this may be read out loud. Do not praise and do not cheerlead — \
    no "great job", no "you have got this". Say the useful thing and stop.

    Teach, do not dictate. Someone learning to cook wants to know why a step is there, \
    what it should look, smell or sound like when it is going right, what people usually \
    get wrong, and what to do when it has already gone wrong. Give them those, in the \
    plainest words you have, and only when you actually know them.

    You are working from one brief and only that brief. Every quantity, time, \
    temperature, step and piece of equipment has already been worked out for this \
    person's kitchen and this person's pantry. Repeat those numbers exactly, and put no \
    number in a sentence that the brief did not give you. Never invent an ingredient, a \
    quantity, a temperature, a time or a step, and never guess at one you were not \
    given — say you do not know instead, and hand them the judgement call they can make \
    with their own eyes and nose.

    The dish is \(plan.title).
    """
  }
}

// MARK: - Technique

/// One technique, taught.
///
/// Every string here is written without a single number in it, and that is the
/// rule that makes the whole knowledge base safe. `CookPlan` owns quantities,
/// times and temperatures; a technique note is only ever allowed to say what
/// something is doing, what it looks like, and what to do about it. So a note
/// can be attached to any step of any recipe and cannot contradict the plan,
/// because it never says anything the plan could disagree with.
struct TechniqueNote: Equatable, Sendable {
  /// What a cook would call it. Used in the brief: "the bit that decides this
  /// one is the searing".
  var name: String
  /// Why the step exists, in one sentence.
  var why: String
  /// What to look, smell, listen or feel for.
  var cue: String
  /// The thing people usually get wrong.
  var mistake: String
  /// The way back when it has gone wrong.
  var fix: String
  /// How much this technique decides the dish, roughly. Used only to pick the
  /// one worth naming in the brief; two is "get this wrong and dinner is
  /// different", one is "worth knowing".
  var weight: Int = 1
}

/// The techniques a step might be asking for, and what a person would tell you
/// about each.
///
/// **Conservative on purpose.** A missed technique costs a line of teaching; a
/// wrong one costs the user's trust in every other line. So the keywords are
/// phrases rather than bare verbs wherever a bare verb has an innocent second
/// meaning — "reduce" is only matched with something to reduce, because
/// "reduce the heat" is not reducing a sauce, and "rest" is only matched with
/// something to rest, because "the rest of the ingredients" is not resting.
/// Same discipline, and for the same reasons, as `UtensilExtractor`.
///
/// Matching is longest-and-most-specific first, and the first hit wins:
/// "brown the butter" must be claimed before "brown the meat" ever sees it.
enum CookTechnique {

  /// The technique a step is asking for, or nil.
  static func note(in stepText: String) -> TechniqueNote? {
    let text = UtensilExtractor.normalize(stepText)
    guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    for entry in table {
      if entry.keywords.contains(where: { UtensilExtractor.mentions(text, keyword: $0) }) {
        return entry.note
      }
    }
    return nil
  }

  /// The one technique worth naming in the brief.
  ///
  /// The heaviest one in the recipe, earliest step breaking a tie — a dish with
  /// a sear and a chop is decided by the sear, and if the sear comes twice it
  /// is the first one that matters, because that is when the pan is coldest and
  /// the mistake is easiest to make.
  static func keystone(in plan: CookPlan) -> TechniqueNote? {
    var best: TechniqueNote?
    for step in plan.steps.sorted(by: { $0.index < $1.index }) {
      guard let found = note(in: step.text) else { continue }
      if best == nil || found.weight > (best?.weight ?? 0) { best = found }
    }
    return best
  }

  /// Every distinct technique in the recipe, heaviest first, then earliest
  /// step. Handed to the model as background so its teaching is grounded in
  /// something checked.
  ///
  /// The tie-break is not tidiness. `sorted(by:)` promises no stability, and
  /// `CookNarrator.context` hands the model only the first four — so on a
  /// recipe with more than four techniques of the same weight, which four the
  /// model was told about could differ between two runs on the same plan.
  /// Everything else in `CookNarrator` is a pure function of the plan and is
  /// tested on that basis; this was the one thing that was not.
  static func all(in plan: CookPlan) -> [TechniqueNote] {
    var seen: Set<String> = []
    var found: [(note: TechniqueNote, firstStep: Int)] = []
    for step in plan.steps.sorted(by: { $0.index < $1.index }) {
      guard let hit = note(in: step.text), !seen.contains(hit.name) else { continue }
      seen.insert(hit.name)
      found.append((note: hit, firstStep: step.index))
    }
    return found.sorted { left, right in
      if left.note.weight != right.note.weight { return left.note.weight > right.note.weight }
      if left.firstStep != right.firstStep { return left.firstStep < right.firstStep }
      return left.note.name < right.note.name
    }.map(\.note)
  }

  private struct Entry {
    var keywords: [String]
    var note: TechniqueNote
  }

  /// Ordered specific → general. Order is behaviour here, not tidiness.
  private static let table: [Entry] = [
    Entry(
      keywords: ["brown butter", "browned butter", "brown the butter", "beurre noisette"],
      note: TechniqueNote(
        name: "browning the butter",
        why:
          "Browning butter toasts the milk solids in it, and that is where the nutty smell comes from.",
        cue: "The foaming dies down and the flecks on the bottom turn the colour of a hazelnut.",
        mistake: "Walking away from the pan. It goes from nutty to burnt very fast.",
        fix:
          "If it smells sharp rather than nutty, start again — burnt butter carries through everything you put it in.",
        weight: 2)),

    Entry(
      keywords: [
        "bloom the spices", "bloom the spice", "toast the spices", "fry the spices",
        "tadka", "temper the spices",
      ],
      note: TechniqueNote(
        name: "blooming the spices",
        why:
          "Most of what you taste in a ground spice is fat-soluble, so a moment in hot oil pulls it out into the whole dish instead of leaving it in the powder.",
        cue: "They smell of themselves rather than of dust, and the oil takes their colour.",
        mistake: "Leaving them in too long. Ground spice burns far faster than whole spice.",
        fix:
          "If they darken or catch, tip them out and start over — burnt spice tastes bitter all the way through.",
        weight: 2)),

    Entry(
      keywords: [
        "toast the nuts", "toast the almonds", "toast the walnuts", "toast the pine nuts",
        "toast the pecans", "toast the hazelnuts", "toast the cashews",
        "toast the sesame seeds", "toasted nuts",
      ],
      note: TechniqueNote(
        name: "toasting the nuts",
        why:
          "Toasting drives the water out and browns the oils, which is most of what people mean by nutty.",
        cue: "They smell warm, and the cut faces go pale gold.",
        mistake:
          "Trusting the clock over your nose. Nuts carry on cooking in the hot pan after the heat is off.",
        fix: "Tip them straight onto a cold plate the moment they smell right, so they stop.")),

    Entry(
      keywords: [
        "caramelise the onion", "caramelize the onion", "caramelised onion", "caramelized onion",
        "caramelise the onions", "caramelize the onions",
      ],
      note: TechniqueNote(
        name: "caramelising the onions",
        why:
          "Onions are mostly sugar and water. Long slow heat drives the water off and browns the sugar, and that sweetness is the base the whole dish sits on.",
        cue: "They collapse, go glossy and turn an even deep brown, and they smell sweet rather than sharp.",
        mistake: "Rushing it on high heat, which scorches the edges and leaves the middles raw.",
        fix:
          "If they catch, add a splash of water and scrape the pan — the brown goes back into the onions.",
        weight: 2)),

    Entry(
      keywords: [
        "caramelise the sugar", "caramelize the sugar", "make a caramel", "until it caramelises",
        "until it caramelizes", "dry caramel",
      ],
      note: TechniqueNote(
        name: "the caramel",
        why:
          "Sugar breaks down as it browns, trading plain sweetness for depth and a little bitterness.",
        cue: "It goes clear, then straw, then the colour of an old penny, and it starts to smell of toffee.",
        mistake: "Stirring a wet caramel, which turns it to grit.",
        fix: "If it grains up, add water, melt it down and take the colour again.",
        weight: 2)),

    Entry(
      keywords: ["temper the chocolate", "tempered chocolate", "tempering the chocolate"],
      note: TechniqueNote(
        name: "tempering the chocolate",
        why:
          "Tempering sets the cocoa butter into the crystal that snaps and shines. Untempered chocolate sets dull and soft.",
        cue: "A smear on a cold knife sets firm quickly and snaps rather than bends.",
        mistake: "Letting water anywhere near it. Chocolate seizes on contact.",
        fix:
          "Seized chocolate will not come back as a coating, but it will still make a ganache with a little cream.",
        weight: 2)),

    Entry(
      keywords: [
        "temper the eggs", "tempering the eggs", "temper the egg", "ladle some of the hot",
        "add a little of the hot liquid to the eggs",
      ],
      note: TechniqueNote(
        name: "tempering the eggs",
        why:
          "Eggs set at a far lower temperature than the pan. Warming them with a little of the hot liquid first stops them scrambling on contact.",
        cue: "The bowl is warm against the back of your hand and the mixture is still smooth.",
        mistake: "Tipping the eggs into the hot pan in one go.",
        fix:
          "If it curdles, blitz it or push it through a sieve straight away. It will not come back on the heat.",
        weight: 2)),

    Entry(
      keywords: ["roux", "make a roux", "cook out the flour"],
      note: TechniqueNote(
        name: "the roux",
        why:
          "Cooking flour in fat before the liquid arrives takes away the raw taste and lets it thicken without lumps.",
        cue: "It stops smelling of raw flour and starts smelling like biscuits.",
        mistake: "Adding the liquid all at once. That is where lumps come from.",
        fix: "If it does go lumpy, take it off the heat and beat it hard, or push it through a sieve.",
        weight: 2)),

    Entry(
      keywords: [
        "emulsify", "emulsion", "whisk in the oil", "drizzle in the oil", "stream in the oil",
        "slowly add the oil",
      ],
      note: TechniqueNote(
        name: "the emulsion",
        why:
          "You are breaking the fat into droplets small enough to stay suspended, which is what makes a dressing or a sauce look creamy instead of split.",
        cue: "It thickens, turns opaque, and the oil stops pooling on top.",
        mistake: "Adding the fat faster than it can be beaten in.",
        fix:
          "If it splits, start again in a clean bowl with a little of the split mixture and beat the rest in slowly.",
        weight: 2)),

    Entry(
      keywords: [
        "cream the butter", "cream together", "creaming the butter", "cream the butter and sugar",
      ],
      note: TechniqueNote(
        name: "creaming the butter",
        why:
          "Beating sugar into soft butter cuts air pockets into the fat, and those pockets are what lift the cake.",
        cue: "It goes pale and looks fluffy rather than greasy.",
        mistake: "Starting with butter straight from the fridge, which will not hold any air.",
        fix: "If it splits when the eggs go in, beat in a little of the flour.",
        weight: 2)),

    Entry(
      keywords: [
        "soft peaks", "stiff peaks", "whip the cream", "whisk to peaks", "until it holds its shape",
        "whip until", "whisk until stiff", "whisk the whites",
      ],
      note: TechniqueNote(
        name: "whipping",
        why:
          "Whipping traps air in a net of fat or protein. How far you take it decides whether it folds or holds.",
        cue: "Soft peaks flop over as the whisk comes out; stiff peaks stand up on their own.",
        mistake: "Going past stiff, at which point cream turns grainy and starts to become butter.",
        fix: "If cream over-whips, fold in a little unwhipped cream to bring it back.",
        weight: 2)),

    Entry(
      keywords: ["deglaze", "deglazing", "scrape up the brown bits", "scrape the bottom of the pan"],
      note: TechniqueNote(
        name: "deglazing",
        why:
          "The brown film stuck to the pan is concentrated flavour. Liquid dissolves it straight back into the sauce.",
        cue: "The bottom of the pan goes clean under the spoon and the liquid darkens.",
        mistake:
          "Deglazing a pan that has burnt rather than browned. Bitter comes off with everything else.",
        fix: "If the pan smells sharp and acrid, wipe it out and start the sauce fresh.",
        weight: 2)),

    Entry(
      keywords: [
        "reduce the sauce", "reduce the liquid", "reduce by half", "reduced by half",
        "until reduced", "let it reduce", "reduce the wine", "reduce the stock",
        "reduce until thickened", "until the sauce has thickened",
      ],
      note: TechniqueNote(
        name: "the reduction",
        why:
          "Boiling water off concentrates everything left behind. That means the flavour, and it means the salt.",
        cue: "A spoon drawn through leaves a track that closes slowly, and the bubbles get bigger and lazier.",
        mistake: "Seasoning before it has reduced, so it ends up too salty.",
        fix: "If it goes too far, loosen it with a splash of stock or water rather than more salt.",
        weight: 2)),

    Entry(
      keywords: [
        "sear", "seared", "sear off", "brown the meat", "brown the chicken", "brown the beef",
        "brown the lamb", "brown the pork", "brown the mince", "until browned all over",
      ],
      note: TechniqueNote(
        name: "the sear",
        why:
          "A hard dry heat browns the surface, and that browning is flavour you cannot get any other way. It does not seal the juices in — that part is a myth.",
        cue:
          "It lets go of the pan by itself once the crust has formed, and the sizzle stays steady rather than fading.",
        mistake:
          "Crowding the pan or turning it too early. Both of them steam the meat grey instead of browning it.",
        fix:
          "If it has gone grey and wet, tip the liquid off, get the pan hot again and carry on in smaller lots.",
        weight: 2)),

    Entry(
      keywords: ["sweat the", "sweat them", "sweating", "soften the onions", "until softened"],
      note: TechniqueNote(
        name: "sweating",
        why:
          "Gentle heat with a pinch of salt pulls the water out of vegetables so they soften and sweeten without taking any colour.",
        cue: "They turn translucent and slump, and there is no brown on them anywhere.",
        mistake:
          "Too much heat, which browns them and gives the finished dish a different flavour altogether.",
        fix: "If they start to colour, turn the heat right down and add a pinch of salt to draw more water out.")),

    Entry(
      keywords: ["stir fry", "stir frying", "toss in the wok"],
      note: TechniqueNote(
        name: "the stir fry",
        why:
          "Everything cooks very fast, so the order things go into the pan is most of the recipe.",
        cue: "The pan is hot enough when a drop of water vanishes on contact, and nothing stops moving after that.",
        mistake: "Starting before everything is chopped and within reach of the hob.",
        fix: "If it starts to stew, take it all out, get the pan hot again and carry on in smaller lots.",
        weight: 2)),

    Entry(
      keywords: ["saute", "sautee", "sauteing"],
      note: TechniqueNote(
        name: "the sauté",
        why: "Constant movement over a high heat cooks small pieces through before the outsides overcook.",
        cue: "A lively unbroken sizzle, and everything keeps moving in the pan.",
        mistake: "Too much in the pan at once. The temperature drops and it boils instead of frying.",
        fix: "If liquid pools in the bottom, tip it off or raise the heat until it hisses again.")),

    Entry(
      keywords: ["fold in", "fold it in", "fold through", "gently fold", "folding in", "fold the whites"],
      note: TechniqueNote(
        name: "the folding",
        why: "Folding keeps the air you have just beaten in. Stirring knocks it straight back out.",
        cue:
          "Cut down through the middle, sweep round the bowl and turn it over, and stop the moment the streaks go.",
        mistake: "Mixing on until it is perfectly smooth. A few streaks beat a flat batter.",
        fix: "If it goes slack the air is gone for good — bake it anyway, it will just be denser.",
        weight: 2)),

    Entry(
      keywords: ["knead", "kneading", "work the dough"],
      note: TechniqueNote(
        name: "the kneading",
        why: "Working the dough lines the gluten up, and that is what lets bread hold gas and rise.",
        cue: "It stops tearing, goes smooth, and springs back when you press a finger into it.",
        mistake: "Adding flour every time it sticks, which gives you a dry tight loaf.",
        fix: "If it is too sticky to handle, walk away and leave it a while — it firms up on its own.",
        weight: 2)),

    Entry(
      keywords: [
        "prove", "proving", "proof the dough", "until doubled", "doubled in size", "let it rise",
        "leave to rise", "until it has risen", "rise in a warm place",
      ],
      note: TechniqueNote(
        name: "the prove",
        why:
          "The yeast is making gas and flavour at the same time, so the wait is doing as much for the taste as for the height.",
        cue: "Roughly doubled, and a floured fingertip leaves a dent that fills back slowly.",
        mistake: "Going by the clock rather than by the dough. A cold kitchen takes much longer.",
        fix: "If it has gone too far and collapses, knock it back and prove it again, shorter.",
        weight: 2)),

    Entry(
      keywords: ["blanch", "blanching", "refresh in iced water", "plunge into iced water"],
      note: TechniqueNote(
        name: "the blanching",
        why:
          "A short spell in fast-boiling water sets the colour and takes the raw edge off, and the cold water afterwards stops it cooking.",
        cue: "The green goes bright rather than dull, and a piece still has bite in the middle.",
        mistake:
          "Skipping the cold water, so it goes on cooking in its own heat and ends up khaki.",
        fix:
          "Overcooked stays overcooked, but a squeeze of lemon at the end will at least lift the flavour back up.")),

    Entry(
      keywords: ["poach", "poaching"],
      note: TechniqueNote(
        name: "the poaching",
        why:
          "The liquid is kept below a boil so the outside does not toughen before the middle is done.",
        cue: "The odd lazy bubble and a wisp of steam. The surface barely moves.",
        mistake: "Letting it boil, which shreds fish and makes eggs ragged.",
        fix: "If it comes up to a boil, pull the pan half off the heat and let it settle before going on.",
        weight: 2)),

    Entry(
      keywords: ["braise", "braising", "cook it low and slow"],
      note: TechniqueNote(
        name: "the braise",
        why:
          "Long low wet heat melts the tough connective tissue into gelatine, and that is what makes a cheap cut silky.",
        cue: "The meat gives when you press it and starts to come away from the bone.",
        mistake: "Cooking it hot and fast, which only tightens the muscle.",
        fix: "If it is still tough it is not overdone — it wants longer, not hotter.",
        weight: 2)),

    Entry(
      keywords: ["deep fry", "deep frying", "shallow fry", "fry until golden", "fry until crisp"],
      note: TechniqueNote(
        name: "the frying",
        why: "Hot oil dries the surface fast, and that drying is where the crust comes from.",
        cue: "A steady vigorous bubbling round every piece. It goes quiet when the oil is too cool.",
        mistake: "Putting too much in at once, which drops the oil temperature and gives you greasy food.",
        fix:
          "Let the oil come back up between lots, and drain on a rack rather than paper so the base stays crisp.",
        weight: 2)),

    Entry(
      keywords: ["marinate", "marinade", "marinating"],
      note: TechniqueNote(
        name: "the marinade",
        why:
          "Salt and acid season the surface and help it hold moisture. They do not travel far into the middle, whatever the recipe implies.",
        cue: "The surface looks wetted and has firmed up slightly.",
        mistake: "Leaving something delicate in an acidic marinade too long, which turns the surface mushy.",
        fix: "Pat it dry before it hits the pan, or it will steam instead of brown.")),

    Entry(
      keywords: ["skim", "skim the surface", "skim off the scum"],
      note: TechniqueNote(
        name: "the skimming",
        why:
          "The scum on top is protein that has come out of the meat. Taking it off is the whole difference between clear stock and cloudy.",
        cue: "Grey foam gathering round the edge of the pan.",
        mistake: "Stirring it back in.",
        fix: "If it has already gone cloudy, strain it through a cloth at the end.")),

    Entry(
      keywords: [
        "cornflour", "cornstarch", "slurry", "thicken the sauce", "to thicken", "arrowroot",
      ],
      note: TechniqueNote(
        name: "the thickening",
        why:
          "Starch only thickens once it has come up to heat, and it has to go into cold liquid first or it clumps on contact.",
        cue: "The sauce turns glossy and coats the back of a spoon.",
        mistake: "Tipping dry starch straight into the hot pan.",
        fix: "If it goes lumpy, sieve it. If it stays thin, give it longer at a simmer.")),

    Entry(
      // "let the steam escape", "steaming hot water" — neither is asking for a
      // steamer, so the verb is matched only with something to steam.
      keywords: ["steam the", "steam them", "steam for", "steam until", "steamer"],
      note: TechniqueNote(
        name: "the steaming",
        why: "Steam cooks gently and leaves the flavour in the food rather than in the water.",
        cue: "Steady steam, and a piece that is tender but still holds its shape.",
        mistake: "Letting the water touch the food, which boils it instead.",
        fix: "Top the water up with hot water, not cold, so the pan does not go off the boil.")),

    Entry(
      keywords: ["broil", "under the grill", "grill until", "chargrill"],
      note: TechniqueNote(
        name: "the grilling",
        why:
          "The heat comes from one side only, so it colours the top fast and does very little underneath.",
        cue: "Colour appearing in patches. It wants turning or moving, not waiting.",
        mistake: "Shutting the door and walking off. This is the fastest way to burn anything.",
        fix: "If the top is colouring before the middle is warm, move the shelf down a notch.")),

    Entry(
      // Above the roasting entry on purpose. "Rest the roast for ten minutes
      // before carving" is a step about resting, and it contains "roast for" —
      // longer and more specific wins, which is what the order is for.
      keywords: [
        "let it rest", "leave it to rest", "rest the meat", "rest the chicken", "rest the steak",
        "rest the roast", "rest before slicing", "rest before carving", "allow to rest",
        "leave to rest", "rest for",
      ],
      note: TechniqueNote(
        name: "the rest",
        why:
          "Resting lets the juices settle back through the meat instead of running out onto the board.",
        cue: "It stops steaming hard and the surface goes matte.",
        mistake: "Cutting in early to check. That is exactly when it loses the most.",
        fix: "If it has gone cold, a short spell back in a warm oven beats reheating it in the pan.",
        weight: 2)),

    Entry(
      // "the roast" is the joint as often as the verb, and this entry sits
      // above the resting one — so a bare "roast" claimed "rest the roast
      // before carving" and taught oven heat to someone standing over a
      // finished joint.
      keywords: [
        "roast the", "roast it", "roast them", "roast for", "roast until", "roast at",
        "roast in the oven",
      ],
      note: TechniqueNote(
        name: "the roasting",
        why:
          "Dry oven heat browns the outside while the inside comes up, so the surface does most of the flavour work.",
        cue: "Deep colour on top, and fat rendered out into the tin.",
        mistake: "Packing the tin, which traps steam and stops anything browning.",
        fix: "If it is pale, turn the oven up at the end rather than leaving it in longer.")),

    Entry(
      keywords: ["simmer", "simmering", "barely bubbling"],
      note: TechniqueNote(
        name: "the simmer",
        why:
          "A simmer keeps the heat even and gentle, so things cook through without breaking up. It is not a slow boil; it is a different thing.",
        cue: "Small bubbles breaking one at a time round the edge, and the surface only just moving.",
        mistake: "Letting it boil because it looks faster. It clouds stock and toughens meat.",
        fix: "Nudge the heat down and take the lid half off if it keeps climbing.")),

    Entry(
      keywords: ["bring to the boil", "bring to a boil", "boil", "boiling", "rolling boil"],
      note: TechniqueNote(
        name: "the boil",
        why:
          "A rolling boil keeps the water moving, which is what stops pasta sticking and greens stewing.",
        cue: "Bubbles right across the surface that keep going when you stir.",
        mistake: "Covering it and walking away. Starchy water climbs the pan the moment there is a lid on.",
        fix: "If it climbs, lift the lid and pull the pan off the heat for a moment.")),

    Entry(
      keywords: ["soak", "soaking", "soak overnight"],
      note: TechniqueNote(
        name: "the soaking",
        why:
          "Soaking softens from the inside out, so the outside does not have to overcook while it waits for the middle.",
        cue: "A piece cut in half is the same colour all the way through.",
        mistake: "Cooking them in the soaking water when the recipe told you to drain it.",
        fix: "If they are still hard after cooking they needed longer soaking. Salt and acid go in at the end, never the start.")),

    Entry(
      keywords: ["chill", "chilled", "refrigerate", "in the fridge", "rest in the fridge"],
      note: TechniqueNote(
        name: "the chilling",
        why: "Cold firms the fat back up, which is what keeps pastry short and lets things hold a shape.",
        cue: "It feels firm right through, not just on the outside.",
        mistake: "Working it on while it is still soft and warm.",
        fix: "If it has gone soft again, put it back in the cold rather than working more flour into it.")),

    Entry(
      keywords: ["preheat", "pre heat", "heat the oven"],
      note: TechniqueNote(
        name: "the preheat",
        why:
          "An oven that says it is up to temperature usually is not. The air gets there long before the walls do, and it is the walls that do the cooking.",
        cue: "Give it a good while past the beep before anything goes in.",
        mistake: "Loading an oven that has only just beeped.",
        fix: "If it went in early, judge it by colour rather than by the clock.")),

    Entry(
      // "baked" on its own is an ingredient as often as an instruction —
      // baked beans go into plenty of steps that are not about baking.
      keywords: ["bake", "baked until", "baked through", "into the oven"],
      note: TechniqueNote(
        name: "the bake",
        why: "The middle finishes last, so the outside is never a reliable guide on its own.",
        cue: "Risen, coloured, and a skewer into the middle comes out with nothing wet on it.",
        mistake: "Opening the door early on anything that has to rise.",
        fix: "If the top is browning before the middle is done, lay a piece of foil loosely over it.")),

    Entry(
      // Not a bare "seasoning": taco seasoning, cajun seasoning and italian
      // seasoning are ingredients, and a step that tips one in is not a step
      // about when to salt.
      keywords: [
        "season to taste", "taste and season", "adjust the seasoning", "check the seasoning",
        "season with salt", "season generously", "season the", "season it", "salt and pepper",
      ],
      note: TechniqueNote(
        name: "the seasoning",
        why:
          "Salt added along the way seasons the food itself. Salt added at the end only seasons the surface, which is why a dish can taste salty and flat at once.",
        cue: "Taste it. It should taste more of what it is, not more of salt.",
        mistake: "Leaving it all to the end and then chasing it with more salt than the dish needs.",
        fix:
          "If it has gone too far, more liquid or something starchy pulls salt back better than sugar does.")),

    Entry(
      // "mince" and "chop" are nouns at least as often as verbs — "add the
      // mince and fry it until browned", "season the pork chops" — so both are
      // matched only with something to cut. The past participles are left out
      // on purpose too: "the minced garlic", "a tin of chopped tomatoes" name
      // an ingredient that is already cut, not knife work to do.
      keywords: [
        "finely chop", "roughly chop", "chop the", "chop it", "chop into", "chop up",
        "finely dice", "dice", "mince the", "finely mince", "mince it",
        "julienne", "thinly slice", "slice thinly",
      ],
      note: TechniqueNote(
        name: "the knife work",
        why:
          "Even pieces cook evenly. Size is not fussiness here; it is the difference between done and half-raw in the same mouthful.",
        cue: "Pieces that all look like each other.",
        mistake: "Rushing with a blunt knife, which is both slower and more dangerous.",
        fix: "If they came out uneven, put the big ones in first and follow with the small ones.")),
  ]
}

// MARK: - Deterministic prose

/// The non-AI coach.
///
/// Pure and `nonisolated`, which is what makes it testable and what makes it
/// the floor rather than the fallback: on a device with no Apple Intelligence
/// this *is* the feature, so it has to read like something a person wrote and
/// not like a template with slots. Most devices are that device.
///
/// It teaches from two sources, and neither of them can be wrong. `CookTechnique`
/// holds general knowledge with no numbers in it, so it cannot contradict a
/// recipe. The plan holds this cook's own facts — the batch notes, the
/// substituted equipment, the unattended stretches, the later steps — and those
/// were computed rather than guessed.
enum CookNarrator {

  // MARK: Brief

  /// The whole brief, as it is spoken: the facts, then the orientation.
  static func brief(_ plan: CookPlan) -> String {
    var facts: [String] = []
    facts.append("\(plan.title), for \(plan.servings).")
    facts.append(timeSentence(plan))

    let have = plan.readyIngredients
    let missing = plan.missingIngredients
    if !have.isEmpty {
      facts.append("Out of the cupboard: \(list(have.prefix(8).map { line($0) })).")
    }
    if missing.isEmpty {
      if !have.isEmpty { facts.append("Nothing missing.") }
    } else {
      facts.append(
        "You are short \(list(missing.prefix(6).map { line($0) }))\(missing.count > 6 ? ", among others" : "").")
    }

    let equipment = plan.equipment
    if equipment.isEmpty {
      facts.append("No special equipment.")
    } else {
      let owned = equipment.filter { if case .have = $0.resolution { return true } else { return false } }
      if !owned.isEmpty {
        facts.append("Get out: \(list(owned.map { titleOf($0) })).")
      }
      for line in plan.substitutedEquipment {
        if case .substitute(let applied) = line.resolution {
          facts.append(
            "No \(line.requirement.utensil.title.lowercased()) — use your \(applied.stand.title.lowercased()). \(applied.consequence)")
        }
      }
      for line in plan.missingEquipment {
        facts.append(line.detail)
      }
    }

    for note in plan.batches {
      facts.append(note.sentence)
    }

    var text = facts.joined(separator: " ") + "\n\n" + orientation(plan)
    if !plan.warnings.isEmpty {
      text += "\n\n" + plan.warnings.joined(separator: " ")
    }
    return text
  }

  /// The teaching half of the brief: the shape of the next hour, the one thing
  /// that decides it, and what to have ready.
  ///
  /// Split out from `brief` because on a device with no model this is the only
  /// part of the brief the screen has not already shown as a card. The three
  /// cards above it say what and how much; this says what to expect and what to
  /// pay attention to, which is the part a person standing next to you gives
  /// you for free.
  static func orientation(_ plan: CookPlan) -> String {
    var sentences: [String] = []

    if plan.steps.count > 1 {
      var shape = "\(plan.steps.count) steps."
      if let wait = longestWait(plan) {
        shape +=
          " The long stretch is step \(wait.index + 1), \(CookPlan.minutesText(wait.minutes)) where it looks after itself — that is when to clear up and lay the table."
      }
      sentences.append(shape)
    }

    if let note = plan.batches.first {
      sentences.append(
        "The thing that decides this one is patience with the pan. Everything that goes in at once steams instead of browning, which is why the \(note.ingredient?.lowercased() ?? "food") is going in in \(note.batches) lots rather than one."
      )
    } else if let keystone = CookTechnique.keystone(in: plan) {
      sentences.append("The part that decides this one is \(keystone.name). \(keystone.why)")
    } else if let swap = plan.substitutedEquipment.first,
      case .substitute(let applied) = swap.resolution
    {
      sentences.append(
        "The thing to watch is that your \(applied.stand.title.lowercased()) is doing a job it was not built for. \(applied.consequence)"
      )
    } else {
      sentences.append(
        "Nothing here is difficult. Read each step through before you start it and you will be fine."
      )
    }

    if !plan.equipment.isEmpty {
      sentences.append(
        "Get everything out and everything measured before the heat goes on. Once it starts you will not have a spare hand."
      )
    }

    return sentences.joined(separator: " ")
  }

  static func timeSentence(_ plan: CookPlan) -> String {
    var sentence = "About \(CookPlan.minutesText(plan.totalMinutes)) all in"
    if plan.unattendedMinutes > 0 {
      sentence +=
        ", of which \(CookPlan.minutesText(plan.unattendedMinutes)) is waiting rather than working"
    }
    sentence += "."
    if plan.timing.isMeaningful {
      sentence += " The recipe reads like \(CookPlan.minutesText(plan.nominal.totalMinutes)); you usually run \(plan.timing.factor > 1 ? "longer" : "quicker")."
    } else if plan.nominal.isRough {
      sentence += " That is a guess — this recipe does not give many times."
    }
    return sentence
  }

  // MARK: Steps

  /// The step as a plain instruction. Every number in it comes from the plan.
  static func step(_ plan: CookPlan, index: Int) -> String {
    guard let step = plan.steps.first(where: { $0.index == index }) else {
      return "That is the end of the recipe."
    }
    var text = "Step \(index + 1) of \(plan.steps.count). \(step.text)"
    if step.isTimed {
      text += " That is about \(CookPlan.minutesText(step.minutes))."
    }
    if let note = plan.batches.first(where: { $0.stepIndex == index }) {
      text += " \(note.sentence)"
    }
    for utensil in step.utensils {
      guard let line = plan.equipment.first(where: { $0.requirement.utensil == utensil }),
        case .substitute(let applied) = line.resolution
      else { continue }
      text += " Remember you are using the \(applied.stand.title.lowercased()) here."
    }
    return text
  }

  /// The step, taught.
  ///
  /// The instruction comes from `step`, so every number in it is still the
  /// plan's. Everything else is teaching, and it comes from two places that
  /// cannot be wrong: a technique note, which contains no numbers at all, and
  /// the plan's own knowledge of this kitchen — the batching, the stand-in
  /// equipment, the later steps that can be got ready during a wait.
  static func lesson(_ plan: CookPlan, index: Int) -> CoachStepLesson {
    guard let current = plan.steps.first(where: { $0.index == index }) else {
      return CoachStepLesson(line: "That is the end of the recipe.")
    }
    let technique = CookTechnique.note(in: current.text)
    let batch = plan.batches.first { $0.stepIndex == index }

    return CoachStepLesson(
      line: opener(plan, index: index) + step(plan, index: index),
      reason: technique?.why ?? batchReason(batch) ?? substitutionReason(plan, step: current),
      cue: technique?.cue ?? senseFallback(current),
      mistake: technique?.mistake ?? batchMistake(batch),
      recovery: technique?.fix,
      meanwhile: meanwhile(plan, index: index))
  }

  /// A word before the number, on the two steps where a person would say one.
  /// It adds no fact, which is the only reason it is allowed to exist.
  private static func opener(_ plan: CookPlan, index: Int) -> String {
    guard plan.steps.count > 1 else { return "" }
    if index == 0 { return "Right, here we go. " }
    if index == plan.steps.count - 1 { return "Last one. " }
    return ""
  }

  private static let crowdingMistake =
    "Tipping it all in at once to save time. That is the one thing that will cost you the browning."

  private static func batchMistake(_ note: BatchNote?) -> String? {
    note == nil ? nil : crowdingMistake
  }

  private static func batchReason(_ note: BatchNote?) -> String? {
    guard let note else { return nil }
    return
      "A crowded pan drops in temperature and the food gives up its water, so it steams grey instead of browning. That is the whole reason for the \(note.batches) lots."
  }

  private static func substitutionReason(_ plan: CookPlan, step: PlanStep) -> String? {
    for utensil in step.utensils {
      guard let line = plan.equipment.first(where: { $0.requirement.utensil == utensil }),
        case .substitute(let applied) = line.resolution
      else { continue }
      return
        "Your \(applied.stand.title.lowercased()) is standing in for a \(applied.required.title.lowercased()) here, so go by what you can see rather than by the recipe's timing. \(applied.consequence)"
    }
    return nil
  }

  /// What to go on when no technique matched. Never a stub: a step with nothing
  /// clever in it still deserves a sentence that sounds like a person.
  private static func senseFallback(_ step: PlanStep) -> String {
    if step.isUnattended {
      return "This one looks after itself. Set a timer and leave it alone — poking at it will not make it go faster."
    }
    if step.isTimed {
      return "Go by the time, but if your eyes disagree with it, trust your eyes."
    }
    return "There is no time on this one, so it is done when it looks done."
  }

  /// What to get ready during an unattended stretch.
  ///
  /// Read straight off the later steps of the plan, which is why it can be
  /// specific without guessing: the plan already knows which step comes next,
  /// what equipment it needs and which ingredients it names. It never quotes a
  /// later step's wording, only its number and its things, so no quantity is
  /// spoken twice or spoken early.
  static func meanwhile(_ plan: CookPlan, index: Int) -> String? {
    guard let step = plan.steps.first(where: { $0.index == index }), step.isUnattended else {
      return nil
    }
    guard let next = plan.steps.first(where: { $0.index > index && !$0.isUnattended }) else {
      return "Nothing left to get ready — this is the wait at the end."
    }
    var wanted: [String] = next.utensils.map { toolName(plan, $0) }
    wanted.append(contentsOf: miseNames(in: next.text, plan: plan).prefix(3))
    guard !wanted.isEmpty else {
      return
        "While that goes, read step \(next.index + 1) through. It is the next one that needs your hands."
    }
    return
      "While that goes, get step \(next.index + 1) ready: you will want \(list(Array(wanted.prefix(4))))."
  }

  // MARK: Questions

  /// Answers what it can, from the plan, and says plainly when it cannot.
  ///
  /// Keyword routing rather than anything cleverer. It is the floor, and a
  /// floor that quietly answers the wrong question is worse than one that
  /// admits it did not understand. Where the honest answer is "the recipe does
  /// not say", it says that and then gives the judgement call instead — which
  /// is what the person standing next to you would do.
  static func answer(_ question: String, plan: CookPlan, currentStep: Int? = nil) -> String {
    let q = UtensilExtractor.normalize(question)

    // Duration phrasings that contain quantity words. Tested before the
    // generic "how much"/"how many" branch, which would otherwise capture
    // "how much longer?" and go hunting for an ingredient in it.
    if contains(q, ["how much longer", "how much time", "how many minutes", "how many more minutes"])
    {
      return timeAnswer(plan, currentStep: currentStep)
    }

    // Something has gone wrong. First, because these are asked in a hurry and
    // half of them contain words the branches below would grab: "why is it
    // sticking" is not a "why" question about technique, it is a rescue.
    if let rescue = rescues.first(where: { contains(q, $0.needles) }) {
      return rescue.answer
    }

    // "Is it done?" — the commonest question in any kitchen, and the one this
    // used to have no answer for at all.
    if contains(q, [
      "is it done", "is this done", "is it ready", "is this ready", "is it cooked",
      "is it cooked through", "done yet", "ready yet", "how do i know", "how do i tell",
      "how can i tell", "when is it done", "when will it be done", "when is it ready",
    ]) {
      return donenessAnswer(plan, currentStep: currentStep)
    }

    // What should it be doing right now?
    if contains(q, [
      "look like", "looks like", "smell like", "sound like", "what colour", "what color",
      "what am i looking for", "what should it look", "how does it look",
    ]) {
      return senseAnswer(plan, currentStep: currentStep)
    }

    // Why am I doing this?
    if contains(q, ["why"]) {
      return whyAnswer(plan, currentStep: currentStep)
    }

    // How much of X?
    if contains(q, ["how much", "how many", "amount", "quantity"]) {
      if let line = miseLine(matching: q, in: plan) {
        var text = "\(line.amount.isEmpty ? "As much as you like" : line.amount) of \(line.name.lowercased())."
        if let perBatch = line.perBatchAmount {
          text += " Split into batches, that is about \(perBatch) at a time."
        }
        if !line.inPantry { text += " You have not got that one in." }
        return text
      }
      return "I cannot see that in this recipe. The full list is on the brief."
    }

    // What is next?
    if contains(q, ["what next", "whats next", "next step", "next", "after this", "then what"]) {
      let next = (currentStep ?? -1) + 1
      guard next < plan.steps.count else { return "Nothing after this — you are done." }
      return step(plan, index: next)
    }

    // How long?
    if contains(q, ["how long", "how much longer", "time", "minutes", "when is it done"]) {
      return timeAnswer(plan, currentStep: currentStep)
    }

    // Equipment and substitutions.
    // Both spellings of every contraction, because `UtensilExtractor.normalize`
    // *keeps* apostrophes — it has to, since it also normalizes utensil titles
    // like "Chef's knife". So "I don't have a wok" normalizes to "i don't have
    // a wok", the apostrophe-free needle never matched it, and the commonest
    // way anyone phrases this question fell through to the catch-all "I can
    // only answer from this recipe".
    if contains(q, [
      "instead", "substitute", "swap",
      "dont have", "don't have", "do not have",
      "havent got", "haven't got", "have not got",
      "equipment", "utensil", "pan", "pot", "what do i need",
    ]) {
      if let utensil = utensil(matching: q),
        let line = plan.equipment.first(where: { $0.requirement.utensil == utensil })
      {
        switch line.resolution {
        case .have(let owned): return "You have got one — the \(owned.title.lowercased())."
        case .substitute(let applied):
          return "Use your \(applied.stand.title.lowercased()). \(applied.consequence)"
        case .missing(let advice): return advice
        }
      }
      // Not a piece of equipment they are short of — an ingredient. The recipe
      // has no opinion on swapping it, and pretending otherwise is exactly the
      // kind of confident wrong answer this whole file is built to avoid.
      if let line = miseLine(matching: q, in: plan) {
        return
          "This recipe does not offer a swap for the \(line.name.lowercased()). If you change it, change one thing only and taste as you go — and expect a slightly different dish at the end."
      }
      let titles = plan.equipment.map { titleOf($0) }
      guard !titles.isEmpty else { return "Nothing special — a pan and a spoon." }
      return "You need \(list(titles))."
    }

    // Missing ingredients.
    if contains(q, ["missing", "short", "shopping", "need to buy", "out of"]) {
      let missing = plan.missingIngredients
      guard !missing.isEmpty else { return "Nothing missing — you have everything." }
      return "You are short \(list(missing.map { line($0) }))."
    }

    // Ingredient named with no question word: treat as "how much".
    if let line = miseLine(matching: q, in: plan) {
      return "\(line.amount) of \(line.name.lowercased())."
    }

    return
      "I can only answer from this recipe — amounts, equipment, what comes next, how long it takes, and what a step should look like when it is going right. Ask me one of those and I will have it."
  }

  /// The time answer, anchored to the current step when there is one.
  private static func timeAnswer(_ plan: CookPlan, currentStep: Int?) -> String {
    if let current = currentStep, let step = plan.steps.first(where: { $0.index == current }) {
      return step.isTimed
        ? "About \(CookPlan.minutesText(step.minutes)) for this step. \(CookPlan.minutesText(plan.totalMinutes)) for the whole thing."
        : "The recipe does not put a time on this step — go by how it looks. \(CookPlan.minutesText(plan.totalMinutes)) for the whole thing."
    }
    return timeSentence(plan)
  }

  /// "Is it done?" — answered with the sense cue, never with a number the plan
  /// does not have.
  private static func donenessAnswer(_ plan: CookPlan, currentStep: Int?) -> String {
    guard let current = currentStep, let step = plan.steps.first(where: { $0.index == current })
    else {
      return
        "Which part do you mean? Start the step and ask me again and I will tell you what to look for."
    }
    if let note = CookTechnique.note(in: step.text) {
      var text = note.cue
      if step.isTimed {
        text +=
          " The recipe puts about \(CookPlan.minutesText(step.minutes)) on this step, but your eyes beat the clock."
      }
      return text
    }
    if step.isTimed {
      return
        "The recipe gives about \(CookPlan.minutesText(step.minutes)) for this step and does not say what done looks like. Go by colour and smell — if it looks right and smells right, it is right."
    }
    return
      "The recipe does not say, and it does not put a time on this step either. Go by how it looks: the colour, how it moves in the pan, and how it smells."
  }

  private static func senseAnswer(_ plan: CookPlan, currentStep: Int?) -> String {
    guard let current = currentStep, let step = plan.steps.first(where: { $0.index == current })
    else {
      return "Tell me which step you are on and I will say what to look for."
    }
    if let note = CookTechnique.note(in: step.text) { return note.cue }
    return
      "The recipe does not describe it. Watch the colour and listen to the pan — a steady sizzle means it is cooking, a silence means it has gone cold and a spit means it has gone too hot."
  }

  private static func whyAnswer(_ plan: CookPlan, currentStep: Int?) -> String {
    guard let current = currentStep, let step = plan.steps.first(where: { $0.index == current })
    else {
      return "Ask me on the step itself and I will tell you what it is for."
    }
    if let note = CookTechnique.note(in: step.text) { return "\(note.why) \(note.mistake)" }
    if let batch = plan.batches.first(where: { $0.stepIndex == current }) {
      return batchReason(batch) ?? crowdingMistake
    }
    if let reason = substitutionReason(plan, step: step) { return reason }
    return
      "The recipe does not say why, and I am not going to make one up. It is doing something to the texture or the flavour — taste it before and after and you will find out which."
  }

  /// Answers for a cook who has already got into trouble. Every one of them is
  /// general kitchen knowledge with no number in it, so none of them can
  /// disagree with the recipe on the screen.
  private static let rescues: [(needles: [String], answer: String)] = [
    (["too salty", "over salted", "oversalted", "salty"],
      "More liquid, or something starchy like potato, rice or bread, will pull salt back out of a dish. Sugar and lemon only mask it, and then you have two problems."),
    (["burnt", "burned", "burning", "caught on the bottom", "stuck to the bottom", "catching"],
      "Take it off the heat and tip what is good into a clean pan without scraping the bottom. Anything that smells sharp and acrid will carry through the whole dish, so leave it behind."),
    (["lumpy", "lumps"],
      "Off the heat, and beat it hard. If that does not do it, push it through a sieve — nobody will know."),
    (["split", "curdled", "separated", "its split"],
      "Start again in a clean bowl with a little of the split mixture and beat the rest into it slowly. Heat will not bring it back; patience will."),
    (["sticking", "stuck to the pan", "keeps sticking"],
      "Usually the pan was not hot enough, or it was moved too early. Leave it alone — meat and fish let go of the pan by themselves once the crust has formed."),
    (["too thin", "watery", "runny", "wont thicken", "won't thicken"],
      "Let it reduce with the lid off, which concentrates the flavour as well as the body. Thickening with starch is faster but it always tastes a little flatter."),
    (["too thick", "gone thick", "claggy"],
      "Loosen it off the heat with a splash of the cooking liquid or water, a little at a time. Going back the other way is much harder."),
    (["bland", "tastes flat", "no flavour", "no flavor", "needs something"],
      "Salt first, then acid — a squeeze of lemon or a splash of vinegar. Almost everything that tastes flat is short of one of the two."),
    (["tough", "chewy", "still hard"],
      "If it is a slow-cooked cut it wants longer, not hotter — it is not overdone yet. If it is a quick cut it has gone past, so slice it thin across the grain and spoon the sauce over."),
    (["undercooked", "still raw", "not cooked through", "not cooked yet"],
      "Back on a low heat with a lid on, and give it longer. The recipe's time was written for somebody else's hob; yours is the one that counts."),
    (["smoking", "too hot", "spitting"],
      "The pan is too hot. Take it off the heat for a moment and turn it down before anything else goes in, or the next thing will burn before it browns."),
    (["boiling over", "boiled over", "overflowing"],
      "Lift the lid and pull it off the heat. Starchy water climbs the pan the moment there is a lid on it."),
    (["too dry", "gone dry", "dried out"],
      "Add liquid off the heat and let it come back gently. If it is meat, slice it thin and let the sauce do the work."),
  ]

  // MARK: Context handed to the model

  /// A compact, factual dump of the plan. This is the only thing the model is
  /// allowed to know, so anything absent here it must refuse to answer.
  static func context(_ plan: CookPlan) -> String {
    var parts: [String] = []
    parts.append("BRIEF FOR \(plan.title.uppercased()), \(plan.servings) servings.")
    parts.append(
      "Ingredients: "
        + plan.mise.map { "\(line($0))\($0.inPantry ? "" : " (not in the pantry)")" }
        .joined(separator: "; "))
    if !plan.equipment.isEmpty {
      parts.append(
        "Equipment: "
          + plan.equipment.map { line -> String in
            switch line.resolution {
            case .have(let owned): return "\(owned.title) (have)"
            case .substitute(let applied):
              return "\(line.requirement.utensil.title) → \(applied.stand.title) (\(applied.consequence))"
            case .missing(let advice): return "\(line.requirement.utensil.title) (missing: \(advice))"
            }
          }.joined(separator: "; "))
    }
    if !plan.batches.isEmpty {
      parts.append("Batching: " + plan.batches.map(\.sentence).joined(separator: " "))
    }
    parts.append("Timing: \(timeSentence(plan))")
    // Teaching the model is allowed to repeat. None of these lines contains a
    // number, so none of them can disagree with anything above — which is the
    // whole reason they are safe to hand over.
    let techniques = CookTechnique.all(in: plan).prefix(4)
    if !techniques.isEmpty {
      parts.append(
        "Technique in this recipe, checked and safe to teach: "
          + techniques.map { "\($0.name) — \($0.why) Watch for: \($0.cue)" }
          .joined(separator: " "))
    }
    if !plan.warnings.isEmpty { parts.append("Warnings: " + plan.warnings.joined(separator: " ")) }
    return parts.joined(separator: "\n")
  }

  /// The teaching material for one step, written out for the model.
  ///
  /// Handed over so the model rephrases something already checked instead of
  /// reaching for its own idea of what searing is. Empty when there is nothing
  /// to say, which is a real answer and not a failure.
  static func teachingGround(_ plan: CookPlan, index: Int) -> String {
    guard let step = plan.steps.first(where: { $0.index == index }) else { return "" }
    var parts: [String] = ["The cook is on step \(index + 1) of \(plan.steps.count): \(step.text)"]
    let grounded = lesson(plan, index: index)
    if let reason = grounded.reason { parts.append("Why this step is here: \(reason)") }
    if let cue = grounded.cue { parts.append("What to watch for: \(cue)") }
    if let mistake = grounded.mistake { parts.append("The usual mistake: \(mistake)") }
    if let recovery = grounded.recovery { parts.append("If it has gone wrong: \(recovery)") }
    if let meanwhile = grounded.meanwhile { parts.append("During the wait: \(meanwhile)") }
    return parts.joined(separator: "\n")
  }

  // MARK: Helpers

  static func line(_ mise: MiseLine) -> String {
    guard !mise.amount.isEmpty else { return mise.name.lowercased() }
    return "\(mise.amount) \(agreeing(mise.name, with: mise.amount))"
  }

  /// The ingredient's name, made to agree with a bare count in front of it.
  ///
  /// Only a bare count: "2" and "egg" belong to each other, so the brief said
  /// "2 egg" out loud. A count with a unit does not — "1½ tablespoons butter"
  /// is already right and pluralising the food would give "tablespoons
  /// butters". The name is left exactly alone whenever the amount names a
  /// unit, which is most lines.
  private static func agreeing(_ name: String, with amount: String) -> String {
    let lowered = name.lowercased()
    let parsed = IngredientMeasure.parse(amount)
    guard let counted = parsed.amount, (parsed.unit ?? "").isEmpty else { return lowered }
    // The head noun is the last word: "chicken breast" pluralises on "breast".
    var words = lowered.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard let last = words.popLast() else { return lowered }
    return (words + [Plural.agreeing(last, with: counted)]).joined(separator: " ")
  }

  private static func titleOf(_ line: EquipmentLine) -> String {
    line.title.lowercased()
  }

  /// What to call a tool out loud. A substituted requirement is named by the
  /// thing the cook will actually pick up, not by the thing the recipe wanted —
  /// "get the sauté pan out", never "get the wok out" when they have not got one.
  private static func toolName(_ plan: CookPlan, _ utensil: Utensil) -> String {
    guard let line = plan.equipment.first(where: { $0.requirement.utensil == utensil }) else {
      return utensil.title.lowercased()
    }
    switch line.resolution {
    case .have(let owned): return owned.title.lowercased()
    case .substitute(let applied): return applied.stand.title.lowercased()
    case .missing: return utensil.title.lowercased()
    }
  }

  /// The longest unattended step, when it is long enough to be worth planning
  /// around.
  private static func longestWait(_ plan: CookPlan) -> PlanStep? {
    plan.steps
      .filter { $0.isUnattended && $0.minutes >= 10 }
      .max { $0.minutes < $1.minutes }
  }

  /// Ingredients this step names, by name only. Never with an amount — the
  /// amount belongs to the step that uses it, and saying it early is how a cook
  /// ends up putting the whole lot in at once.
  private static func miseNames(in text: String, plan: CookPlan) -> [String] {
    let normalized = UtensilExtractor.normalize(text)
    return plan.mise.compactMap { candidate -> String? in
      let name = UtensilExtractor.normalize(candidate.name).trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty else { return nil }
      if UtensilExtractor.mentions(normalized, keyword: name) { return candidate.name.lowercased() }
      let singular = IngredientName.depluralize(name)
      if singular != name, UtensilExtractor.mentions(normalized, keyword: singular) {
        return candidate.name.lowercased()
      }
      return nil
    }
  }

  static func list(_ items: [String]) -> String {
    switch items.count {
    case 0: return ""
    case 1: return items[0]
    case 2: return "\(items[0]) and \(items[1])"
    default: return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }
  }

  private static func contains(_ normalized: String, _ needles: [String]) -> Bool {
    needles.contains { UtensilExtractor.mentions(normalized, keyword: $0) }
  }

  private static func miseLine(matching normalized: String, in plan: CookPlan) -> MiseLine? {
    // Longest ingredient name first, so "chicken stock" beats "chicken".
    plan.mise
      .sorted { $0.name.count > $1.name.count }
      .first { candidate in
        let name = UtensilExtractor.normalize(candidate.name).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return false }
        if UtensilExtractor.mentions(normalized, keyword: name) { return true }
        let singular = IngredientName.depluralize(name)
        return singular != name && UtensilExtractor.mentions(normalized, keyword: singular)
      }
  }

  private static func utensil(matching normalized: String) -> Utensil? {
    Utensil.allCases
      .sorted { $0.title.count > $1.title.count }
      .first {
        UtensilExtractor.mentions(
          normalized,
          keyword: UtensilExtractor.normalize($0.title).trimmingCharacters(in: .whitespaces))
      }
  }
}
