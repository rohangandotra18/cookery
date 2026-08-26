import CoreVideo
import Foundation

/// The blur gate, shared by every live scanning pipeline.
///
/// Blur costs twice over. A phone sweeping a shelf — or panning down a receipt
/// — spends many frames in motion, and OCR does not fail on a smeared label, it
/// returns *different* text, which is how a pantry ends up holding something
/// nobody owns. Skipping those frames saves the Vision pass and the bad read
/// together.
///
/// Lifted out of `ScanPipeline` unchanged so the shelf and receipt scanners
/// cannot drift apart: one measurement, one threshold, one skip cap.
enum ScanSharpness {
  /// How much fine detail a frame holds, as high-frequency energy over mean
  /// brightness so a dim shelf is not mistaken for a blurred one.
  ///
  /// Sparse on purpose: a few thousand byte loads off the luma plane, against
  /// a Vision pass that costs orders of magnitude more.
  static func measure(of pixel: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pixel, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
    let format = CVPixelBufferGetPixelFormatType(pixel)
    let isYUV =
      format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    // Only the biplanar formats expose a luma plane cheaply. On the BGRA
    // fallback, skip the estimate rather than pay to convert.
    guard isYUV, let base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0) else { return 0 }
    let width = CVPixelBufferGetWidthOfPlane(pixel, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixel, 0)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
    let gap = max(1, width / 160)
    guard width > 2 * gap, height > 2 else { return 0 }
    let rowStep = max(1, height / 48)

    var energy = 0.0
    var level = 0.0
    var count = 0
    for y in Swift.stride(from: 0, to: height, by: rowStep) {
      let row = base.advanced(by: y * stride)
      for x in Swift.stride(from: gap, to: width - gap, by: gap) {
        let left = Double(row.advanced(by: x - gap).load(as: UInt8.self))
        let here = Double(row.advanced(by: x).load(as: UInt8.self))
        let right = Double(row.advanced(by: x + gap).load(as: UInt8.self))
        energy += abs(2 * here - left - right)
        level += here
        count += 1
      }
    }
    guard count > 0, level > 0 else { return 0 }
    return energy / level
  }
}

/// Per-pipeline blur state: the sharpest frame seen lately, decayed, and how
/// many blurred frames have been skipped since the last one that was read.
///
/// A value type with the decision split out as a pure function, so the rule can
/// be unit-tested without a camera — the same shape as every other decision in
/// this codebase that only runs on device.
struct ScanSharpnessGate {
  /// Frames past this fraction of the recent best are read; blurrier ones are
  /// not.
  ///
  /// Deliberately permissive. Measured against progressively blurred frames,
  /// sharpness falls to roughly 0.3 of its clean value by one pixel of blur
  /// and to 0.05 under real motion blur, so 0.35 sits far below anything
  /// merely soft. Those numbers come from hard-edged test images and would be
  /// gentler on photographs, which is the direction that errs safely: read a
  /// so-so frame rather than skip a good one.
  static let sharpnessFloor = 0.35

  /// Never skip more than this many in a row. However badly the estimate
  /// misjudges a scene, the scanner keeps reading — at 30fps this floors it
  /// near 6fps, and the worst case is the behaviour before any of this.
  static let maxBlurSkips = 4

  private(set) var peak = 0.0
  private(set) var skips = 0

  /// Measures the frame and decides. Call once per frame, before Vision.
  mutating func tooBlurredToRead(_ pixel: CVPixelBuffer) -> Bool {
    tooBlurred(sharpness: ScanSharpness.measure(of: pixel))
  }

  /// The rule itself, against an already-measured sharpness.
  mutating func tooBlurred(sharpness: Double) -> Bool {
    // Decay the peak so moving to a different shelf, or a different light,
    // resets what counts as sharp instead of holding the scanner to a reading
    // it will never see again.
    peak = max(sharpness, peak * 0.97)
    // Nothing to compare against on the first frames, or on a scene with no
    // detail anywhere — a blank wall is not blurred, it is just blank.
    guard peak > 0.01 else { return false }
    guard sharpness < peak * Self.sharpnessFloor, skips < Self.maxBlurSkips else {
      skips = 0
      return false
    }
    skips += 1
    return true
  }
}

/// Whether the user needs telling to hold still, derived from the blur gate's
/// verdicts frame by frame.
///
/// A value type with the rule in one place, for the same reason
/// `ScanSharpnessGate` is one: what a user sees when every frame is being
/// skipped is the whole behaviour of a failing scan, and it has to be testable
/// without a camera.
struct ScanSteadinessHint {
  /// Skipped frames in a row before the user is told. One is a jostle; two is
  /// a phone in motion.
  static let warnAfter = 2

  /// Readable frames in a row before the warning is withdrawn.
  ///
  /// More than one, and that is the point. `ScanSharpnessGate` never skips more
  /// than `maxBlurSkips` in a row, so a phone in continuous motion still forces
  /// one frame in five through the gate. Clearing on that frame would flash the
  /// warning on and off around six times a second — the user gets a strobe
  /// instead of a sentence — so it only goes when the frames are genuinely
  /// readable again.
  static let clearAfter = 3

  private(set) var holdSteady = false
  private var blurred = 0
  private var readable = 0

  mutating func note(blurred frameWasBlurred: Bool) {
    guard !frameWasBlurred else {
      readable = 0
      blurred += 1
      if blurred >= Self.warnAfter { holdSteady = true }
      return
    }
    blurred = 0
    readable += 1
    if readable >= Self.clearAfter { holdSteady = false }
  }
}
