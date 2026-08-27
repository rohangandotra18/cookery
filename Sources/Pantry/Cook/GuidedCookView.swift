import SwiftUI
import UIKit

/// The guided cook: brief first, then one step at a time.
///
/// Two things here are less obvious than they look.
///
/// **Every clock is wall-clock.** Elapsed time is `Date.now - startedAt`
/// rendered by a `TimelineView`, never a counter incremented on a tick. A cook
/// puts the phone down, answers a message, and comes back four minutes later;
/// a tick-counting timer would have been suspended for all four of those
/// minutes and would quietly under-report every duration the app then learns
/// from. Timestamps survive backgrounding, screen lock and low-power mode.
///
/// **Only a finished cook is recorded.** Backing out records nothing, and
/// `CookTimingModel.isPlausible` throws away the eleven-hour "cook" that is
/// really a phone left face-up on the counter overnight. A learning feature
/// that learns from garbage is worse than one that learns nothing.
struct GuidedCookView: View {
  let detail: RecipeDetail
  var model: PantryModel
  /// Owned by `RecipeDetailView`, which is always still on the stack: this
  /// screen is only ever pushed from there. Shared so its "I cooked this" and
  /// the one below are the same deduction, and so "Cook it again" re-arms
  /// both. See `PantryModel.CookTicket`.
  @Binding private var cookSession: UUID

  @Bindable private var inventory = UtensilInventory.shared
  @Bindable private var substitutions = UtensilSubstitutionMemory.shared
  @Bindable private var timing = CookTimingMemory.shared

  @State private var phase: Phase = .brief
  @State private var servings: Int
  @State private var plan: CookPlan?
  @State private var coach: CookCoach?
  @State private var voice = CookCoachVoice()
  @State private var listener = CookCoachListener()
  /// The last thing the coach heard and acted on, echoed under the microphone
  /// so a misheard command is visible rather than mysterious.
  @State private var heard: String?

  @State private var stepIndex = 0
  @State private var cookStartedAt: Date?
  @State private var stepStartedAt: Date?

  /// What the coach has to say about the step on screen. Set from
  /// `CookNarrator` the instant the step changes and then replaced by the
  /// model's version if there is one, so the teaching card is never empty
  /// while something is being thought about.
  @State private var lesson: CoachStepLesson?
  /// Steps the coach has already talked through. A step in here gets the short
  /// version next time round: the reason and the common mistake are worth
  /// hearing once, not every time the cook taps Back.
  @State private var taughtSteps: Set<Int> = []

  @State private var spokenBrief: String?
  // Held so they can be cancelled. An unstructured `Task` awaiting the model
  // outlives the screen otherwise, and a narration that arrives after dismissal
  // would speak into a released audio session — re-ducking the user's music on
  // a screen they have already left.
  @State private var briefTask: Task<Void, Never>?
  @State private var speechTask: Task<Void, Never>?
  @State private var askTask: Task<Void, Never>?
  @State private var isDismissed = false
  @State private var question = ""
  @State private var answer: String?
  @State private var isAnswering = false
  @State private var recordedOutcome: String?

  private enum Phase { case brief, cooking, done }

  init(
    detail: RecipeDetail, model: PantryModel, servings: Int? = nil, cookSession: Binding<UUID>
  ) {
    self.detail = detail
    self.model = model
    _servings = State(
      initialValue: PantryModel.cookServings(
        planned: servings, householdSize: HouseholdSettings.shared.householdSize))
    _cookSession = cookSession
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        header
        if let plan {
          switch phase {
          case .brief: briefSection(plan)
          case .cooking: cookingSection(plan)
          case .done: doneSection(plan)
          }
        } else {
          ProgressView()
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        }
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
    // Settings and Cook hide their own navigation bars. A screen pushed from
    // one of them has to ask for the bar back or it arrives with no way out.
    .toolbar(.visible, for: .navigationBar)
    .task {
      isDismissed = false
      rebuild()
      let coach = CookCoach(plan: plan ?? CookPlan.build(
        detail: detail, servings: servings, inventory: inventory.snapshot))
      coach.prepare()
      self.coach = coach
      // Shut the microphone while the coach talks, open it again after. Without
      // this the recognizer transcribes the synthesizer and the screen acts on
      // the coach's own words — a step reading "next, add the onions" advances
      // itself.
      voice.onSpeakingChanged = { speaking in
        if speaking {
          listener.hold()
        } else {
          listener.resume()
        }
      }
      // The transitions above are not enough on their own: tapping the
      // microphone while the coach is mid-sentence would go live with no
      // speaking-changed event due until the sentence ends. The listener asks
      // this before opening the microphone and starts held instead.
      listener.shouldStartHeld = { voice.isSpeaking }
      listener.onPhrase = { phrase in
        handleSpoken(phrase)
      }
      refreshBrief()
    }
    .onDisappear {
      isDismissed = true
      briefTask?.cancel()
      speechTask?.cancel()
      askTask?.cancel()
      briefTask = nil
      speechTask = nil
      askTask = nil
      // Nil the callbacks before tearing down. `voice.stop()` publishes a final
      // `isSpeaking = false`, and a `resume()` in reply to it would reopen the
      // microphone on a screen that is going away.
      voice.onSpeakingChanged = nil
      listener.onPhrase = nil
      listener.shouldStartHeld = nil
      voice.stop()
      listener.stop()
      UIApplication.shared.isIdleTimerDisabled = false
    }
    // The screen must not lock in the middle of a cook.
    //
    // Reading a step and then doing it takes longer than the auto-lock, and the
    // coach cannot speak with the screen off: speech-while-locked needs the
    // `audio` background mode, which this app deliberately does not declare. So
    // a locked phone silently ended the hands-free cook, mid-recipe, with wet
    // hands. Only while actually cooking — the brief and the done screen are
    // ordinary screens and should behave like ordinary screens.
    .onChange(of: phase) { _, now in
      UIApplication.shared.isIdleTimerDisabled = (now == .cooking)
    }
  }

  // MARK: - Talking back

  /// Acts on something the cook said out loud.
  ///
  /// Commands drive the screen; everything else goes to the coach as a
  /// question. `CookVoiceCommand` draws that line — and specifically keeps
  /// "what's next?" on the question side, because answering it by *skipping a
  /// step* loses the user's place with their hands full.
  private func handleSpoken(_ phrase: String) {
    guard !isDismissed, let command = CookVoiceCommand.parse(phrase) else { return }
    heard = phrase
    switch command {
    case .next:
      guard phase == .cooking, let plan else {
        if phase == .brief { start() }
        return
      }
      goNext(plan)
    case .back:
      guard phase == .cooking else { return }
      goBack()
    case .repeatStep:
      guard let plan else { return }
      if phase == .cooking {
        // Said again from what is already on screen rather than asked for
        // again. A repeat is wanted now, with wet hands, and waiting on the
        // model for a sentence that is already sitting in front of them is the
        // wrong trade.
        if let lesson {
          voice.speak(lesson.spoken(isRepeat: true))
        } else {
          teach(plan, isRepeat: true)
        }
      } else {
        voice.speak(briefToSpeak(plan))
      }
    case .start:
      if phase != .cooking { start() }
    case .finish:
      guard phase == .cooking, let plan else { return }
      finish(plan)
    case .quiet:
      speechTask?.cancel()
      voice.stop()
    case .question(let asked):
      ask(asked)
    }
  }

  // MARK: - Header

  private var header: some View {
    VStack(alignment: .leading, spacing: 10) {
      PageHeader(
        "Cook with me",
        subtitle: detail.name
      ) {
        HStack(spacing: 8) {
          micButton
          speakButton
        }
      }
      if let note = coach?.backendNote {
        Text(note)
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
      }
      if let note = listener.note, listener.state != .listening {
        Text(note)
          .font(.caption)
          .foregroundStyle(Theme.amber.opacity(0.85))
          .fixedSize(horizontal: false, vertical: true)
      }
      if listener.state.isOn {
        // The live transcript, then what was acted on. Both matter: the first
        // says the microphone is working, the second says what it understood,
        // and a hands-free control that gives no feedback at all is one the
        // user stops trusting after the first mishearing.
        Text(spokenCaption)
          .font(.caption)
          .foregroundStyle(Theme.olive)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var speakButton: some View {
    Button {
      voice.isEnabled.toggle()
      // Turning it on mid-step should say the step, not wait for the next one.
      // In full, too: someone who has just asked to be talked to has not heard
      // any of it yet, whatever the screen has been showing.
      if voice.isEnabled, phase == .cooking {
        if let lesson {
          voice.speak(lesson.spoken(isRepeat: false))
        } else if let plan {
          teach(plan)
        }
      }
    } label: {
      Image(systemName: voice.isEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
        .font(.body.weight(.semibold))
        .foregroundStyle(voice.isEnabled ? Theme.cream : Theme.olive)
        .frame(width: 40, height: 40)
        .background(
          voice.isEnabled ? Theme.olive : Theme.olive.opacity(0.12), in: Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(voice.isEnabled ? "Stop reading steps aloud" : "Read steps aloud")
  }

  /// Hands-free control.
  ///
  /// Turning it on turns speech on too. A coach that listens but does not talk
  /// back leaves the user watching a screen they cannot touch, which is the
  /// problem this is here to solve.
  private var micButton: some View {
    Button {
      if listener.state.isOn {
        listener.stop()
        heard = nil
      } else {
        voice.isEnabled = true
        listener.start()
      }
    } label: {
      Image(systemName: listener.state.isOn ? "mic.fill" : "mic.slash.fill")
        .font(.body.weight(.semibold))
        .foregroundStyle(listener.state.isOn ? Theme.cream : Theme.olive)
        .frame(width: 40, height: 40)
        .background(listener.state.isOn ? Theme.olive : Theme.olive.opacity(0.14), in: Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(listener.state.isOn ? "Stop listening" : "Talk to the coach")
  }

  private var spokenCaption: String {
    if !listener.partial.isEmpty { return "“\(listener.partial)”" }
    if let heard { return "Heard “\(heard)”" }
    if listener.state == .held { return "Listening again in a moment…" }
    if listener.state == .asking { return "Waiting for permission…" }
    return "Listening — try “next”, “repeat”, “is it done?” or “how much garlic?”"
  }

  // MARK: - Brief

  @ViewBuilder
  private func briefSection(_ plan: CookPlan) -> some View {
    if !plan.warnings.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(plan.warnings, id: \.self) { warning in
          Label {
            Text(warning).font(.subheadline.weight(.medium))
          } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
          }
          .foregroundStyle(Theme.amber)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
    }

    servingsCard(plan)
    timeCard(plan)
    miseCard(plan)
    equipmentCard(plan)
    orientationCard(plan)

    // Only worth its space when the model actually rewrote it. On the
    // deterministic path this card would repeat the cards above it word for
    // word, so it is only ever a *spoken* alternative there — the teaching that
    // is worth reading is in the orientation card, which every device gets.
    if coach?.backend == .appleIntelligence, let spokenBrief, !spokenBrief.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("The short version")
        Text(spokenBrief)
          .font(.body)
          .foregroundStyle(Theme.ink.opacity(0.85))
          .frame(maxWidth: .infinity, alignment: .leading)
          .pantryCard()
      }
    }

    Button {
      voice.isEnabled = true
      voice.speak(briefToSpeak(plan))
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "speaker.wave.2.fill")
        Text("Read it to me")
      }
    }
    .buttonStyle(PillButtonStyle(tint: Theme.olive))
    .frame(maxWidth: .infinity)

    Button(plan.steps.isEmpty ? "No steps to walk through" : "Start cooking") {
      start()
    }
    .buttonStyle(.pantryPrimary)
    .disabled(plan.steps.isEmpty)
  }

  /// Where a teacher sets someone up.
  ///
  /// The cards above say what and how much; this one says what is about to
  /// happen and what to pay attention to, which is the part nobody writes down
  /// and everybody needs. It is deliberately not gated on the model: on a
  /// device with no Apple Intelligence — which is most of them — this is the
  /// whole of the teaching on this screen.
  private func orientationCard(_ plan: CookPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Before you start")
      VStack(alignment: .leading, spacing: 10) {
        // Lead time comes first or it comes too late. Someone reading this at
        // six o'clock needs to know now that the beans wanted soaking last
        // night, not after the equipment list.
        if let lead = PrepLead.advice(for: detail) {
          Label {
            Text(lead)
              .font(.subheadline.weight(.medium))
              .fixedSize(horizontal: false, vertical: true)
          } icon: {
            Image(systemName: "moon.zzz.fill")
          }
          .foregroundStyle(Theme.amber)
        }
        Text(CookNarrator.orientation(plan))
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.85))
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
    }
  }

  private func servingsCard(_ plan: CookPlan) -> some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: "person.2.fill")
      Text("Serves")
        .foregroundStyle(Theme.ink)
      Spacer()
      Text("\(servings)")
        .font(.body.weight(.semibold).monospacedDigit())
        .foregroundStyle(Theme.ink)
      Stepper("Serves", value: $servings, in: 1...24)
        .labelsHidden()
        .onChange(of: servings) { _, _ in rebuild() }
    }
    .pantryCard()
  }

  private func timeCard(_ plan: CookPlan) -> some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: "clock.fill", tint: Theme.olive)
      VStack(alignment: .leading, spacing: 2) {
        Text(CookPlan.minutesText(plan.totalMinutes))
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.ink)
        Text(CookNarrator.timeSentence(plan))
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .pantryCard()
  }

  private func miseCard(_ plan: CookPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Everything you need")
      VStack(alignment: .leading, spacing: 10) {
        ForEach(plan.mise) { line in
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: line.inPantry ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(line.inPantry ? Theme.olive : Theme.scanMiss.opacity(0.75))
            VStack(alignment: .leading, spacing: 2) {
              Text(line.name)
                .foregroundStyle(Theme.ink)
              if let perBatch = line.perBatchAmount {
                Text("about \(perBatch) per batch")
                  .font(.caption)
                  .foregroundStyle(Theme.amber)
              }
            }
            Spacer(minLength: 8)
            Text(line.amount)
              .foregroundStyle(Theme.ink.opacity(0.55))
          }
          .font(.subheadline)
        }
        if plan.mise.isEmpty {
          Text("This recipe does not list ingredients.")
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.5))
        }
        if !plan.missingIngredients.isEmpty {
          Divider().overlay(Theme.rule)
          Text(
            "Not in the pantry: \(CookNarrator.list(plan.missingIngredients.map { $0.name.lowercased() }))."
          )
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      .pantryCard()
    }
  }

  private func equipmentCard(_ plan: CookPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Your kitchen")
      VStack(alignment: .leading, spacing: 12) {
        if plan.equipment.isEmpty {
          Text("Nothing special — a pan and a spoon.")
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.6))
        }
        ForEach(plan.equipment) { line in
          equipmentRow(line)
        }
        ForEach(plan.batches) { note in
          Label {
            Text(note.sentence)
              .font(.caption)
              .fixedSize(horizontal: false, vertical: true)
          } icon: {
            Image(systemName: "square.split.2x1")
          }
          .foregroundStyle(Theme.amber)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
      NavigationLink {
        UtensilSettingsView()
      } label: {
        Text("Edit what is in your kitchen")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.olive)
          .padding(.leading, 4)
      }
    }
  }

  @ViewBuilder
  private func equipmentRow(_ line: EquipmentLine) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: line.requirement.utensil.icon)
        .font(.body)
        .foregroundStyle(tint(for: line))
        .frame(width: 24)
      VStack(alignment: .leading, spacing: 3) {
        Text(line.title)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink)
        Text(line.detail)
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .fixedSize(horizontal: false, vertical: true)
        if line.needsDecision, case .substitute(let applied) = line.resolution {
          // The answer is remembered, so this question is asked once per pair
          // and never again — accepted substitutions are applied silently next
          // time, rejected ones are not offered again.
          HStack(spacing: 10) {
            Button("Use it") {
              substitutions.accept(
                required: line.requirement.utensil, stand: applied.stand.utensil)
              rebuild()
            }
            .buttonStyle(PillButtonStyle(tint: Theme.olive))
            Button("No") {
              substitutions.reject(
                required: line.requirement.utensil, stand: applied.stand.utensil)
              rebuild()
            }
            .buttonStyle(PillButtonStyle(tint: Theme.ink.opacity(0.35)))
          }
          .padding(.top, 2)
        }
      }
      Spacer(minLength: 0)
    }
  }

  private func tint(for line: EquipmentLine) -> Color {
    switch line.resolution {
    case .have: Theme.olive
    case .substitute: Theme.amber
    case .missing: Theme.scanMiss
    }
  }

  // MARK: - Cooking

  @ViewBuilder
  private func cookingSection(_ plan: CookPlan) -> some View {
    let step = plan.steps.indices.contains(stepIndex) ? plan.steps[stepIndex] : nil

    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SectionLabel("Step \(stepIndex + 1) of \(plan.steps.count)")
        Spacer()
        if let cookStartedAt {
          ElapsedLabel(since: cookStartedAt, prefix: "total")
        }
      }
      VStack(alignment: .leading, spacing: 14) {
        Text(step?.text ?? "Done.")
          .font(Theme.serif(22, weight: .regular, relativeTo: .title3))
          .foregroundStyle(Theme.ink)
          .fixedSize(horizontal: false, vertical: true)

        if let step {
          HStack(spacing: 12) {
            IconBadge(
              systemImage: step.isUnattended ? "hourglass" : "timer",
              tint: step.isTimed ? Theme.amber : Theme.ink.opacity(0.35))
            VStack(alignment: .leading, spacing: 2) {
              Text(
                step.isTimed
                  ? "About \(CookPlan.minutesText(step.minutes))"
                  : "No time given — go by how it looks")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.ink)
              if let stepStartedAt {
                ElapsedLabel(since: stepStartedAt, prefix: "on this step")
              }
            }
            Spacer(minLength: 0)
          }
          if let note = plan.batches.first(where: { $0.stepIndex == step.index }) {
            Text(note.sentence)
              .font(.caption)
              .foregroundStyle(Theme.amber)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()

      if let lesson { teachingCard(lesson) }

      HStack(spacing: 12) {
        Button("Back") { goBack() }
          .buttonStyle(PillButtonStyle(tint: Theme.ink.opacity(0.35)))
          .disabled(stepIndex == 0)
        Button(stepIndex + 1 >= plan.steps.count ? "Finish" : "Next") { goNext(plan) }
          .buttonStyle(.pantryPrimary)
      }

      askBox(plan)

      Button {
        phase = .brief
        speechTask?.cancel()
        voice.stop()
      } label: {
        Text("Stop without recording")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(0.45))
          .frame(maxWidth: .infinity, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .padding(.top, 4)
    }
  }

  /// The teaching under the step.
  ///
  /// Four separate quiet lines, not one paragraph. A cook glancing at this with
  /// their hands in a bowl is looking for one of these — usually "what should
  /// this look like" or "it has gone wrong, now what" — and a blob makes them
  /// read all of it to find the one they want.
  ///
  /// The step's own words stay above in the serif, untouched. What is here is
  /// the coach talking around them; the recipe is still the recipe.
  @ViewBuilder
  private func teachingCard(_ lesson: CoachStepLesson) -> some View {
    let rows = teachingRows(lesson)
    if !rows.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("From the coach")
        VStack(alignment: .leading, spacing: 12) {
          ForEach(rows) { row in
            HStack(alignment: .top, spacing: 10) {
              Image(systemName: row.icon)
                .font(.caption)
                .foregroundStyle(row.tint)
                .frame(width: 18)
              VStack(alignment: .leading, spacing: 2) {
                Text(row.label)
                  .font(.caption2.weight(.semibold))
                  .textCase(.uppercase)
                  .foregroundStyle(Theme.ink.opacity(0.4))
                Text(row.text)
                  .font(.subheadline)
                  .foregroundStyle(Theme.ink.opacity(0.8))
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer(minLength: 0)
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pantryCard()
      }
    }
  }

  private struct TeachingRow: Identifiable {
    var label: String
    var icon: String
    var tint: Color
    var text: String

    var id: String { label }
  }

  private func teachingRows(_ lesson: CoachStepLesson) -> [TeachingRow] {
    var rows: [TeachingRow] = []
    if let reason = lesson.reason {
      rows.append(TeachingRow(label: "Why", icon: "lightbulb", tint: Theme.olive, text: reason))
    }
    if let cue = lesson.cue {
      rows.append(TeachingRow(label: "Watch for", icon: "eye", tint: Theme.amber, text: cue))
    }
    if let mistake = lesson.mistake {
      rows.append(
        TeachingRow(
          label: "Easy to get wrong", icon: "exclamationmark.triangle", tint: Theme.amber,
          text: mistake))
    }
    if let recovery = lesson.recovery {
      rows.append(
        TeachingRow(
          label: "If it goes wrong", icon: "arrow.uturn.backward", tint: Theme.ink.opacity(0.45),
          text: recovery))
    }
    if let meanwhile = lesson.meanwhile {
      rows.append(
        TeachingRow(label: "Meanwhile", icon: "hourglass", tint: Theme.olive, text: meanwhile))
    }
    return rows
  }

  private func askBox(_ plan: CookPlan) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Ask")
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          TextField("How much garlic?", text: $question)
            .textFieldStyle(.pantry)
            .submitLabel(.send)
            .onSubmit { ask() }
          Button {
            ask()
          } label: {
            Image(systemName: "arrow.up")
              .font(.body.weight(.semibold))
              .foregroundStyle(Theme.cream)
              .frame(width: 40, height: 40)
              .background(Theme.olive, in: Circle())
          }
          .buttonStyle(.plain)
          .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty || isAnswering)
          .accessibilityLabel("Ask")
        }
        if isAnswering {
          HStack(spacing: 8) {
            ProgressView().tint(Theme.olive)
            Text("Thinking…").font(.caption).foregroundStyle(Theme.ink.opacity(0.5))
          }
        } else if let answer {
          Text(answer)
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.85))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
    }
  }

  // MARK: - Done

  @ViewBuilder
  private func doneSection(_ plan: CookPlan) -> some View {
    EmptyStateCard(
      systemImage: "checkmark.seal.fill",
      title: "Done",
      message: recordedOutcome ?? "Nicely done."
    )
    cookedButton

    Button("Cook it again") {
      phase = .brief
      stepIndex = 0
      lesson = nil
      // Second time round is a second cook, not a repeat: the reason and the
      // mistake are worth hearing again on a dish you last made weeks ago.
      taughtSteps.removeAll()
      // A real second cook draws the pantry down a second time, which the old
      // view-local flag made impossible: it stayed true for the life of the
      // screen. A new ticket re-arms this button and the recipe screen's.
      cookSession = UUID()
      rebuild()
    }
    .font(.subheadline.weight(.medium))
    .foregroundStyle(Theme.olive)
    .frame(maxWidth: .infinity)
  }

  /// Deducts what the brief actually showed: the mise is scaled to `servings`,
  /// so the pantry has to come down by the scaled amount too.
  private var cookedButton: some View {
    let button = model.cookButton(recipeID: detail.id, session: cookSession)
    return Button(button.title) {
      model.cooked(detail, servings: servings, session: cookSession)
    }
    .buttonStyle(PrimaryButtonStyle(tint: Theme.olive))
    .disabled(button.isDone)
  }

  // MARK: - Actions

  private func rebuild() {
    plan = CookPlan.build(
      detail: detail,
      servings: servings,
      inventory: inventory.snapshot,
      substitutionMemory: substitutions.snapshot,
      timing: timing.profile,
      pantry: PantryStore.shared.normalizedNames(),
      allergens: HouseholdProfile.shared.allAllergens,
      diets: HouseholdProfile.shared.activeDiets
    )
    if let plan { coach?.plan = plan }
    // The model's paragraph quotes this plan's quantities and equipment. Once
    // the servings move or a substitution is settled it contradicts the cards
    // directly above it — and "Read it to me" would say the old numbers out
    // loud — so it goes and is asked for again.
    refreshBrief()
    // The step card carries the same quantities and the same stand-in
    // equipment, so it is stale for the same reason. Rebuilt from the plan and
    // not from the model: a substitution settled mid-cook should refresh the
    // card, not start reading the step out again over the extractor fan.
    if phase == .cooking, let plan { lesson = CookNarrator.lesson(plan, index: stepIndex) }
  }

  /// Re-requests the spoken brief for the current plan.
  ///
  /// The handle is kept so a request made for four servings cannot land after
  /// one made for eight.
  private func refreshBrief() {
    guard let coach else { return }
    briefTask?.cancel()
    spokenBrief = nil
    briefTask = Task {
      let text = await coach.brief()
      guard !Task.isCancelled, !isDismissed else { return }
      spokenBrief = text
    }
  }

  private func start() {
    guard let plan, !plan.steps.isEmpty else { return }
    stepIndex = 0
    cookStartedAt = .now
    stepStartedAt = .now
    phase = .cooking
    answer = nil
    taughtSteps.removeAll()
    teach(plan)
  }

  private func goBack() {
    guard stepIndex > 0 else { return }
    stepIndex -= 1
    stepStartedAt = .now
    answer = nil
    if let plan { teach(plan) }
  }

  private func goNext(_ plan: CookPlan) {
    guard stepIndex + 1 < plan.steps.count else {
      finish(plan)
      return
    }
    stepIndex += 1
    stepStartedAt = .now
    answer = nil
    teach(plan)
  }

  private func finish(_ plan: CookPlan) {
    speechTask?.cancel()
    voice.stop()
    phase = .done
    guard let started = cookStartedAt else {
      recordedOutcome = "Nicely done."
      return
    }
    let elapsed = Date.now.timeIntervalSince(started) / 60
    // Learn on the hands-on part, which is the part the factor is applied to.
    //
    // It used to record the whole wall-clock against the whole nominal total,
    // waiting included — and `CookPlan` then multiplied a total that contains
    // an oven and a marinade by the result. A cook who is genuinely 20% slower
    // with a knife came out as 20% slower at everything, including at
    // standing still. Both sides of the ratio have the waiting taken out, so
    // they measure the same thing.
    let waiting = Double(plan.nominal.unattendedMinutes)
    let accepted = timing.recordCook(
      recipeID: detail.id,
      category: detail.category,
      nominalMinutes: Double(max(1, plan.nominal.activeMinutes)),
      actualMinutes: elapsed - waiting
    )
    cookStartedAt = nil
    stepStartedAt = nil
    if accepted {
      recordedOutcome =
        "That took you \(CookPlan.minutesText(Int(elapsed.rounded()))). Noted — next time’s estimate will say so."
    } else {
      // Deliberately quiet about *why*. "Your cook was implausible" is not a
      // sentence anyone needs after dinner.
      recordedOutcome = "Nicely done."
    }
  }

  /// Teaches the step the cook is on, and says the parts worth hearing.
  ///
  /// The plan's own lesson goes on screen first and synchronously, so the card
  /// under the step is never blank while a model is thinking — and on a device
  /// without one, that is the whole of it. Speech waits for the model, because
  /// hearing the flat version and then the good one is worse than a short
  /// pause.
  ///
  /// The lesson is fetched whether or not speech is on: it is rendered either
  /// way now, and it used to be skipped entirely with the speaker off.
  ///
  /// `taughtSteps` is what makes a repeat a repeat. Going back to a step
  /// already heard gets the instruction and the sense cue; the reason and the
  /// common mistake are said the first time and not again.
  private func teach(_ plan: CookPlan, isRepeat: Bool? = nil) {
    guard let coach else { return }
    let index = stepIndex
    let repeating = isRepeat ?? taughtSteps.contains(index)
    taughtSteps.insert(index)
    lesson = CookNarrator.lesson(plan, index: index)
    speechTask?.cancel()
    speechTask = Task {
      let taught = await coach.lesson(forStep: index)
      guard !Task.isCancelled, !isDismissed, stepIndex == index else { return }
      lesson = taught
      guard voice.isEnabled else { return }
      voice.speak(taught.spoken(isRepeat: repeating))
    }
  }

  /// The brief as it is said out loud. Lead time is prefixed rather than
  /// buried: it is the one thing that is useless once it is too late.
  private func briefToSpeak(_ plan: CookPlan) -> String {
    let text = spokenBrief ?? CookNarrator.brief(plan)
    guard let lead = PrepLead.advice(for: detail) else { return text }
    return "\(lead) \(text)"
  }

  /// Asks the coach, from the text field or from the microphone.
  private func ask(_ spoken: String? = nil) {
    let asked = (spoken ?? question).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !asked.isEmpty, let coach else { return }
    if spoken == nil { question = "" }
    isAnswering = true
    // Where the cook actually is. Without it "what next?" answers with step one
    // and "how long?" quotes the whole recipe, on every step but the first.
    let currentStep = phase == .cooking ? stepIndex : nil
    askTask?.cancel()
    askTask = Task {
      let reply = await coach.answer(asked, currentStep: currentStep)
      // Cleared before the cancellation check, not after it. Asking a second
      // question cancels the first, and the old code returned from the
      // cancelled task without ever putting `isAnswering` back — so the "Ask"
      // button stayed disabled and the spinner stayed up for the rest of the
      // cook. The *replacing* task sets it true again a moment later, so
      // clearing it here cannot flicker the wrong way.
      isAnswering = false
      guard !Task.isCancelled, !isDismissed else { return }
      answer = reply
      voice.speak(reply)
    }
  }
}

/// Wall-clock elapsed time. `TimelineView` recomputes from `Date`, so the
/// number is right after the app has been in the background — which a
/// tick-counting timer would not be.
private struct ElapsedLabel: View {
  let since: Date
  var prefix: String

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      Text("\(prefix) \(Self.format(context.date.timeIntervalSince(since)))")
        .font(.caption.monospacedDigit())
        .foregroundStyle(Theme.ink.opacity(0.5))
    }
  }

  private static func format(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let minutes = total / 60
    let rest = total % 60
    return String(format: "%d:%02d", minutes, rest)
  }
}
