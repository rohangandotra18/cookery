@preconcurrency import AVFoundation
import CoreVideo
import SwiftUI
import UIKit

struct LiveShelfScannerView: View {
  var onFinish: ([ScanCandidate]) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var engine = LiveScanEngine()
  @State private var accessDenied = false

  var body: some View {
    ZStack {
      ScanCameraPreview(engine: engine) { accessDenied = true }
        .ignoresSafeArea()
      ScanVignette()
        .ignoresSafeArea()
        .allowsHitTesting(false)

      // Two canvases, not a ForEach of views: the registered layer only redraws
      // when something is actually registered, and the live layer's redraw
      // never touches SwiftUI's view diffing.
      ScanRegisteredLayer(tagged: engine.tagged, imageSize: engine.imageSize)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      ScanLiveLayer(overlays: engine.overlays, imageSize: engine.imageSize)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)

      VStack(spacing: 0) {
        ScanTopBar(
          taggedCount: engine.tagged.count,
          torchOn: engine.torchOn,
          status: engine.status,
          onCancel: cancel
        )
        Spacer()
        ScanBottomBar(taggedCount: engine.tagged.count, onDone: finish)
      }

      if accessDenied {
        ScanAccessDeniedCard(
          message:
            "Pantry needs the camera to scan your shelf. You can turn it on in Settings, or add the items by hand.",
          onCancel: cancel,
          onSettings: openSettings
        )
      }
    }
    .background(.black)
    .statusBarHidden(true)
    .sensoryFeedback(.impact(weight: .light), trigger: engine.tagged.count)
    .task { ScanPlace.shared.request() }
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

/// Registered items: the segmented cut-out of the real object, pinned where it
/// was when it registered. It stays put after the item leaves the frame.
private struct ScanRegisteredLayer: View {
  let tagged: [ScanCandidate]
  let imageSize: CGSize

  /// Older marks fade back rather than disappearing — a swept shelf should stay
  /// legible without losing the record of what was logged.
  private static let vividCount = 6
  private static let namedCount = 4

  var body: some View {
    Canvas(opaque: false, rendersAsynchronously: true) { context, size in
      let faded = max(0, tagged.count - Self.vividCount)
      for (index, item) in tagged.enumerated() {
        context.opacity = index < faded ? 0.45 : 1
        if let silhouette = item.silhouette {
          context.draw(
            Image(decorative: silhouette.image, scale: 1, orientation: .up),
            in: ScanGeometry.viewRect(
              visionBox: silhouette.region, viewSize: size, orientedImageSize: imageSize)
          )
        } else {
          // Segmentation has not landed yet, or found no object to cut out.
          let rect = ScanGeometry.viewRect(
            visionBox: item.box, viewSize: size, orientedImageSize: imageSize)
          let shape = Path(roundedRect: rect.insetBy(dx: -6, dy: -6), cornerRadius: 8)
          context.fill(shape, with: .color(Theme.sage.opacity(0.2)))
          context.stroke(shape, with: .color(Theme.sage), lineWidth: 3)
        }
      }
      context.opacity = 1
      for item in tagged.suffix(Self.namedCount) {
        draw(name: item, in: &context, size: size)
      }
    }
  }

  private func draw(name item: ScanCandidate, in context: inout GraphicsContext, size: CGSize) {
    let title = item.count > 1 ? "\(item.displayName) ×\(item.count)" : item.displayName
    guard !title.isEmpty else { return }
    let rect = ScanGeometry.viewRect(
      visionBox: item.silhouette?.region ?? item.box,
      viewSize: size,
      orientedImageSize: imageSize
    )
    var text = context.resolve(Text(title).font(.caption.bold()))
    text.shading = .color(Theme.cream)
    let measured = text.measure(in: CGSize(width: 220, height: 40))
    let pill = CGRect(
      x: rect.midX - measured.width / 2 - 8,
      y: max(6, rect.minY - measured.height - 12),
      width: measured.width + 16,
      height: measured.height + 8
    )
    context.fill(
      Path(roundedRect: pill, cornerRadius: pill.height / 2),
      with: .color(Theme.ink.opacity(0.88))
    )
    context.draw(text, at: CGPoint(x: pill.midX, y: pill.midY), anchor: .center)
  }
}

/// Everything the scanner can see but has not read yet.
private struct ScanLiveLayer: View {
  let overlays: [ScanOverlay]
  let imageSize: CGSize

  var body: some View {
    Canvas(opaque: false, rendersAsynchronously: true) { context, size in
      let dashes = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: [6, 4])
      for overlay in overlays {
        let rect = ScanGeometry.viewRect(
          visionBox: overlay.box, viewSize: size, orientedImageSize: imageSize)
        guard rect.width > 8, rect.height > 8 else { continue }
        let shape = Path(roundedRect: rect.insetBy(dx: -4, dy: -4), cornerRadius: 6)
        context.fill(shape, with: .color(Theme.scanMiss.opacity(0.14)))
        context.stroke(shape, with: .color(Theme.scanMiss.opacity(0.85)), style: dashes)
      }
    }
  }
}

private struct ScanVignette: View {
  var body: some View {
    VStack(spacing: 0) {
      LinearGradient(
        colors: [Color.black.opacity(0.55), Color.black.opacity(0)],
        startPoint: .top,
        endPoint: .bottom
      )
      .frame(height: 140)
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

private struct ScanTopBar: View {
  var taggedCount: Int
  var torchOn: Bool
  var status: String
  var onCancel: () -> Void

  var body: some View {
    VStack(spacing: 10) {
      HStack(spacing: 12) {
        Button("Cancel", action: onCancel)
          .font(.body.bold())
          .foregroundStyle(.white)
          .frame(minHeight: 44)
        Spacer()
        if torchOn {
          Label("Light on", systemImage: "flashlight.on.fill")
            .font(.caption.bold())
            .foregroundStyle(.yellow)
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Flashlight on")
        }
        Text(taggedCount, format: .number)
          .font(.caption.bold().monospacedDigit())
          .foregroundStyle(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(Theme.sage, in: Capsule())
          .accessibilityLabel("\(taggedCount) registered")
      }
      Text(status)
        .font(.footnote.bold())
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .lineLimit(2)
        .frame(maxWidth: .infinity)
    }
    .padding(.horizontal, 20)
    .padding(.top, 12)
    .padding(.bottom, 8)
  }
}

private struct ScanBottomBar: View {
  var taggedCount: Int
  var onDone: () -> Void

  var body: some View {
    VStack(spacing: 12) {
      Text("Sweep the shelf. Green means it is already logged.")
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.78))
        .multilineTextAlignment(.center)
      Button("Done", action: onDone)
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(Theme.ink)
        .background(Theme.sage, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityInputLabels(["Done"])
        .accessibilityLabel(taggedCount == 0 ? "Done, nothing registered" : "Done, \(taggedCount) items")
    }
    .padding(.horizontal, 20)
    .padding(.bottom, 20)
  }
}

struct ScanCameraPreview: UIViewControllerRepresentable {
  var engine: LiveScanEngine
  var onAccessDenied: () -> Void

  func makeUIViewController(context: Context) -> ScanCameraController {
    let controller = ScanCameraController()
    controller.onAccessDenied = onAccessDenied
    controller.attach(engine)
    return controller
  }

  func updateUIViewController(_ uiViewController: ScanCameraController, context: Context) {
    uiViewController.onAccessDenied = onAccessDenied
    uiViewController.attach(engine)
  }

  static func dismantleUIViewController(
    _ uiViewController: ScanCameraController, coordinator: Coordinator
  ) {
    uiViewController.stop()
  }
}

final class ScanCameraController: UIViewController {
  private let session = AVCaptureSession()
  private let output = AVCaptureVideoDataOutput()
  private var preview: AVCaptureVideoPreviewLayer?
  private let sink = ScanFrameSink()
  private var camera: AVCaptureDevice?
  private var engine: LiveScanEngine?
  private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
  private var rotationObservation: NSKeyValueObservation?
  var onAccessDenied: (() -> Void)?

  /// Every start and stop of the capture session goes through this one serial
  /// queue — the same reasoning as `ReceiptCameraController.sessionQueue`.
  ///
  /// `startRunning()` blocks for a few hundred milliseconds, longer than a
  /// full-screen presentation animation. On the *concurrent* global queue a
  /// Cancel inside that window ran `stop()`'s `isRunning` check while the start
  /// was still executing — a check-then-act between two threads inside
  /// AVFoundation — and the skipped `stopRunning()` left the camera on with the
  /// view gone. Serialising orders the stop behind the in-flight start, and
  /// makes the double `stop()` (`viewWillDisappear` and then
  /// `dismantleUIViewController`) harmless.
  private let sessionQueue = DispatchQueue(label: "pantry.shelf.session")

  /// Everything here is inside the identity check, deliberately.
  ///
  /// `updateUIViewController` runs on every SwiftUI pass — every overlay
  /// redraw, every status change, many times a second while a shelf is being
  /// scanned — and `engine.attach(device:)` reads and JSON-decodes the whole
  /// pantry to seed its known-stock table. Outside the check that was a full
  /// file read and decode on the main thread per frame of UI, which is exactly
  /// the hitching the scan overlay is supposed not to have. `viewDidLoad`
  /// already attaches once the camera exists, so nothing is lost by only doing
  /// it when the engine actually changes.
  func attach(_ engine: LiveScanEngine) {
    guard self.engine !== engine else { return }
    self.engine = engine
    sink.pipeline = engine.pipeline
    // Frames land straight on the pipeline's own queue, so Vision runs there
    // and `alwaysDiscardsLateVideoFrames` drops whatever arrives meanwhile.
    output.setSampleBufferDelegate(sink, queue: engine.pipeline.frameQueue)
    if let camera { engine.attach(device: camera) }
  }

  func stop() {
    // Removing the delegate is synchronised by AVFoundation, so no frame is
    // mid-flight once this returns.
    output.setSampleBufferDelegate(nil, queue: nil)
    rotationObservation?.invalidate()
    rotationObservation = nil
    rotationCoordinator = nil
    if let camera, camera.hasTorch {
      try? camera.lockForConfiguration()
      if camera.torchMode != .off { camera.torchMode = .off }
      camera.unlockForConfiguration()
    }
    nonisolated(unsafe) let stoppingSession = session
    sessionQueue.async {
      if stoppingSession.isRunning { stoppingSession.stopRunning() }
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

  private func startCamera() {
    guard let device = ScanCameraDevice.bestBackCamera(),
      let input = try? AVCaptureDeviceInput(device: device)
    else { return }
    camera = device
    session.beginConfiguration()
    if session.canAddInput(input) { session.addInput(input) }
    // 720p is plenty for label OCR and roughly a third of the pixels of the
    // depth-capable formats the old pipeline forced the camera into.
    if session.canSetSessionPreset(.hd1280x720) {
      session.sessionPreset = .hd1280x720
    }
    output.alwaysDiscardsLateVideoFrames = true
    if output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
      output.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      ]
    } else {
      output.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
      ]
    }
    if session.canAddOutput(output) { session.addOutput(output) }
    if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
      connection.preferredVideoStabilizationMode = .standard
    }
    configure(device)
    session.commitConfiguration()

    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    view.layer.insertSublayer(layer, at: 0)
    preview = layer
    trackRotation(device: device, previewLayer: layer)
    engine?.attach(device: device)

    nonisolated(unsafe) let startingSession = session
    sessionQueue.async {
      startingSession.startRunning()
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

  /// Keeps the preview, Vision and the overlays turning together.
  ///
  /// Pantry allows landscape on both iPhone and iPad. Every Vision pass used to
  /// assume portrait, so in landscape the shelf was read sideways — OCR
  /// collapsed and the marks that survived landed in the wrong place. The
  /// preview angle is the one to follow rather than the horizon-level capture
  /// angle: overlays are drawn in view coordinates over the preview, so Vision
  /// has to see the frame the same way round the preview shows it.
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

  private func configure(_ device: AVCaptureDevice) {
    do {
      try device.lockForConfiguration()
      if device.isFocusModeSupported(.continuousAutoFocus) {
        device.focusMode = .continuousAutoFocus
      }
      if device.isSmoothAutoFocusSupported {
        device.isSmoothAutoFocusEnabled = true
      }
      // Set once and left alone. The old loop retargeted focus and exposure
      // every twelfth frame, so the camera spent the scan hunting.
      if device.isAutoFocusRangeRestrictionSupported {
        device.autoFocusRangeRestriction = .near
      }
      if device.isExposureModeSupported(.continuousAutoExposure) {
        device.exposureMode = .continuousAutoExposure
      }
      if device.maxExposureTargetBias > 0.3 {
        device.setExposureTargetBias(min(0.4, device.maxExposureTargetBias), completionHandler: nil)
      }
      if device.isLowLightBoostSupported {
        device.automaticallyEnablesLowLightBoostWhenAvailable = true
      }
      if device.activeFormat.isVideoHDRSupported {
        device.automaticallyAdjustsVideoHDREnabled = true
      }
      if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 30 }) {
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
      }
      device.unlockForConfiguration()
    } catch {}
  }
}

/// Camera frames arrive off the main actor and are read where they land.
final class ScanFrameSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  nonisolated(unsafe) var pipeline: ScanPipeline?

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let pipeline, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    pipeline.process(pixel)
  }
}
