import CoreGraphics
import CoreVideo
import Foundation
import Observation
import Vision

/// What a finished receipt scan hands back: every line the ledger trusted, in
/// printed order, and the till time if one could be read.
struct ReceiptScanResult: Sendable {
  var lines: [String]
  var purchasedAt: Date?
  /// Whether the till actually printed a clock time, or `purchasedAt`'s hour is
  /// the parser's neutral midday fallback.
  var purchaseHasTime = false
  var coverage: Double

  var isEmpty: Bool { lines.isEmpty }
}

/// One text region in the current frame, and whether the ledger already holds
/// it. Drives the live overlay: red dashed for "seen, not trusted yet", green
/// for "already captured".
struct ReceiptLiveLine: Equatable, Sendable {
  var box: CGRect
  var captured: Bool
}

/// The receipt's own outline, Vision-normalized. Drawn so the user can see the
/// app has found the paper rather than the countertop.
struct ReceiptQuad: Equatable, Sendable {
  var topLeft: CGPoint
  var topRight: CGPoint
  var bottomRight: CGPoint
  var bottomLeft: CGPoint
}

/// One publish from the receipt pipeline. Small and `Sendable` for the same
/// reason `ScanUpdate` is: it is the only thing that crosses onto the main
/// thread while the camera runs.
struct ReceiptUpdate: Sendable {
  var live: [ReceiptLiveLine]
  var captured: [ReceiptLineLedger.Captured]
  var quad: ReceiptQuad?
  var coverage: Double
  var purchasedAt: Date?
  var purchaseHasTime: Bool
  var status: String
  var holdSteady: Bool
  var imageSize: CGSize
}

/// Main-thread face of the receipt scanner. Holds no scanning logic — every
/// frame is read and reconciled on the capture queue, so tapping Done or Cancel
/// never waits on Vision.
@MainActor
@Observable
final class ReceiptScanEngine {
  private(set) var live: [ReceiptLiveLine] = []
  private(set) var captured: [ReceiptLineLedger.Captured] = []
  private(set) var quad: ReceiptQuad?
  private(set) var coverage = 0.0
  private(set) var purchasedAt: Date?
  private(set) var purchaseHasTime = false
  private(set) var status = ReceiptPipeline.idleStatus
  private(set) var holdSteady = false
  private(set) var imageSize = CGSize(width: 720, height: 1280)

  let pipeline = ReceiptPipeline()

  init() {
    pipeline.setSink { [weak self] update in
      MainActor.assumeIsolated {
        self?.apply(update)
      }
    }
  }

  var capturedCount: Int { captured.count }

  /// The rotation AVFoundation says a frame needs to look upright. Pushed in by
  /// the camera controller whenever the device turns.
  func setVideoRotationAngle(_ angle: CGFloat) {
    pipeline.setOrientation(ScanGeometry.visionOrientation(videoRotationAngle: angle))
  }

  /// Stops publishing and returns the pipeline's own ledger, not the last state
  /// that made it to the main thread — a line captured on the final frame would
  /// otherwise be dropped by the tap that ends the scan.
  func finish() -> ReceiptScanResult {
    pipeline.setSink(nil)
    let result = pipeline.snapshot()
    purchasedAt = result.purchasedAt
    purchaseHasTime = result.purchaseHasTime
    return result
  }

  func stop() {
    pipeline.setSink(nil)
  }

  private func apply(_ update: ReceiptUpdate) {
    if live != update.live { live = update.live }
    if captured != update.captured { captured = update.captured }
    if quad != update.quad { quad = update.quad }
    if coverage != update.coverage { coverage = update.coverage }
    if purchasedAt != update.purchasedAt { purchasedAt = update.purchasedAt }
    if purchaseHasTime != update.purchaseHasTime { purchaseHasTime = update.purchaseHasTime }
    if status != update.status { status = update.status }
    if holdSteady != update.holdSteady { holdSteady = update.holdSteady }
    if imageSize != update.imageSize { imageSize = update.imageSize }
  }
}

/// Everything expensive. Confined to the capture queue: `process` is only ever
/// called from the video-data delegate, and nothing else touches its state.
final class ReceiptPipeline: @unchecked Sendable {
  static let idleStatus = "Point at the receipt and pan down"
  static let holdSteadyStatus = "Hold steady — the frame is too blurred to read"

  private let queue = DispatchQueue(label: "pantry.receipt.frames", qos: .userInitiated)
  private let sinkLock = NSLock()
  private var sink: ((ReceiptUpdate) -> Void)?
  private var deliveryInFlight = false

  // MARK: capture-queue state

  private var ledger = ReceiptLineLedger()
  /// Frames that actually reached Vision. The recognition cadences count off
  /// this rather than off every buffer the camera hands over: a frame the blur
  /// gate throws away never reads anything, and letting it consume an accurate
  /// slot means that during a pan — when the gate is skipping four frames in
  /// five and new lines are entering the frame — most accurate passes land on
  /// nothing at all.
  private var readTick = 0
  private var orientation: CGImagePropertyOrientation = .right
  private var imageSize = CGSize(width: 720, height: 1280)
  private var live: [ReceiptLiveLine] = []
  private var quad: ReceiptQuad?
  private var purchasedAt: Date?
  private var purchaseHasTime = false
  private var status = idleStatus
  private var steadiness = ScanSteadinessHint()
  private var blurGate = ScanSharpnessGate()

  /// The camera delivers sample buffers straight onto this queue, so every
  /// frame is already serialized against the pipeline's state.
  var frameQueue: DispatchQueue { queue }

  func setSink(_ sink: ((ReceiptUpdate) -> Void)?) {
    sinkLock.lock()
    self.sink = sink
    sinkLock.unlock()
  }

  /// Blocks until the frame in flight finishes, which is the point: it is the
  /// only way to be sure a line captured a moment ago is not still in transit.
  func snapshot() -> ReceiptScanResult {
    queue.sync {
      ReceiptScanResult(
        lines: ledger.capturedTexts,
        purchasedAt: purchasedAt,
        purchaseHasTime: purchaseHasTime,
        coverage: ledger.coverage)
    }
  }

  func setOrientation(_ orientation: CGImagePropertyOrientation) {
    queue.async { self.orientation = orientation }
  }

  // MARK: - Frame entry point

  /// Called on the capture queue. `alwaysDiscardsLateVideoFrames` provides the
  /// backpressure: while this runs, incoming frames are dropped rather than
  /// queued, so the scanner can never fall behind and stall.
  func process(_ pixel: CVPixelBuffer) {
    let blurred = blurGate.tooBlurredToRead(pixel)
    steadiness.note(blurred: blurred)
    guard !blurred else {
      // Overlays stay where they are; this frame just is not worth reading. The
      // status is recomputed here and not only on the readable path: this is
      // the only path a user whose every frame is being skipped ever takes, so
      // leaving it out means the one sentence that explains why nothing is
      // happening is never the sentence on screen.
      status = currentStatus()
      publish()
      return
    }
    readTick += 1

    // A receipt is not a shelf, and the recognition budget is different.
    //
    // Shelf labels are large print on a handful of packages, so one `.fast`
    // pass per frame reads everything worth reading. A receipt is forty lines
    // of dot-matrix print at 6pt: `.fast` gets the *positions* right — which is
    // all the live overlay needs — but garbles the characters, and garbled
    // characters become pantry rows nobody bought. So `.fast` runs every frame
    // purely to draw boxes, and `.accurate` (language correction on, grocery
    // words as hints) runs on a throttled cadence to produce the text that is
    // actually captured. Accurate is several times the cost of fast, hence the
    // cadence; the two-frame agreement window in the ledger means a line still
    // needs two accurate passes, not two frames, to be trusted.
    let fast = Self.recognize(pixel, orientation: orientation, accurate: false)
    let size = ScanGeometry.orientedSize(of: pixel, orientation: orientation)
    if size.width > 1 { imageSize = size }

    if readTick % Self.accurateEveryNFrames == 0 {
      let accurate = Self.recognize(pixel, orientation: orientation, accurate: true)
      let promoted = ledger.observe(accurate, at: readTick)
      if !promoted.isEmpty { refreshPurchaseDate() }
    }

    if readTick % Self.documentEveryNFrames == 0 {
      // Nil is a real answer here: the request is unavailable on some devices
      // and finds nothing on a receipt lying on a patterned surface. The rest
      // of the scan works without it, so the outline simply stops being drawn.
      quad = Self.detectDocument(pixel, orientation: orientation)
    }

    live = fast.map { ReceiptLiveLine(box: $0.box, captured: ledger.holds($0.text)) }
    status = currentStatus()
    publish()
  }

  /// Only every Nth *readable* frame runs `.accurate`. On a steady phone at
  /// 30fps that is roughly five accurate passes a second — fast enough that a
  /// pan cannot outrun the ledger's two-frame agreement window, slow enough to
  /// leave the capture queue time to keep the preview live.
  ///
  /// Counted off readable frames rather than delivered ones because the blur
  /// gate skips up to four in five while the phone is moving, which is exactly
  /// when new lines are entering the frame. Keying the cadence to every buffer
  /// let those skipped frames spend the accurate slots without reading
  /// anything, dropping the real rate to about one pass a second — at which
  /// point most lines scroll past having been seen once, and a line seen once
  /// is never captured.
  private static let accurateEveryNFrames = 6

  /// Document segmentation is a segmentation model, not a rectangle detector,
  /// and costs about what an accurate OCR pass does. The paper does not move
  /// fast enough to need it more often than this.
  private static let documentEveryNFrames = 15

  private func currentStatus() -> String {
    Self.status(
      holdSteady: steadiness.holdSteady,
      captured: ledger.captured.count,
      purchasedAt: purchasedAt,
      purchaseHasTime: purchaseHasTime
    )
  }

  /// What the top bar says, as a pure function of what the scan knows — so the
  /// sentence a user actually reads can be checked without a camera.
  static func status(
    holdSteady: Bool, captured: Int, purchasedAt: Date?, purchaseHasTime: Bool
  ) -> String {
    if holdSteady { return holdSteadyStatus }
    if captured == 0 { return idleStatus }
    if let purchasedAt {
      return "\(captured) lines · bought \(stamp(purchasedAt, hasTime: purchaseHasTime))"
    }
    return captured == 1 ? "1 line captured" : "\(captured) lines captured"
  }

  /// The purchase moment as the user should read it.
  ///
  /// Without a clock time on the paper the parser lands the date at midday, and
  /// printing that hour would show the user a time that appears nowhere on
  /// their receipt with the same confidence as a real till stamp. So the hour
  /// is only ever shown when it was actually read.
  static func stamp(_ date: Date, hasTime: Bool) -> String {
    let day = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
    return date.formatted(hasTime ? day.hour().minute() : day)
  }

  /// Re-reads the date off everything captured so far.
  ///
  /// Whole-ledger rather than incremental on purpose: the parser prefers the
  /// latest plausible instant across the *whole* receipt, and a till that
  /// prints the date on one line and the time on the next only resolves when
  /// both lines are present. Only runs when a line was actually promoted, which
  /// after the first second or two is rare.
  private func refreshPurchaseDate() {
    let instant = ReceiptDateParser.purchaseInstant(in: ledger.capturedTexts)
    purchasedAt = instant?.date
    purchaseHasTime = instant?.hasTime ?? false
  }

  // MARK: - Vision

  private static func recognize(
    _ pixel: CVPixelBuffer, orientation: CGImagePropertyOrientation, accurate: Bool
  ) -> [ReceiptLineLedger.Observation] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = accurate ? .accurate : .fast
    // Language correction earns its cost only on the accurate pass, where the
    // text is actually kept. On the fast pass it would spend time improving
    // strings that are thrown away after the box is drawn.
    request.usesLanguageCorrection = accurate
    request.recognitionLanguages = OnDeviceLexicon.recognitionLanguages
    request.customWords = OnDeviceLexicon.ocrHints
    // Receipt print is small. The shelf scanner's 2% floor would drop most of
    // a receipt held at arm's length.
    request.minimumTextHeight = 0.008

    let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: orientation, options: [:])
    try? handler.perform([request])

    return (request.results ?? []).compactMap { observation in
      let options = observation.topCandidates(accurate ? 3 : 1)
        .map { ($0.string, Double($0.confidence)) }
      guard !options.isEmpty else { return nil }
      // Not `pickBestOCR` directly: it refuses text that does not look like a
      // product, and on a receipt that is exactly the date line and the totals
      // block, both of which this pipeline needs. The ledger's wrapper falls
      // back to plain best-confidence.
      let best = ReceiptLineLedger.bestText(of: options)
      guard !best.text.isEmpty else { return nil }
      return ReceiptLineLedger.Observation(
        text: best.text, confidence: best.confidence, box: observation.boundingBox)
    }
  }

  private static func detectDocument(
    _ pixel: CVPixelBuffer, orientation: CGImagePropertyOrientation
  ) -> ReceiptQuad? {
    let request = VNDetectDocumentSegmentationRequest()
    let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: orientation, options: [:])
    do {
      try handler.perform([request])
    } catch {
      // Unsupported hardware, or a request this OS build does not run. The
      // outline is decoration; everything else carries on.
      return nil
    }
    guard let observation = (request.results ?? []).first, observation.confidence > 0.5 else {
      return nil
    }
    return ReceiptQuad(
      topLeft: observation.topLeft,
      topRight: observation.topRight,
      bottomRight: observation.bottomRight,
      bottomLeft: observation.bottomLeft
    )
  }

  // MARK: - Publishing

  private func publish(force: Bool = false) {
    sinkLock.lock()
    let sink = self.sink
    // Never let deliveries stack up behind a busy main thread; the next frame
    // carries the same state anyway.
    let busy = deliveryInFlight
    if sink != nil, !busy || force { deliveryInFlight = true }
    sinkLock.unlock()
    guard let sink, !busy || force else { return }

    let update = ReceiptUpdate(
      live: live,
      captured: ledger.captured,
      quad: quad,
      coverage: ledger.coverage,
      purchasedAt: purchasedAt,
      purchaseHasTime: purchaseHasTime,
      status: status,
      holdSteady: steadiness.holdSteady,
      imageSize: imageSize
    )
    DispatchQueue.main.async { [weak self] in
      sink(update)
      guard let self else { return }
      self.sinkLock.lock()
      self.deliveryInFlight = false
      self.sinkLock.unlock()
    }
  }
}
