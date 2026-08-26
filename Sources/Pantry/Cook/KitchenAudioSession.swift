import AVFoundation

/// The one place the cook screen touches `AVAudioSession`.
///
/// It exists because two things now want the audio hardware at once. The coach
/// speaks, and — once the user turns the microphone on — the coach also
/// listens, and those need *different* categories: `.playback` cannot record,
/// and a recording category applied while nothing is recording needlessly puts
/// the phone into a mode where the ring/silent switch and route selection
/// behave differently.
///
/// Two owners each setting the category on their own schedule is a race with a
/// silent loser: whichever called last wins, and the other one goes quiet with
/// no error. So neither of them calls `setCategory` — they state what they
/// need, and this recomputes one category from both answers.
///
/// Everything here is best-effort. A cook whose hands are covered in flour must
/// never meet a crash or a hang because the phone could not configure audio, so
/// every failure path is a silent no-op and the feature simply does not happen.
@MainActor
enum KitchenAudioSession {
  private static var wantsPlayback = false
  private static var wantsRecording = false
  private static var isActive = false

  /// Whether the coach is currently allowed to record. False when the user has
  /// not turned the microphone on, or when permission was refused.
  static var isRecordingConfigured: Bool { wantsRecording && isActive }

  static func requirePlayback() {
    wantsPlayback = true
    apply()
  }

  static func requireRecording() {
    wantsRecording = true
    apply()
  }

  static func releasePlayback() {
    wantsPlayback = false
    apply()
  }

  static func releaseRecording() {
    wantsRecording = false
    apply()
  }

  /// Recomputes the category from what is wanted, and activates or hands back
  /// the session accordingly.
  ///
  /// Re-applied rather than latched on first use, and that is what survives an
  /// interruption. A phone call, Siri, or another app's alarm deactivates the
  /// shared session; nothing tells us, and `setCategory`/`setActive` are cheap
  /// idempotent calls. A "configured once" flag meant that after any of those
  /// the coach went silent for the rest of the cook, with no error and nothing
  /// to notice.
  private static func apply() {
    let session = AVAudioSession.sharedInstance()
    guard wantsPlayback || wantsRecording else {
      guard isActive else { return }
      isActive = false
      // Handing the session back is what un-ducks the music. Failing to is not
      // worth surfacing; the system reclaims it when the app goes away.
      try? session.setActive(false, options: [.notifyOthersOnDeactivation])
      return
    }
    do {
      if wantsRecording {
        // `.defaultToSpeaker` matters here specifically: a recording category
        // routes playback to the receiver by default, so without it the coach's
        // voice comes out of the earpiece — inaudible to somebody standing at a
        // hob two feet away, which is the entire audience for this feature.
        try session.setCategory(
          .playAndRecord, mode: .spokenAudio,
          options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
      } else {
        // Ducking rather than interrupting is the point: people cook to music,
        // and an app that kills the album to say "stir occasionally" gets its
        // speak toggle turned off forever.
        //
        // The tradeoff, stated plainly: `.playback` ignores the ring/silent
        // switch, so this is only ever reached after the user has turned speech
        // on themselves.
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
      }
      try session.setActive(true)
      isActive = true
    } catch {
      // No audio session — speech will not be heard and the microphone will not
      // open. Nothing else in the cook depends on either, so carry on.
      isActive = false
    }
  }
}
