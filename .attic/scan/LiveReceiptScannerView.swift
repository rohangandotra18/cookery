@preconcurrency import AVFoundation
import CoreVideo
import SwiftUI
import UIKit

/// Live receipt capture. One video mode: the user points at the receipt and
/// pans down it, and the screen says continuously what has been read.
///
/// Composed exactly like `LiveShelfScannerView` — camera preview, `Canvas`
/// overlays, top and bottom bars — because they are the same interaction and
/// should not feel like two different apps.
struct LiveReceiptScannerView: View {
  var onFinish: (ReceiptScanResult) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var engine = ReceiptScanEngine()
  @State private var accessDenied = false

  var body: some View {
    ZStack {
      ReceiptCameraPreview(engine: engine) { accessDenied = true }
        .ignoresSafeArea()
      ReceiptVignette()
        .ignoresSafeArea()
        .allowsHitTesting(false)

      // Three canvases rather than a ForEach of views, for the same reason the
      // shelf scanner uses two: each layer redraws on its own cadence and none
      // of them touch SwiftUI's view diffing.
      ReceiptTrailLayer(captured: engine.captured, imageSize: engine.imageSize)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      ReceiptQuadLayer(quad: engine.quad, imageSize: engine.imageSize)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      ReceiptLiveLayer(live: engine.live, imageSize: engine.imageSize)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)

      VStack(spacing: 0) {
        ReceiptTopBar(
          coverage: engine.coverage,
          capturedCount: engine.capturedCount,
          status: engine.status,
          holdSteady: engine.holdSteady,
          purchasedAt: engine.purchasedAt,
          purchaseHasTime: engine.purchaseHasTime,
          onCancel: cancel
        )
        Spacer()
        ReceiptBottomBar(capturedCount: engine.capturedCount, onDone: finish)
      }

      if accessDenied {
        ScanAccessDeniedCard(
          message:
            "Pantry needs the camera to read a receipt. You can turn it on in Settings, or add the items by hand.",
          onCancel: cancel,
          onSettings: openSettings
        )
      }
    }
    .background(.black)
    .statusBarHidden(true)
    // The same feedback the shelf scan uses, on the same trigger shape: one tap
    // per line that crosses from "seen" to "captured".
    .sensoryFeedback(.impact(weight: .light), trigger: engine.capturedCount)
  }

  private func cancel() {
    engine.stop()
    dismiss()
  }

  private func finish() {
    onFinish(engine.finish())
    dismiss()
  }

  private func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    openURL(url)
  }
}

// MARK: - Overlays

/// Everything captured so far, pinned where it was read.
///
/// Pinned, not tracked: a line that has been trusted must not re-animate when
/// the user sweeps back up over it, and the shelf scanner pins its marks for
/// the same reason. The trail is deliberately quiet — the live layer above it
/// carries the bright colour — so a receipt with forty captured lines does not
/// turn the screen solid green.
private struct ReceiptTrailLayer: View {
  let captured: [ReceiptLineLedger.Captured]
  let imageSize: CGSize

  /// Only the most recent marks are drawn. Beyond this they are behind the
  /// user's hand anyway, and the count in the top bar is the real record.
  private static let visibleCount = 40

  var body: some View {
    Canvas(opaque: false, rendersAsynchronously: true) { context, size in
      for line in captured.suffix(Self.visibleCount) {
        let rect = ScanGeometry.viewRect(
          visionBox: line.box, viewSize: size, orientedImageSize: imageSize)
        guard rect.width > 4, rect.height > 3 else { continue }
        let shape = Path(roundedRect: rect.insetBy(dx: -3, dy: -2), cornerRadius: 4)
        context.fill(shape, with: .color(Theme.sage.opacity(0.18)))
      }
    }
  }
}

/// What the camera can see right now: dashed red for a line that has been seen
/// but not yet agreed on, solid green for one the ledger already holds.
private struct ReceiptLiveLayer: View {
  let live: [ReceiptLiveLine]
  let imageSize: CGSize

  var body: some View {
    Canvas(opaque: false, rendersAsynchronously: true) { context, size in
      let dashes = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [5, 3])
      for line in live {
        let rect = ScanGeometry.viewRect(
          visionBox: line.box, viewSize: size, orientedImageSize: imageSize)
        guard rect.width > 4, rect.height > 3 else { continue }
        let shape = Path(roundedRect: rect.insetBy(dx: -3, dy: -2), cornerRadius: 4)
        if line.captured {
          context.fill(shape, with: .color(Theme.sage.opacity(0.42)))
          context.stroke(shape, with: .color(Theme.sage), lineWidth: 2)
        } else {
          context.fill(shape, with: .color(Theme.scanMiss.opacity(0.12)))
          context.stroke(shape, with: .color(Theme.scanMiss.opacity(0.85)), style: dashes)
        }
      }
    }
  }
}

/// The receipt's own outline. Proof to the user that the app has found the
/// paper rather than the worktop it is lying on.
private struct ReceiptQuadLayer: View {
  let quad: ReceiptQuad?
  let imageSize: CGSize

  var body: some View {
    Canvas(opaque: false, rendersAsynchronously: true) { context, size in
      guard let quad else { return }
      let corners = [quad.topLeft, quad.topRight, quad.bottomRight, quad.bottomLeft]
        .map { point(from: $0, viewSize: size) }
      var path = Path()
      path.move(to: corners[0])
      for corner in corners.dropFirst() { path.addLine(to: corner) }
      path.closeSubpath()
      context.stroke(
        path,
        with: .color(Theme.cream.opacity(0.9)),
        style: StrokeStyle(lineWidth: 2, lineJoin: .round, dash: [10, 6])
      )
    }
  }

  /// Vision points are normalized with the origin bottom-left; `viewRect` does
  /// the flip and the aspect-fill correction, so a zero-sized box at the point
  /// is the cheapest correct way to map one.
  private func point(from vision: CGPoint, viewSize: CGSize) -> CGPoint {
    let rect = ScanGeometry.viewRect(
      visionBox: CGRect(x: vision.x, y: vision.y, width: 0, height: 0),
      viewSize: viewSize,
      orientedImageSize: imageSize
    )
    return CGPoint(x: rect.minX, y: rect.minY)
  }
}

private struct ReceiptVignette: View {
  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(
        colors: [Color.black.opacity(0.6), Color.black.opacity(0)],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 170)
      Spacer()
      LinearGradient(
        colors: [Color.black.opacity(0), Color.black.opacity(0.62)],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 180)
    }
  }
}

// MARK: - Chrome

private struct ReceiptTopBar: View {
  var coverage: Double
  var capturedCount: Int
  var status: String
  var holdSteady: Bool
  var purchasedAt: Date?
  var purchaseHasTime: Bool
  var onCancel: () -> Void

  var body: some View {
    VStack(spacing: 10) {
      HStack(spacing: 12) {
        Button("Cancel", action: onCancel)
          .font(.body.bold())
          .foregroundStyle(.white)
          .frame(minHeight: 44)
        Spacer()
        Text(capturedCount, format: .number)
          .font(.caption.bold().monospacedDigit())
          .foregroundStyle(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(capturedCount == 0 ? Theme.ink.opacity(0.7) : Theme.sage, in: Capsule())
          .accessibilityLabel("\(capturedCount) lines captured")
      }
      CoverageBar(coverage: coverage)
      if let purchasedAt {
        Label(
          ReceiptPipeline.stamp(purchasedAt, hasTime: purchaseHasTime),
          systemImage: "calendar.badge.clock"
        )
          .font(.caption.bold())
          .foregroundStyle(Theme.ink)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(Theme.cream, in: Capsule())
          .accessibilityLabel(
            "Bought \(ReceiptPipeline.stamp(purchasedAt, hasTime: purchaseHasTime))")
          .transition(.opacity)
      }
      Text(status)
        .font(.footnote.bold())
        .foregroundStyle(holdSteady ? Theme.scanMiss : .white)
        .multilineTextAlignment(.center)
        .lineLimit(2)
        .frame(maxWidth: .infinity)
    }
    .padding(.horizontal, 20)
    .padding(.top, 12)
    .padding(.bottom, 8)
    .animation(.easeOut(duration: 0.2), value: purchasedAt)
  }
}

/// How much receipt has passed the camera, against a receipt-sized sweep.
/// Fills as the user pans, which is the only continuous signal that the sweep
/// is working — it is driven by how far the paper has travelled through the
/// frame, not by how much of the frame holds text.
private struct CoverageBar: View {
  var coverage: Double

  var body: some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule()
          .fill(Color.white.opacity(0.22))
        Capsule()
          .fill(Theme.sage)
          .frame(width: max(0, min(1, coverage)) * proxy.size.width)
      }
    }
    .frame(height: 6)
    .animation(.easeOut(duration: 0.25), value: coverage)
    .accessibilityElement()
    .accessibilityLabel("Receipt swept")
    .accessibilityValue("\(Int((max(0, min(1, coverage)) * 100).rounded())) percent")
  }
}

private struct ReceiptBottomBar: View {
  var capturedCount: Int
  var onDone: () -> Void

  private var hint: String {
    capturedCount == 0
      ? "Nothing captured yet. Hold the camera over the receipt and pan slowly down it."
      : "Green means the line is captured. Pan to the bottom, then tap Done."
  }

  var body: some View {
    VStack(spacing: 12) {
      Text(hint)
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.8))
        .multilineTextAlignment(.center)
      Button("Done", action: onDone)
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(Theme.ink)
        .background(
          capturedCount == 0 ? Theme.sage.opacity(0.35) : Theme.sage,
          in: RoundedRectangle(cornerRadius: 16)
        )
        .disabled(capturedCount == 0)
        .accessibilityInputLabels(["Done"])
        .accessibilityLabel(
          capturedCount == 0
            ? "Done, unavailable until a line is captured"
            : "Done, \(capturedCount) lines"
        )
        .accessibilityHint(capturedCount == 0 ? hint : "")
    }
    .padding(.horizontal, 20)
    .padding(.bottom, 20)
  }
}

/// Camera permission was refused. Without this the screen is simply black and
/// the user has no idea why nothing is happening. Shared by the receipt, shelf
/// and barcode scanners — they are the same dead end and should offer the same
/// way out.
struct ScanAccessDeniedCard: View {
  var message: String
  var onCancel: () -> Void
  var onSettings: () -> Void

  var body: some View {
    ZStack {
      Color.black.opacity(0.82).ignoresSafeArea()
      VStack(spacing: 14) {
        Image(systemName: "camera.fill")
          .font(.largeTitle)
          .foregroundStyle(Theme.terracotta)
        Text("Camera access is off")
          .font(Theme.serif(20, weight: .semibold, relativeTo: .title3))
          .foregroundStyle(Theme.ink)
        Text(message)
          .font(.footnote)
          .foregroundStyle(Theme.ink.opacity(0.7))
          .multilineTextAlignment(.center)
        Button("Open Settings", action: onSettings)
          .buttonStyle(.pantryPrimary)
        Button("Not now", action: onCancel)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.6))
      }
      .padding(24)
      .frame(maxWidth: 320)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
      .padding(24)
    }
  }
}

// MARK: - Camera

/// A second camera controller rather than a shared one.
///
/// `ScanCameraController` is typed to `LiveScanEngine` and configured for a
/// shelf: 720p, near focus, torch. A receipt wants more pixels and no torch
/// glare on glossy thermal paper, and forcing both behaviours through one
/// controller would leave a knot of flags in the middle of the shelf scanner's
/// hot path. The session plumbing below is deliberately the same shape.
struct ReceiptCameraPreview: UIViewControllerRepresentable {
  var engine: ReceiptScanEngine
  var onAccessDenied: () -> Void

  func makeUIViewController(context: Context) -> ReceiptCameraController {
    let controller = ReceiptCameraController()
    controller.onAccessDenied = onAccessDenied
    controller.attach(engine)
    return controller
  }

  func updateUIViewController(_ uiViewController: ReceiptCameraController, context: Context) {
    uiViewController.onAccessDenied = onAccessDenied
    uiViewController.attach(engine)
  }

  static func dismantleUIViewController(
    _ uiViewController: ReceiptCameraController, coordinator: Coordinator
  ) {
    uiViewController.stop()
  }
}

final class ReceiptCameraController: UIViewController {
  private let session = AVCaptureSession()
  private let output = AVCaptureVideoDataOutput()
  private var preview: AVCaptureVideoPreviewLayer?
  private let sink = ReceiptFrameSink()
  private var camera: AVCaptureDevice?
  private var engine: ReceiptScanEngine?
  private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
  private var rotationObservation: NSKeyValueObservation?
  private var configured = false
  private var activeObserver: NSObjectProtocol?
  /// What the camera was set to before this scanner touched it. The device is
  /// a process-wide singleton shared with the shelf and barcode scanners, and
  /// its configuration outlives the session that set it.
  private var priorExposureBias: Float?
  private var priorFocusRestriction: AVCaptureDevice.AutoFocusRangeRestriction?
  var onAccessDenied: (() -> Void)?

  /// Every mutation of the capture session — start, stop, configuration, and
  /// the output's delegate — goes through this one serial queue.
  ///
  /// `AVCaptureSession` is not thread-safe and `startRunning()` blocks for a
  /// few hundred milliseconds, which is longer than a full-screen presentation
  /// animation. Dispatching starts and stops onto the *concurrent* global queue
  /// let `viewDidLoad`'s start still be running when `viewDidAppear` asked the
  /// same session to resume, with nothing but an `isRunning` check — a
  /// check-then-act — between two threads inside AVFoundation. Serialising is
  /// also what makes the double `stop()` (`viewWillDisappear` and then
  /// `dismantleUIViewController`) harmless.
  private let sessionQueue = DispatchQueue(label: "pantry.receipt.session")

  func attach(_ engine: ReceiptScanEngine) {
    guard self.engine !== engine else { return }
    self.engine = engine
    sink.pipeline = engine.pipeline
    // Frames land straight on the pipeline's own queue, so Vision runs there
    // and `alwaysDiscardsLateVideoFrames` drops whatever arrives meanwhile.
    setDelegate(engine.pipeline.frameQueue)
  }

  private func setDelegate(_ queue: DispatchQueue?) {
    nonisolated(unsafe) let target = output
    nonisolated(unsafe) let delegate = queue == nil ? nil : sink
    sessionQueue.async { target.setSampleBufferDelegate(delegate, queue: queue) }
  }

  func stop() {
    // Cleared here rather than only on the session queue: the delegate removal
    // below is asynchronous now, and a buffer that arrives in the meantime must
    // not reach a pipeline the scan has finished with.
    sink.pipeline = nil
    rotationObservation?.invalidate()
    rotationObservation = nil
    rotationCoordinator = nil
    if let activeObserver {
      NotificationCenter.default.removeObserver(activeObserver)
      self.activeObserver = nil
    }
    setDelegate(nil)
    // Hand the camera back as it was found. Exposure bias and the near-focus
    // restriction persist on the shared `AVCaptureDevice` for the life of the
    // process, so a receipt scan would otherwise leave the barcode scanner
    // reading a third of a stop darker than it was designed for — the same
    // reason `ScanCameraController.stop()` bothers to switch the torch off.
    let bias = priorExposureBias
    let restriction = priorFocusRestriction
    priorExposureBias = nil
    priorFocusRestriction = nil
    nonisolated(unsafe) let device = camera
    nonisolated(unsafe) let stoppingSession = session
    sessionQueue.async {
      if stoppingSession.isRunning { stoppingSession.stopRunning() }
      guard let device, bias != nil || restriction != nil else { return }
      do {
        try device.lockForConfiguration()
        if let bias { device.setExposureTargetBias(bias, completionHandler: nil) }
        if let restriction, device.isAutoFocusRangeRestrictionSupported {
          device.autoFocusRangeRestriction = restriction
        }
        device.unlockForConfiguration()
      } catch {}
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    session.automaticallyConfiguresApplicationAudioSession = false

    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      startCamera()
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        Task { @MainActor in
          guard let self else { return }
          if granted {
            self.startCamera()
          } else {
            self.onAccessDenied?()
          }
        }
      }
    default:
      // Denied or restricted. The view draws an explanation over the black.
      onAccessDenied?()
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stop()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    resume()
  }

  /// Brings the camera back after the app was backgrounded.
  ///
  /// iOS stops the capture session when the app leaves the foreground and does
  /// not start it again, so without this the user comes back to a frozen frame
  /// and a scanner that never captures another line. The delegate is re-set
  /// rather than assumed: `stop()` clears it, and `attach` is a no-op when the
  /// engine has not changed.
  private func resume() {
    guard configured else { return }
    if let engine {
      sink.pipeline = engine.pipeline
      setDelegate(engine.pipeline.frameQueue)
    }
    // `stop()` hands the shared device back the way it was found, so a scanner
    // that comes back — the app was in the app switcher, say — has to ask for
    // the receipt's exposure and focus again rather than run on whatever the
    // last scanner left behind.
    if priorExposureBias == nil, let device = camera {
      priorExposureBias = device.exposureTargetBias
      priorFocusRestriction = device.autoFocusRangeRestriction
      nonisolated(unsafe) let resuming = device
      sessionQueue.async { Self.configure(resuming) }
    }
    nonisolated(unsafe) let runningSession = session
    // Ordered behind whatever `startCamera()` queued, so the `isRunning` check
    // is a real answer rather than a race, and this is simply a no-op on the
    // ordinary presentation where the session was started moments ago.
    sessionQueue.async {
      if !runningSession.isRunning { runningSession.startRunning() }
    }
  }

  private func startCamera() {
    guard !configured, let device = ScanCameraDevice.bestBackCamera(),
      let input = try? AVCaptureDeviceInput(device: device)
    else { return }
    configured = true
    camera = device
    // Read before anything is locked, so `stop()` can put the shared device
    // back the way the rest of the app expects to find it.
    priorExposureBias = device.exposureTargetBias
    priorFocusRestriction = device.autoFocusRangeRestriction

    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    layer.frame = view.bounds
    view.layer.insertSublayer(layer, at: 0)
    preview = layer
    trackRotation(device: device, previewLayer: layer)

    activeObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.resume() }
    }

    nonisolated(unsafe) let startingSession = session
    nonisolated(unsafe) let startingOutput = output
    nonisolated(unsafe) let startingInput = input
    nonisolated(unsafe) let startingDevice = device
    sessionQueue.async {
      startingSession.beginConfiguration()
      if startingSession.canAddInput(startingInput) { startingSession.addInput(startingInput) }
      // 1080p, where the shelf scanner uses 720p. Shelf labels are large print;
      // a receipt is 6pt thermal dot-matrix, and at 720p held at a comfortable
      // reading distance the characters are barely two pixels tall — accurate
      // OCR returns plausible nonsense rather than failing. The extra pixels are
      // affordable because the accurate pass is throttled, not per-frame.
      if startingSession.canSetSessionPreset(.hd1920x1080) {
        startingSession.sessionPreset = .hd1920x1080
      } else if startingSession.canSetSessionPreset(.hd1280x720) {
        startingSession.sessionPreset = .hd1280x720
      }
      startingOutput.alwaysDiscardsLateVideoFrames = true
      if startingOutput.availableVideoPixelFormatTypes.contains(
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
      {
        startingOutput.videoSettings = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ]
      } else {
        startingOutput.videoSettings = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
      }
      if startingSession.canAddOutput(startingOutput) {
        startingSession.addOutput(startingOutput)
      }
      if let connection = startingOutput.connection(with: .video),
        connection.isVideoStabilizationSupported
      {
        connection.preferredVideoStabilizationMode = .standard
      }
      Self.configure(startingDevice)
      startingSession.commitConfiguration()
      startingSession.startRunning()
    }
  }

  /// Keeps the preview, Vision and the overlays turning together. The *preview*
  /// angle is the one to follow rather than the horizon-level capture angle,
  /// because overlays are drawn in view coordinates over the preview — the same
  /// reasoning as `ScanCameraController`, and receipts get read in landscape
  /// too, on a table.
  private func trackRotation(device: AVCaptureDevice, previewLayer: AVCaptureVideoPreviewLayer) {
    let coordinator = AVCaptureDevice.RotationCoordinator(
      device: device, previewLayer: previewLayer)
    rotationCoordinator = coordinator
    apply(rotationAngle: coordinator.videoRotationAngleForHorizonLevelPreview)
    rotationObservation = coordinator.observe(
      \.videoRotationAngleForHorizonLevelPreview, options: [.new]
    ) { [weak self] _, change in
      guard let angle = change.newValue else { return }
      Task { @MainActor in self?.apply(rotationAngle: angle) }
    }
  }

  private func apply(rotationAngle angle: CGFloat) {
    if let connection = preview?.connection, connection.isVideoRotationAngleSupported(angle) {
      connection.videoRotationAngle = angle
    }
    engine?.setVideoRotationAngle(angle)
  }

  /// `nonisolated` on purpose. `ReceiptCameraController` is a `UIViewController`
  /// and so main-actor isolated, which this static method would inherit — but
  /// locking a capture device and setting focus, exposure and frame duration is
  /// exactly the work that must NOT run on the main actor: `lockForConfiguration`
  /// blocks until the device is free, and the whole point of `sessionQueue` is
  /// to keep that off the thread drawing the overlays. It touches nothing but
  /// the device it is handed.
  nonisolated private static func configure(_ device: AVCaptureDevice) {
    do {
      try device.lockForConfiguration()
      if device.isFocusModeSupported(.continuousAutoFocus) {
        device.focusMode = .continuousAutoFocus
      }
      if device.isSmoothAutoFocusSupported {
        device.isSmoothAutoFocusEnabled = true
      }
      // A receipt is read at arm's length or closer, and letting the lens hunt
      // out to infinity across a kitchen is what makes half the frames blurred.
      if device.isAutoFocusRangeRestrictionSupported {
        device.autoFocusRangeRestriction = .near
      }
      if device.isExposureModeSupported(.continuousAutoExposure) {
        device.exposureMode = .continuousAutoExposure
      }
      // Thermal paper is white and the print is faint. Biasing exposure *down*
      // slightly keeps the paper off the top of the range, where the letters
      // bloom into the background and OCR reads nothing.
      if device.minExposureTargetBias < -0.3 {
        device.setExposureTargetBias(max(-0.3, device.minExposureTargetBias), completionHandler: nil)
      }
      if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 30 }) {
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
      }
      device.unlockForConfiguration()
    } catch {}
  }
}

/// Camera frames arrive off the main actor and are read where they land.
final class ReceiptFrameSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  nonisolated(unsafe) var pipeline: ReceiptPipeline?

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let pipeline, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    pipeline.process(pixel)
  }
}
