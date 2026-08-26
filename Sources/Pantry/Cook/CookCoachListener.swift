import AVFoundation
import Observation
import Speech

/// Listens for the cook.
///
/// The point of a cooking coach is that your hands are in a bowl. Until now the
/// only way to ask it anything was to type into a text field, which is the one
/// thing the situation rules out — so the ask box was a feature you could only
/// use when you did not need it.
///
/// Three things this is careful about:
///
/// **It stops listening while the coach is talking.** Otherwise the microphone
/// hears the synthesizer, the recognizer transcribes the coach's own words, and
/// the screen obediently acts on them — a step that reads "next, add the
/// onions" advances itself.
///
/// **It prefers on-device recognition, and says so.** `requiresOnDeviceRecognition`
/// keeps kitchen audio off Apple's servers, which is what the README promises
/// about this screen. Where the device cannot do it, listening is simply not
/// offered rather than quietly falling back to the network.
///
/// **Every failure is silent and recoverable.** Permission refused, no
/// recognizer for the locale, the audio engine failing to start, an
/// interruption from a phone call: all of them leave the cook with a working
/// screen and a microphone button that is off.
@MainActor
@Observable
final class CookCoachListener {

  enum State: Equatable {
    /// The user has not turned it on.
    case off
    /// Waiting on the user's answer to the permission prompt.
    case asking
    /// Microphone or speech recognition refused in Settings.
    case denied
    /// No speech recognizer for this device or language.
    case unavailable
    /// Live, transcribing.
    case listening
    /// On, but held while the coach speaks.
    case held

    var isOn: Bool {
      switch self {
      case .listening, .held, .asking: true
      case .off, .denied, .unavailable: false
      }
    }
  }

  private(set) var state: State = .off
  /// What is being heard right now, for the caption under the microphone. Not
  /// acted on — only a finished phrase is.
  private(set) var partial = ""

  /// Called with each finished utterance, on the main actor.
  var onPhrase: ((String) -> Void)?

  /// Asked as listening is about to go live. True means "the coach is talking
  /// right now" — going live would transcribe the synthesizer, and no
  /// speaking-changed transition is coming until the sentence ends, so `begin()`
  /// starts held instead and the ordinary resume path opens the microphone the
  /// moment the coach stops.
  var shouldStartHeld: (() -> Bool)?

  /// A line to put on screen when listening is not available. Nil when there is
  /// nothing useful to say — a device with no recognizer is not the user's
  /// problem to solve.
  private(set) var note: String?

  private let recognizer = SFSpeechRecognizer(locale: Locale.current)
  /// The audio hardware, behind something `deinit` is allowed to touch.
  ///
  /// A `@MainActor` class may not reach a non-`Sendable` stored property from
  /// its nonisolated `deinit`, and the engine and its tap are exactly the parts
  /// that outlive a forgotten `stop()` and go on holding the microphone. Same
  /// shape, and same reason, as `SpeechEngine` in `CookCoachVoice`.
  private nonisolated let mic = MicrophoneTap()
  /// Set while `hold()` is in force, so `resume()` knows whether it was this
  /// class that stopped or the user.
  private var wasListening = false
  /// Guards the phrase callback: a recognizer emits the same final result more
  /// than once when a segment is finalised and then the task ends.
  private var lastDelivered = ""
  /// Recognitions that ended in an error without producing anything, in a row.
  /// A recognizer that fails the instant it starts would otherwise be restarted
  /// as fast as the CPU allows, for the rest of the cook.
  private var consecutiveFailures = 0
  /// Names the live recognition task, so callbacks from a torn-down one are
  /// ignored. A cancelled task still delivers its already-finalised result a
  /// second time and then the cancellation error; both arrive after `restart()`
  /// has moved on. Without the token the replayed final passes the freshly
  /// reset `lastDelivered` check — one spoken "next" advances two steps — and
  /// the cancellation error counts toward giving up on a listener that is
  /// working fine.
  private var generation = 0

  /// How many failed starts in a row before listening gives up.
  static let failuresBeforeGivingUp = 4

  // MARK: - Turning on and off

  /// Asks for permission if needed, then starts.
  func start() {
    guard !state.isOn else { return }
    guard let recognizer, recognizer.isAvailable else {
      state = .unavailable
      note = "Speech recognition is not available on this device."
      return
    }
    guard recognizer.supportsOnDeviceRecognition else {
      // Refusing rather than falling back is the point. Kitchen audio going to
      // a server would contradict what this screen promises, and the promise is
      // worth more than the feature.
      state = .unavailable
      note = "Speech recognition is not available for this language, so listening stays off."
      return
    }
    state = .asking
    Task { await requestPermission() }
  }

  func stop() {
    wasListening = false
    consecutiveFailures = 0
    tearDown()
    state = .off
    partial = ""
  }

  /// Silences the microphone while the coach speaks, without turning it off.
  func hold() {
    guard state == .listening else { return }
    wasListening = true
    tearDown()
    state = .held
    partial = ""
  }

  /// Picks listening back up after the coach has finished.
  func resume() {
    guard state == .held, wasListening else { return }
    wasListening = false
    begin()
  }

  // MARK: - Permission

  private func requestPermission() async {
    let speech = await Self.requestSpeechAuthorization()
    // `stop()` may have run while the prompt was up — the user toggling the
    // microphone straight back off, or the screen being dismissed. Acting on
    // the stale continuation would reopen the microphone on a screen with
    // nothing left to close it.
    guard state == .asking else { return }
    guard speech == .authorized else {
      state = .denied
      note = "Speech recognition is off for Cookery. Turn it on in Settings to talk to the coach."
      return
    }
    let micGranted = await Self.requestMicrophoneAccess()
    guard state == .asking else { return }
    guard micGranted else {
      state = .denied
      note = "The microphone is off for Cookery. Turn it on in Settings to talk to the coach."
      return
    }
    note = nil
    begin()
  }

  /// `nonisolated`, and that is not tidiness — it is the difference between
  /// working and trapping.
  ///
  /// Both of these APIs call their completion handler on a queue of their own
  /// choosing (TCC's XPC reply queue, in practice). A `withCheckedContinuation`
  /// written inline in a `@MainActor` method inherits that isolation, so
  /// `continuation.resume` runs `dispatch_assert_queue` against the main queue
  /// from a TCC worker thread and the app dies with `EXC_BREAKPOINT` the
  /// instant the user taps Allow. Hoisting the wait into a `nonisolated static`
  /// puts the continuation on the generic executor, where resuming from any
  /// thread is exactly what is expected; the `await` then hops back here.
  private nonisolated static func requestSpeechAuthorization() async
    -> SFSpeechRecognizerAuthorizationStatus
  {
    await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
    }
  }

  private nonisolated static func requestMicrophoneAccess() async -> Bool {
    await withCheckedContinuation { continuation in
      AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
    }
  }

  // MARK: - The recognizer

  private func begin() {
    guard let recognizer, recognizer.isAvailable else {
      state = .unavailable
      return
    }
    if shouldStartHeld?() == true {
      wasListening = true
      state = .held
      partial = ""
      return
    }
    KitchenAudioSession.requireRecording()

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true
    // Ordinary kitchen words the general model mishears, plus the words this
    // screen actually acts on.
    request.contextualStrings = [
      "next step", "go back", "repeat that", "how long", "how much", "simmer", "sauté",
      "preheat", "whisk", "fold", "deglaze", "julienne", "blanch",
    ]
    lastDelivered = ""

    let format = mic.inputFormat()
    // A zero sample rate means the session never actually gave us an input —
    // installing a tap on that format throws an Objective-C exception that no
    // Swift `do/catch` can see, and the app dies. Checking is the only defence.
    guard format.sampleRate > 0, format.channelCount > 0 else {
      tearDown()
      state = .unavailable
      note = "The microphone is busy. Close anything else that is using it and try again."
      return
    }

    guard mic.start(format: format, feeding: request) else {
      tearDown()
      state = .unavailable
      note = "The microphone could not be opened."
      return
    }

    generation += 1
    let gen = generation
    mic.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
      // Not main-actor isolated. Everything that touches state hops first.
      let transcript = result?.bestTranscription.formattedString
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor [weak self] in
        guard let self, gen == self.generation else { return }
        self.handle(transcript: transcript, isFinal: isFinal, failed: failed)
      }
    }
    state = .listening
  }

  private func handle(transcript: String?, isFinal: Bool, failed: Bool) {
    // A task that ends while we are deliberately held or off is expected, not a
    // failure to report.
    guard state == .listening else { return }
    if failed {
      // A recognizer that stops mid-cook — a hardware route change, a
      // recognition hitting its own duration limit, a long silence — is normal.
      // Start a fresh one rather than leaving the user with a microphone button
      // that lies about being on. But a failure that arrives with nothing
      // recognised, several times running, is not a hiccup: restarting on that
      // as fast as the CPU allows would spin for the rest of the cook.
      consecutiveFailures += 1
      guard consecutiveFailures < Self.failuresBeforeGivingUp else {
        stop()
        state = .unavailable
        note = "Listening stopped. Tap the microphone to start it again."
        return
      }
      restart()
      return
    }
    consecutiveFailures = 0
    if let transcript { partial = transcript }
    guard isFinal, let transcript else { return }
    let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    partial = ""
    // The same final transcript can arrive twice; acting on it twice would skip
    // two steps for one "next".
    if !trimmed.isEmpty, trimmed != lastDelivered {
      lastDelivered = trimmed
      onPhrase?(trimmed)
    }
    // One request handles one utterance. Rebuild for the next thing said.
    restart()
  }

  private func restart() {
    guard state == .listening else { return }
    tearDown(releaseSession: false)
    begin()
  }

  private func tearDown(releaseSession: Bool = true) {
    mic.stop()
    if releaseSession { KitchenAudioSession.releaseRecording() }
  }

  deinit {
    mic.stop()
  }
}

/// The microphone, off the main actor.
///
/// `@unchecked Sendable` is honest here for the same reason it is on
/// `SpeechEngine`: the only cross-actor calls are `start`, `stop` and
/// cancelling the task, all of which AVFoundation and Speech serialise
/// themselves, and the tap block runs on an audio thread and touches nothing
/// but the recognition request it was handed.
private final class MicrophoneTap: @unchecked Sendable {
  private let engine = AVAudioEngine()
  /// Owned here rather than on the listener because the tap block has to append
  /// to it from an audio thread, and `SFSpeechAudioBufferRecognitionRequest` is
  /// not `Sendable` — so the closure may only capture it as a property of a
  /// type that has taken responsibility for the concurrency, which is what the
  /// `@unchecked` on this one means.
  private var request: SFSpeechAudioBufferRecognitionRequest?
  var task: SFSpeechRecognitionTask?

  func inputFormat() -> AVAudioFormat {
    engine.inputNode.outputFormat(forBus: 0)
  }

  /// Installs the tap and starts the engine. False if either failed.
  func start(format: AVAudioFormat, feeding request: SFSpeechAudioBufferRecognitionRequest) -> Bool
  {
    self.request = request
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      // Called on an audio thread. Appending is the only thing done here;
      // everything else waits for the recognizer's callback.
      self?.request?.append(buffer)
    }
    engine.prepare()
    do {
      try engine.start()
      return true
    } catch {
      stop()
      return false
    }
  }

  func stop() {
    // Order matters: the tap goes first, so no buffer can arrive for a request
    // that has already been told the audio ended.
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
    request?.endAudio()
    request = nil
    task?.cancel()
    task = nil
  }
}
