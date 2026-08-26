@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// Continuous barcode scanner: the camera stays open and every new barcode is
/// added to a running list. The user taps Done when finished, and the batch is
/// passed through the review sheet.
///
/// The one scan route still done on the phone, and deliberately: a check-digit
/// symbology is exact, instant and works with no signal, which is more than a
/// round trip to a vision model can offer for the same job.
struct BarcodeScannerView: View {
  var onFinish: ([ScannedBarcode]) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var torchOn = false
  @State private var scanned: [ScannedBarcode] = []
  @State private var flash = false
  @State private var accessDenied = false

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if AVCaptureDevice.default(for: .video) != nil {
        BarcodeCapturePreview(
          torchOn: torchOn,
          onScan: { code in
            handleScan(code)
          },
          onAccessDenied: { accessDenied = true }
        )
        .ignoresSafeArea()
      } else {
        Text("Camera unavailable")
          .foregroundStyle(.white)
      }

      VStack {
        ScanTopBar(
          scannedCount: scanned.count,
          torchOn: torchOn,
          onToggleTorch: { torchOn.toggle() },
          onCancel: cancel
        )
        Spacer()
        scannedListOverlay
        ScanBottomBar(scannedCount: scanned.count, onDone: finish)
      }

      if accessDenied {
        ScanAccessDeniedCard(
          message:
            "Cookery needs the camera to scan barcodes. Turn it on in Settings, or close this and type the item in.",
          onCancel: cancel,
          onSettings: openSettings
        )
      }
    }
    .statusBarHidden(true)
    .sensoryFeedback(.impact(weight: .light), trigger: scanned.count)
    .overlay {
      if flash {
        Color.white.opacity(0.3)
          .ignoresSafeArea()
          .transition(.opacity)
      }
    }
  }

  private var scannedListOverlay: some View {
    VStack(spacing: 0) {
      if !scanned.isEmpty {
        ScrollView {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(scanned) { item in
              HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(Theme.sage)
                  .font(.body)
                VStack(alignment: .leading, spacing: 1) {
                  Text(item.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                  Text(item.canonical)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                if item.count > 1 {
                  Text("×\(item.count)")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(Theme.sage)
                }
                // Undo for a stray hit — the neighbouring product, or a ×3
                // the user overshot. Without it the only recovery is Cancel
                // and rescan everything.
                Button {
                  decrement(item)
                } label: {
                  Image(systemName: "minus.circle.fill")
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                  item.count > 1
                    ? "Remove one \(item.displayName)"
                    : "Remove \(item.displayName)"
                )
              }
              .padding(.horizontal, 16)
              .padding(.vertical, 6)
            }
          }
          .padding(.vertical, 8)
        }
        .frame(maxHeight: 180)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }
      BarcodeViewfinder()
        .stroke(.white.opacity(0.85), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        .frame(width: 260, height: 140)
        .padding(.bottom, 8)
      Text("Scan barcodes one after another")
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.75))
        .padding(.bottom, 28)
    }
  }

  private func handleScan(_ code: String) {
    let canonical = BarcodeCodec.canonical(code)
    if let index = scanned.firstIndex(where: { $0.canonical == canonical }) {
      scanned[index].count += 1
    } else {
      scanned.append(ScannedBarcode(raw: code, canonical: canonical))
    }
    flash = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { flash = false }
  }

  private func decrement(_ item: ScannedBarcode) {
    guard let index = scanned.firstIndex(where: { $0.id == item.id }) else { return }
    if scanned[index].count > 1 {
      scanned[index].count -= 1
    } else {
      scanned.remove(at: index)
    }
  }

  private func cancel() {
    dismiss()
  }

  private func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    openURL(url)
  }

  /// Hands back the counts as well as the codes.
  ///
  /// The screen counts repeat scans of one code and shows "×3", and this used
  /// to throw that away — every scan of the same tin added a single unit. The
  /// count is what the user was told they were collecting, so it has to be what
  /// arrives in the pantry. Not expanded into three copies of the code, which
  /// would only produce three review rows the store then merges back into one.
  private func finish() {
    onFinish(scanned)
    dismiss()
  }
}

struct ScannedBarcode: Identifiable, Equatable, Sendable {
  let id = UUID()
  let raw: String
  let canonical: String
  var count: Int = 1

  var displayName: String {
    if let cached = PantryStore.shared.peekBarcodeProduct(barcode: raw) {
      return cached.name
    }
    if let userNamed = PantryStore.shared.userNamedBarcode(raw) {
      return userNamed
    }
    return "Code \(canonical.suffix(5))"
  }
}

private struct ScanTopBar: View {
  var scannedCount: Int
  var torchOn: Bool
  var onToggleTorch: () -> Void
  var onCancel: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      TapTargetButton("Cancel", tint: .white, weight: .bold, action: onCancel)
      Spacer(minLength: 0)
      if scannedCount > 0 {
        Text("\(scannedCount)")
          .font(.footnote.weight(.bold).monospacedDigit())
          .foregroundStyle(Theme.ink)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .background(Theme.sage, in: Capsule())
          .accessibilityLabel("\(scannedCount) scanned")
      }
      Button(action: onToggleTorch) {
        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
          .font(.body.weight(.semibold))
          .foregroundStyle(torchOn ? .yellow : .white)
          .frame(width: 44, height: 44)
          .background(.black.opacity(0.4), in: Circle())
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(torchOn ? "Turn the light off" : "Turn the light on")
    }
    // Inset from the left edge: a control flush against it competes with the
    // system back-swipe, and the swipe wins.
    .padding(.horizontal, 12)
    .padding(.top, 8)
  }
}

private struct ScanBottomBar: View {
  var scannedCount: Int
  var onDone: () -> Void

  var body: some View {
    VStack(spacing: 12) {
      if scannedCount == 0 {
        Text("UPC, EAN, and QR")
          .font(.footnote)
          .foregroundStyle(.white.opacity(0.75))
      }
      WideButton(
        scannedCount == 0 ? "Done" : "Add \(scannedCount)",
        tint: Theme.sage, foreground: Theme.ink, action: onDone
      )
      .padding(.horizontal, 20)
      .accessibilityLabel(scannedCount == 0 ? "Done, nothing scanned" : "Done, \(scannedCount) items")
    }
    .padding(.bottom, 20)
  }
}

private struct BarcodeViewfinder: Shape {
  func path(in rect: CGRect) -> Path {
    let arm = min(22, rect.width / 5, rect.height / 5)
    var path = Path()
    func corner(_ start: CGPoint, _ apex: CGPoint, _ end: CGPoint) {
      path.move(to: start)
      path.addLine(to: apex)
      path.addLine(to: end)
    }
    corner(
      CGPoint(x: rect.minX, y: rect.minY + arm),
      CGPoint(x: rect.minX, y: rect.minY),
      CGPoint(x: rect.minX + arm, y: rect.minY)
    )
    corner(
      CGPoint(x: rect.maxX - arm, y: rect.minY),
      CGPoint(x: rect.maxX, y: rect.minY),
      CGPoint(x: rect.maxX, y: rect.minY + arm)
    )
    corner(
      CGPoint(x: rect.maxX, y: rect.maxY - arm),
      CGPoint(x: rect.maxX, y: rect.maxY),
      CGPoint(x: rect.maxX - arm, y: rect.maxY)
    )
    corner(
      CGPoint(x: rect.minX + arm, y: rect.maxY),
      CGPoint(x: rect.minX, y: rect.maxY),
      CGPoint(x: rect.minX, y: rect.maxY - arm)
    )
    return path
  }
}

struct BarcodeCapturePreview: UIViewControllerRepresentable {
  var torchOn: Bool
  var onScan: (String) -> Void
  var onAccessDenied: () -> Void

  func makeUIViewController(context: Context) -> BarcodeCaptureController {
    let controller = BarcodeCaptureController()
    controller.onScan = onScan
    controller.onAccessDenied = onAccessDenied
    controller.setTorch(torchOn)
    return controller
  }

  func updateUIViewController(_ uiViewController: BarcodeCaptureController, context: Context) {
    uiViewController.onScan = onScan
    uiViewController.onAccessDenied = onAccessDenied
    uiViewController.setTorch(torchOn)
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  static func dismantleUIViewController(
    _ uiViewController: BarcodeCaptureController, coordinator: Coordinator
  ) {
    uiViewController.stop()
  }

  final class Coordinator {}
}

final class BarcodeCaptureController: UIViewController {
  var onScan: ((String) -> Void)?
  var onAccessDenied: (() -> Void)?
  private let session = AVCaptureSession()
  private let output = AVCaptureMetadataOutput()
  private var preview: AVCaptureVideoPreviewLayer?
  private var camera: AVCaptureDevice?
  private let sink = BarcodeHitSink()
  /// Dedicated queue for metadata callbacks — never the main thread.
  private let scanQueue = DispatchQueue(label: "cookery.barcode.scan", qos: .userInitiated)
  /// Every start and stop of the capture session goes through this one serial
  /// queue — the same reasoning as `ReceiptCameraController.sessionQueue`.
  ///
  /// `startRunning()` blocks for a few hundred milliseconds. On the
  /// *concurrent* global queue a Cancel inside that window ran `stop()`'s
  /// `isRunning` check while the start was still executing — a check-then-act
  /// between two threads inside AVFoundation — and the skipped `stopRunning()`
  /// left the camera on with the view gone. Serialising orders the stop behind
  /// the in-flight start, and makes the double `stop()` (`viewWillDisappear`
  /// and then `dismantleUIViewController`) harmless.
  private let sessionQueue = DispatchQueue(label: "cookery.barcode.session")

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
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
      let input = try? AVCaptureDeviceInput(device: device)
    else { return }
    camera = device
    sink.onLock = { [weak self] code in
      // Hop to main only for the UI callback, not for the detection itself.
      DispatchQueue.main.async {
        self?.onScan?(code)
      }
    }
    session.beginConfiguration()
    // 720p is plenty for barcode detection and processes roughly a third
    // faster than 1080p.
    if session.canSetSessionPreset(.hd1280x720) {
      session.sessionPreset = .hd1280x720
    }
    if session.canAddInput(input) { session.addInput(input) }
    if session.canAddOutput(output) { session.addOutput(output) }
    let supported = output.availableMetadataObjectTypes
    output.metadataObjectTypes = BarcodeCodec.metadataTypes.filter { supported.contains($0) }
    // Metadata callbacks run on the scan queue, not .main, so SwiftUI stays
    // responsive while barcodes are being detected.
    output.setMetadataObjectsDelegate(sink, queue: scanQueue)
    for connection in session.connections where connection.isVideoStabilizationSupported {
      connection.preferredVideoStabilizationMode = .standard
    }
    configure(device)
    session.commitConfiguration()
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    view.layer.insertSublayer(layer, at: 0)
    preview = layer
    nonisolated(unsafe) let startingSession = session
    sessionQueue.async { [weak self] in
      startingSession.startRunning()
      // `metadataOutputRectConverted` only answers correctly once the session
      // is running and the input's format description is established. The
      // layout pass during presentation usually beats `startRunning()`, and
      // the degenerate rect it computed intersects no barcodes — on a static
      // full-screen cover nothing re-runs layout, so the scanner would stay
      // dead for the whole session. Re-running layout now overwrites it
      // through the same conversion path in `viewDidLayoutSubviews`.
      Task { @MainActor in
        self?.view.setNeedsLayout()
        self?.view.layoutIfNeeded()
      }
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
    if let preview, view.bounds.width > 1 {
      let focus = CGRect(
        x: (view.bounds.width - 260) / 2,
        y: (view.bounds.height - 140) / 2,
        width: 260,
        height: 140
      )
      output.rectOfInterest = preview.metadataOutputRectConverted(fromLayerRect: focus)
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stop()
  }

  func stop() {
    sink.onLock = nil
    setTorch(false)
    nonisolated(unsafe) let stoppingSession = session
    sessionQueue.async {
      if stoppingSession.isRunning { stoppingSession.stopRunning() }
    }
  }

  func setTorch(_ on: Bool) {
    guard let camera, camera.hasTorch else { return }
    try? camera.lockForConfiguration()
    if on {
      try? camera.setTorchModeOn(level: 0.55)
    } else if camera.torchMode != .off {
      camera.torchMode = .off
    }
    camera.unlockForConfiguration()
  }

  private func configure(_ device: AVCaptureDevice) {
    do {
      try device.lockForConfiguration()
      if device.isFocusModeSupported(.continuousAutoFocus) {
        device.focusMode = .continuousAutoFocus
      }
      if device.isAutoFocusRangeRestrictionSupported {
        device.autoFocusRangeRestriction = .near
      }
      if device.isExposureModeSupported(.continuousAutoExposure) {
        device.exposureMode = .continuousAutoExposure
      }
      if device.isLowLightBoostSupported {
        device.automaticallyEnablesLowLightBoostWhenAvailable = true
      }
      device.unlockForConfiguration()
    } catch {}
  }
}

/// Continuous barcode detector. The camera stays running for the whole scan
/// session. A single valid hit with a passing check digit is enough to lock —
/// the two-frame agreement requirement was removed because a valid GTIN check
/// digit is already self-verifying. A 1.5-second debounce on the same canonical
/// code prevents duplicate scans of the same barcode in quick succession.
final class BarcodeHitSink: NSObject, AVCaptureMetadataOutputObjectsDelegate {
  var onLock: ((String) -> Void)?
  private var lastCanonical: String?
  private var lastLockTime: Date?

  func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
      let payload = BarcodeCodec.payload(object.stringValue)
    else { return }
    // Only accept barcodes that pass their own check-digit validation.
    guard BarcodeCodec.isReliableGrocery(payload) else { return }
    let canonical = BarcodeCodec.canonical(payload, metadataType: object.type)
    // Debounce: ignore the same barcode within 1.5 seconds of the last
    // *sighting*, not the last lock. The delegate fires continuously while a
    // code sits in the viewfinder, so measuring from the lock would re-count
    // a tin the user simply keeps in frame every 1.5 seconds; refreshing the
    // timestamp here means a code only counts again after it has actually
    // left the frame for the debounce window.
    if canonical == lastCanonical,
      let lastLock = lastLockTime,
      Date().timeIntervalSince(lastLock) < 1.5
    {
      lastLockTime = Date()
      return
    }
    lastCanonical = canonical
    lastLockTime = Date()
    onLock?(canonical)
  }
}

/// Shown over the black when the camera permission has been refused.
///
/// Lived in the live shelf scanner until that screen was retired; it is shared
/// chrome for every camera route, so it lives with the one that is left.
struct ScanAccessDeniedCard: View {
  var message: String
  var onCancel: () -> Void
  var onSettings: () -> Void

  var body: some View {
    ZStack {
      Color.black.opacity(0.75).ignoresSafeArea()
      VStack(spacing: 14) {
        Image(systemName: "camera.fill")
          .font(.system(size: 30))
          .foregroundStyle(Theme.cream)
        Text("Cookery needs the camera")
          .font(Theme.serif(22, weight: .semibold, relativeTo: .title2))
          .foregroundStyle(Theme.cream)
        Text(message)
          .font(.subheadline)
          .foregroundStyle(Theme.cream.opacity(0.8))
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
        WideButton("Open Settings", tint: Theme.terracotta, action: onSettings)
        TapTargetButton("Not now", tint: Theme.cream, action: onCancel)
      }
      .padding(28)
      .frame(maxWidth: 320)
      .background(Theme.ink.opacity(0.92), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
  }
}
