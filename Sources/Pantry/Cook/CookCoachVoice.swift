import AVFoundation
import Foundation
import Observation

/// Says the coach's lines out loud.
///
/// "Talk you through cooking", literally. Everything about this class is
/// defensive: audio is the one subsystem in this app that can be unavailable
/// for reasons that have nothing to do with the app (a call, a route change, an
/// audio session another app grabbed), and a cook whose hands are covered in
/// flour must never meet a crash or a hang because the phone could not speak.
/// Every failure path here is a silent no-op.
@MainActor
@Observable
final class CookCoachVoice {

  /// Whether the user wants to be spoken to at all. Off by default — an app
  /// that starts talking unprompted is a bad houseguest.
  var isEnabled = false {
    didSet { if !isEnabled { stop() } }
  }

  /// Driven entirely by the synthesizer's delegate. Never set optimistically:
  /// a synthesizer that declines an utterance — no voice asset for the
  /// language, speech service unavailable — reports neither `didStart` nor
  /// `didFinish`, and an optimistic `true` would latch until the next `stop()`.
  private(set) var isSpeaking = false {
    didSet {
      guard isSpeaking != oldValue else { return }
      onSpeakingChanged?(isSpeaking)
    }
  }

  /// Told whenever speech starts or stops.
  ///
  /// The listener uses it to shut the microphone while the coach talks. Without
  /// it the recognizer transcribes the synthesizer, and a step that reads
  /// "next, add the onions" advances itself.
  var onSpeakingChanged: ((Bool) -> Void)?

  private let engine = SpeechEngine()
  /// True while we hold an active audio session that has to be handed back.
  private var sessionActive = false
  /// The utterance the coach is currently saying. Identity rather than a count
  /// because the delegate callbacks arrive across an actor hop: interrupting
  /// one line to start the next produces a `didCancel` for the old one that can
  /// land *after* the new one has started, and only the current utterance is
  /// allowed to decide that there is nothing left to say.
  private var currentUtterance: ObjectIdentifier?

  init() {
    engine.onChange = { [weak self] utterance, speaking in
      Task { @MainActor in self?.speechChanged(utterance, speaking) }
    }
  }

  // MARK: - Speaking

  /// Speaks `text`, cutting off whatever was being said.
  ///
  /// Interrupting is right here: the lines are a step description and an
  /// answer to a question, and a cook who taps "next" wants the next step now,
  /// not after the previous one finishes.
  func speak(_ text: String) {
    guard isEnabled else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    activateSession()
    let utterance = AVSpeechUtterance(string: trimmed)
    // Claimed before the interrupting `stop()`, so the cancellation of the
    // previous line cannot be mistaken for this one ending and un-duck the
    // music a tenth of a second before it starts.
    let claim = ObjectIdentifier(utterance)
    currentUtterance = claim
    engine.stop()
    // Left nil deliberately. AVFoundation then uses the voice the user chose
    // in Settings → Accessibility → Spoken Content, including a downloaded
    // enhanced or personal voice. Naming one here meant passing
    // `Locale.current.identifier` — an ICU identifier like "en_US" — where
    // `AVSpeechSynthesisVoice(language:)` wants a BCP-47 tag, so it returned
    // nil every time and everyone got the hard-coded en-US default.
    // Slightly under the default rate: kitchen instructions read too fast are
    // worse than useless, because the listener has to ask again.
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.94
    utterance.postUtteranceDelay = 0.1
    engine.speak(utterance)
    // A declined utterance reports nothing at all (see `isSpeaking`), and the
    // session activated above would otherwise stay held — the user's music
    // ducked for the rest of the cook over a line that was never said. Silence
    // this long after the hand-over means it is not coming.
    Task { [weak self] in
      try? await Task.sleep(for: Self.startGracePeriod)
      self?.reclaimIfNeverStarted(claim)
    }
  }

  /// How long a handed-over utterance gets to report `didStart` before it is
  /// written off as declined.
  private static let startGracePeriod: Duration = .seconds(3)

  private func reclaimIfNeverStarted(_ claim: ObjectIdentifier) {
    guard currentUtterance == claim, !isSpeaking else { return }
    stop()
  }

  func stop() {
    currentUtterance = nil
    engine.stop()
    isSpeaking = false
    deactivateSession()
  }

  private func speechChanged(_ utterance: ObjectIdentifier, _ speaking: Bool) {
    guard utterance == currentUtterance else { return }
    if speaking {
      isSpeaking = true
      return
    }
    currentUtterance = nil
    isSpeaking = false
    // Nothing left to say: hand the session back so the album goes back up to
    // full volume between steps instead of staying ducked for the whole cook.
    deactivateSession()
  }

  // MARK: - Audio session

  /// Delegated to `KitchenAudioSession`.
  ///
  /// This class used to own `setCategory` itself. It cannot any more: the
  /// microphone wants a recording category and speech wants a playback one, and
  /// two owners setting the category on their own schedule is a race whose
  /// loser goes silent with no error. See that type for the rest.
  private func activateSession() {
    guard !sessionActive else { return }
    sessionActive = true
    KitchenAudioSession.requirePlayback()
  }

  private func deactivateSession() {
    guard sessionActive else { return }
    sessionActive = false
    KitchenAudioSession.releasePlayback()
  }

  deinit {
    // Last-ditch guarantee that the phone stops talking when the screen goes
    // away, even if a view forgot to call `stop()`. It has to go through
    // `engine` rather than touching `AVSpeechSynthesizer` directly, because a
    // nonisolated `deinit` may not reach a non-`Sendable` stored property.
    engine.stop()
  }
}

/// The synthesizer and its delegate, off the main actor.
///
/// Two jobs in one small object. `AVSpeechSynthesizerDelegate` callbacks are
/// not main-actor isolated, so `CookCoachVoice` cannot be the delegate without
/// marking every method `nonisolated` and hopping anyway. And a `@MainActor`
/// class cannot touch a non-`Sendable` stored property from `deinit`, so the
/// synthesizer has to live behind something the compiler will let `deinit`
/// reach. `@unchecked Sendable` is honest here: the only cross-actor calls are
/// `speak` and `stopSpeaking`, both of which AVFoundation serialises itself.
private final class SpeechEngine: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
  private let synthesizer = AVSpeechSynthesizer()
  /// `(which utterance, is it speaking)`. Passed as an `ObjectIdentifier`
  /// rather than the utterance itself so nothing non-`Sendable` crosses the hop
  /// to the main actor.
  var onChange: (@Sendable (ObjectIdentifier, Bool) -> Void)?

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  func speak(_ utterance: AVSpeechUtterance) {
    synthesizer.speak(utterance)
  }

  func stop() {
    if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    onChange?(ObjectIdentifier(utterance), true)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    onChange?(ObjectIdentifier(utterance), false)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    onChange?(ObjectIdentifier(utterance), false)
  }
}
