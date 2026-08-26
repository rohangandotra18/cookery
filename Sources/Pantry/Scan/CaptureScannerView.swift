@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The camera screen for shelf and receipt scanning.
///
/// A shutter, not a live sweep. The previous screen tried to recognise items
/// continuously as the phone moved, which meant the user never knew whether it
/// had seen anything, the Done button competed with a Vision pass for the main
/// thread, and a bad scan was untraceable. Here one tap takes one frame, the
/// frame goes to the Worker, and what came back appears as chips on top of the
/// viewfinder before anything is committed. Shoot as many shelves as you like;
/// Done carries the accumulated list into review.
///
/// The shot itself is narrated, not implied. The tap flashes, the screen
/// freezes on the exact frame being read with a sweep moving over it, and the
/// answer comes back drawn *on that frame*: a labelled box on each recognised
/// item where the model saw it (solid sage when it is sure, dashed when the
/// row deserves a look), held for a beat before the viewfinder returns. What
/// was scanned, what was found, and where — all on one screen, none of it
/// inferred from a spinner.
///
/// Every control is a real 44pt-plus target inset from the screen edges — the
/// old Cancel and Done were the *word* inside a full-width pill, which is why
/// they so often did nothing.
struct CaptureScannerView: View {
  var mode: ScanService.Mode
  var onFinish: (ScanService.Result) -> Void

  /// Where one shot is in its life. `.reading` and `.reveal` both show the
  /// frozen photo rather than the live feed — that photo *is* what is being
  /// scanned, and markers drawn anywhere else would point at whatever the
  /// camera drifted to since.
  private enum Phase: Equatable {
    case live
    case reading
    case reveal
  }

  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var camera = CaptureController()
  @State private var found: [PantryItem] = []
  @State private var confident: Set<UUID> = []
  @State private var detail: String?
  @State private var sizeOptions: [UUID: [String]] = [:]
  @State private var needsSize: Set<UUID> = []
  @State private var detectedStore: String?
  @State private var phase = Phase.live
  @State private var frozen: UIImage?
  @State private var markers: [ScanMarker] = []
  @State private var revealTick = 0
  @State private var readingBeat = 0
  @State private var errorText: String?
  @State private var accessDenied = false
  @State private var shutterTick = 0

  private var busy: Bool { phase == .reading }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      CapturePreview(controller: camera) { accessDenied = true }
        .ignoresSafeArea()
      if phase == .live, !accessDenied {
        FramingBrackets()
          .ignoresSafeArea()
          .transition(.opacity)
      }
      frozenFrame
      ShutterFlash(trigger: shutterTick)
      edgeShading
        .ignoresSafeArea()
        .allowsHitTesting(false)

      VStack(spacing: 0) {
        topBar
        Spacer(minLength: 0)
        foundStrip
        bottomBar
      }

      if accessDenied { accessDeniedCard }
    }
    .statusBarHidden(true)
    .sensoryFeedback(.impact(weight: .medium), trigger: shutterTick)
    .sensoryFeedback(.success, trigger: found.count)
    .onDisappear { camera.stop() }
    // The reveal holds long enough to read the markers, then hands the
    // viewfinder back on its own — or sooner, on a tap anywhere in the frame.
    .task(id: revealTick) {
      guard revealTick > 0, phase == .reveal else { return }
      try? await Task.sleep(for: .seconds(2.0))
      guard !Task.isCancelled else { return }
      endReveal()
    }
    // A long read narrates itself instead of holding one sentence: the line
    // advances at the moments a user starts to wonder, and honestly names a
    // slow patch as the platform's rather than their framing's.
    .task(id: phase) {
      readingBeat = 0
      guard phase == .reading else { return }
      try? await Task.sleep(for: .seconds(2.4))
      guard !Task.isCancelled, phase == .reading else { return }
      readingBeat = 1
      try? await Task.sleep(for: .seconds(3.2))
      guard !Task.isCancelled, phase == .reading else { return }
      readingBeat = 2
    }
  }

  /// The captured still, shown in place of the live feed from shutter until
  /// the reveal ends, with the sweep while the Worker reads and the markers
  /// once it has answered.
  @ViewBuilder
  private var frozenFrame: some View {
    if let frozen {
      GeometryReader { geo in
        ZStack {
          Image(uiImage: frozen)
            .resizable()
            .scaledToFill()
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
          Color.black.opacity(phase == .reading ? 0.28 : 0.12)
            .animation(.easeOut(duration: 0.3), value: phase == .reading)
          if phase == .reading {
            ScanSweep().transition(.opacity)
          }
          ScanMarkerOverlay(
            markers: markers, imageSize: frozen.size, revealed: phase == .reveal)
          // The frame is tappable during the reveal, and nothing used to
          // say so — a tap during the read did nothing, silently, and the
          // whole screen read as hung. One quiet caption earns the tap.
          if phase == .reveal {
            VStack {
              Spacer()
              Text("Tap to continue")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.35), in: Capsule())
                .padding(.bottom, 110)
            }
            .transition(.opacity)
          }
        }
      }
      .ignoresSafeArea()
      .transition(.opacity)
      .contentShape(Rectangle())
      .onTapGesture {
        if phase == .reveal { endReveal() }
      }
    }
  }

  // MARK: - Chrome

  private var edgeShading: some View {
    VStack(spacing: 0) {
      LinearGradient(
        colors: [.black.opacity(0.6), .black.opacity(0)], startPoint: .top, endPoint: .bottom
      )
      .frame(height: 150)
      Spacer()
      LinearGradient(
        colors: [.black.opacity(0), .black.opacity(0.75)], startPoint: .top, endPoint: .bottom
      )
      .frame(height: 260)
    }
  }

  private var topBar: some View {
    HStack(alignment: .center, spacing: 12) {
      TapTargetButton("Cancel", tint: .white, weight: .bold) {
        camera.stop()
        dismiss()
      }
      Spacer(minLength: 0)
      if busy {
        HStack(spacing: 8) {
          ProgressView().tint(.white)
          Text("Reading…")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(0.45), in: Capsule())
      } else if !found.isEmpty {
        Text("\(found.count) found")
          .font(.footnote.weight(.bold).monospacedDigit())
          .foregroundStyle(Theme.ink)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .background(Theme.sage, in: Capsule())
      }
      Button {
        camera.toggleTorch()
      } label: {
        Image(systemName: camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
          .font(.body.weight(.semibold))
          .foregroundStyle(camera.torchOn ? .yellow : .white)
          .frame(width: 44, height: 44)
          .background(.black.opacity(0.4), in: Circle())
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(camera.torchOn ? "Turn the light off" : "Turn the light on")
      .opacity(camera.hasTorch ? 1 : 0)
      .disabled(!camera.hasTorch)
    }
    // Inset from the left edge on purpose: a control flush against it competes
    // with the system's back-swipe, which wins.
    .padding(.horizontal, 12)
    .padding(.top, 8)
  }

  /// What has been recognised so far, newest first, each tappable to drop it.
  @ViewBuilder
  private var foundStrip: some View {
    if !found.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(found.reversed()) { item in
            Button {
              found.removeAll { $0.id == item.id }
              confident.remove(item.id)
            } label: {
              HStack(spacing: 6) {
                Text(item.name)
                  .font(.subheadline.weight(.semibold))
                  .lineLimit(1)
                Image(systemName: "xmark.circle.fill")
                  .font(.caption)
                  .opacity(0.7)
              }
              .foregroundStyle(Theme.ink)
              .padding(.horizontal, 12)
              .frame(minHeight: 40)
              .background(
                confident.contains(item.id) ? Theme.sage : Theme.cream, in: Capsule()
              )
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(item.name)")
            .transition(.scale(scale: 0.82).combined(with: .opacity))
          }
        }
        .padding(.horizontal, 20)
        // One spring for arrivals and departures alike, keyed on membership:
        // a scan's items slide the strip open rather than snapping it.
        .animation(.spring(duration: 0.34, bounce: 0.18), value: found.map(\.id))
      }
      .frame(height: 48)
      .padding(.bottom, 10)
    }
  }

  private var bottomBar: some View {
    VStack(spacing: 14) {
      Text(errorText ?? statusLine)
        .font(.footnote.weight(errorText == nil ? .regular : .semibold))
        .foregroundStyle(errorText == nil ? .white.opacity(0.85) : Theme.terracotta)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)

      HStack(alignment: .center, spacing: 20) {
        // Balances the Done button so the shutter sits centred under the frame,
        // which is where a thumb expects it.
        Color.clear.frame(width: 88, height: 1)
        shutter
        doneButton
      }
      .padding(.horizontal, 20)
    }
    .padding(.bottom, 18)
  }

  private var shutter: some View {
    Button {
      capture()
    } label: {
      ZStack {
        Circle()
          .stroke(.white.opacity(0.9), lineWidth: 4)
          .frame(width: 76, height: 76)
        Circle()
          .fill(busy ? Color.white.opacity(0.4) : .white)
          .frame(width: 62, height: 62)
        if busy {
          ProgressView().tint(Theme.ink)
        }
      }
      .frame(width: 84, height: 84)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(busy || accessDenied)
    .accessibilityLabel(mode == .receipt ? "Photograph the receipt" : "Photograph the shelf")
  }

  private var doneButton: some View {
    Button {
      finish()
    } label: {
      Text(found.isEmpty ? "Done" : "Add \(found.count)")
        .font(.headline)
        .foregroundStyle(found.isEmpty ? .white : Theme.ink)
        .frame(width: 88, height: 52)
        .background(found.isEmpty ? Color.white.opacity(0.18) : Theme.sage, in: Capsule())
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(busy)
    .accessibilityLabel(found.isEmpty ? "Done, nothing found" : "Add \(found.count) items")
  }

  private var statusLine: String {
    switch phase {
    case .reading:
      switch readingBeat {
      case 0: return mode == .receipt ? "Reading the receipt…" : "Reading the shelf…"
      case 1: return mode == .receipt ? "Expanding the item rows…" : "Placing what it sees…"
      default: return "Still working — the scanner is having a slow moment."
      }
    case .reveal:
      return markers.isEmpty
        ? "\(found.count) on the list · tap to keep scanning"
        : "Marked where each was seen · tap to keep scanning"
    case .live:
      if let detail, !found.isEmpty { return "\(found.count) found · \(detail)" }
      return mode.prompt
    }
  }

  private var accessDeniedCard: some View {
    ScanAccessDeniedCard(
      message: "Turn it on in Settings, or close this and type the item in.",
      onCancel: { dismiss() },
      onSettings: {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
      }
    )
  }

  // MARK: - Actions

  private func capture() {
    guard phase != .reading else { return }
    if phase == .reveal { endReveal() }
    errorText = nil
    shutterTick += 1
    Task {
      guard let image = await camera.capturePhoto(), let jpeg = ScanFrame.jpeg(from: image) else {
        errorText = "The camera did not give a usable frame. Try again."
        return
      }
      // The screen freezes on the exact frame being read: the user sees what
      // the scanner sees, and the markers that come back land on it.
      withAnimation(.easeIn(duration: 0.12)) {
        frozen = image
        phase = .reading
      }
      defer {
        if phase == .reading { backToLive() }
      }
      do {
        // A shelf is read on this phone before anything is uploaded, and
        // that reading wants the pixels the upload frame does not need.
        // A receipt is read from the upload frame, where it was measured.
        let result = try await ScanService.shared.scan(
          jpeg: jpeg,
          reading: mode == .shelf ? ScanFrame.readingJPEG(from: image) : nil,
          mode: mode,
          store: HouseholdSettings.shared.storeLabel)
        detail = result.detail
        guard !result.items.isEmpty else {
          errorText = mode == .receipt
            ? "No item rows were readable. Flatten the receipt and fill the frame."
            : "Nothing recognisable in that frame. Get closer to the labels."
          return
        }
        markers = ScanGeometry.markers(for: result)
        withAnimation(.spring(duration: 0.34, bounce: 0.18)) {
          merge(result)
        }
        // Placed markers earn a beat on screen; a scan nothing could place
        // (a receipt, or a fallback model that read but not where) goes
        // straight back to the viewfinder — the chips already tell it.
        if !markers.isEmpty {
          withAnimation(.easeOut(duration: 0.25)) { phase = .reveal }
          revealTick += 1
        }
      } catch {
        errorText = error.localizedDescription
      }
    }
  }

  private func backToLive() {
    withAnimation(.easeOut(duration: 0.22)) {
      phase = .live
      frozen = nil
      markers = []
    }
  }

  private func endReveal() {
    guard phase == .reveal else { return }
    backToLive()
  }

  /// Folds a fresh scan into what is already on the strip.
  ///
  /// Two shots of one shelf overlap by design — the user is told to fill the
  /// frame, so they pan and shoot again — and without this the same jar arrives
  /// twice and the pantry gets two rows for it.
  private func merge(_ result: ScanService.Result) {
    if let store = result.store { detectedStore = store }
    for item in result.items {
      let key = PantryStore.normalize(item.name)
      if let index = found.firstIndex(where: { PantryStore.normalize($0.name) == key }) {
        // Keep the higher count rather than adding: the second photo is
        // usually the *same* three tins seen again, not three more.
        let existing = found[index]
        if (item.quantity ?? 1) > (existing.quantity ?? 1) {
          found[index].quantity = item.quantity
        }
        if existing.brand == nil { found[index].brand = item.brand }
        // The second photo of the same jar is often the one whose label was
        // readable: a size or description it carries settles the open question.
        if existing.packageSize == nil, let size = item.packageSize {
          found[index].packageSize = size
          needsSize.remove(existing.id)
          sizeOptions[existing.id] = nil
        }
        if existing.itemDescription == nil {
          found[index].itemDescription = item.itemDescription
        }
        if result.confident.contains(item.id) { confident.insert(existing.id) }
        continue
      }
      found.append(item)
      if let options = result.sizeOptions[item.id] { sizeOptions[item.id] = options }
      if result.needsSize.contains(item.id) { needsSize.insert(item.id) }
      if result.confident.contains(item.id) { confident.insert(item.id) }
    }
  }

  private func finish() {
    camera.stop()
    onFinish(
      ScanService.Result(
        items: found, confident: confident, detail: detail,
        sizeOptions: sizeOptions, needsSize: needsSize, store: detectedStore))
    dismiss()
  }
}

// MARK: - Camera

/// Preview plus one photo output. Deliberately small: there is no per-frame
/// work left to do on the phone.
@MainActor
@Observable
final class CaptureController {
  private(set) var torchOn = false
  private(set) var hasTorch = false
  // Weak, because the ownership runs the other way: UIKit holds the view
  // controller for as long as it is presented, and the view controller's
  // `onReady` closure holds this object. A strong reference here closed
  // that loop into a cycle — one leaked capture session per presentation.
  fileprivate weak var controller: CaptureViewController?

  func attach(_ controller: CaptureViewController) {
    self.controller = controller
    hasTorch = controller.hasTorch
  }

  func capturePhoto() async -> UIImage? {
    await controller?.capturePhoto()
  }

  func toggleTorch() {
    guard let controller else { return }
    torchOn = controller.setTorch(!torchOn)
  }

  func stop() {
    controller?.stop()
    torchOn = false
  }
}

struct CapturePreview: UIViewControllerRepresentable {
  var controller: CaptureController
  var onAccessDenied: () -> Void

  func makeUIViewController(context: Context) -> CaptureViewController {
    let vc = CaptureViewController()
    vc.onAccessDenied = onAccessDenied
    vc.onReady = { [weak vc] in
      // Off the current turn of the run loop: `onReady` fires from
      // `viewDidLoad`, which SwiftUI runs inside its own update pass, and
      // writing observable state there is the "Modifying state during view
      // update" warning followed by a dropped frame.
      Task { @MainActor in
        guard let vc else { return }
        controller.attach(vc)
      }
    }
    return vc
  }

  func updateUIViewController(_ uiViewController: CaptureViewController, context: Context) {
    uiViewController.onAccessDenied = onAccessDenied
  }

  static func dismantleUIViewController(_ uiViewController: CaptureViewController, coordinator: Coordinator) {
    uiViewController.stop()
  }
}

final class CaptureViewController: UIViewController {
  private let session = AVCaptureSession()
  private let photo = AVCapturePhotoOutput()
  private var preview: AVCaptureVideoPreviewLayer?
  private var device: AVCaptureDevice?
  private var delegates: [PhotoDelegate] = []
  var onAccessDenied: (() -> Void)?
  var onReady: (() -> Void)?

  /// Every start and stop goes through one serial queue.
  ///
  /// `startRunning()` blocks for a few hundred milliseconds — longer than the
  /// presentation animation — so a Cancel inside that window used to run the
  /// `isRunning` check while the start was still executing, skip
  /// `stopRunning()`, and leave the camera on with the view gone.
  private let sessionQueue = DispatchQueue(label: "cookery.capture.session")

  var hasTorch: Bool { device?.hasTorch ?? false }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      start()
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        Task { @MainActor in
          guard let self else { return }
          if granted { self.start() } else { self.onAccessDenied?() }
        }
      }
    default:
      onAccessDenied?()
    }
  }

  private func start() {
    guard let camera = ScanCameraDevice.bestBackCamera(),
      let input = try? AVCaptureDeviceInput(device: camera)
    else {
      onAccessDenied?()
      return
    }
    device = camera
    session.beginConfiguration()
    session.sessionPreset = .photo
    if session.canAddInput(input) { session.addInput(input) }
    if session.canAddOutput(photo) { session.addOutput(photo) }
    configure(camera)
    session.commitConfiguration()

    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    layer.frame = view.bounds
    view.layer.insertSublayer(layer, at: 0)
    preview = layer

    nonisolated(unsafe) let starting = session
    sessionQueue.async { starting.startRunning() }
    onReady?()
  }

  private func configure(_ device: AVCaptureDevice) {
    do {
      try device.lockForConfiguration()
      if device.isFocusModeSupported(.continuousAutoFocus) {
        device.focusMode = .continuousAutoFocus
      }
      if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = true }
      if device.isExposureModeSupported(.continuousAutoExposure) {
        device.exposureMode = .continuousAutoExposure
      }
      if device.isLowLightBoostSupported {
        device.automaticallyEnablesLowLightBoostWhenAvailable = true
      }
      device.unlockForConfiguration()
    } catch {}
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stop()
  }

  func stop() {
    if let device, device.hasTorch {
      try? device.lockForConfiguration()
      if device.torchMode != .off { device.torchMode = .off }
      device.unlockForConfiguration()
    }
    nonisolated(unsafe) let stopping = session
    sessionQueue.async {
      if stopping.isRunning { stopping.stopRunning() }
    }
  }

  /// Returns the torch state actually achieved, which is not always the one
  /// asked for — a hot phone refuses.
  func setTorch(_ on: Bool) -> Bool {
    guard let device, device.hasTorch else { return false }
    do {
      try device.lockForConfiguration()
      device.torchMode = on ? .on : .off
      device.unlockForConfiguration()
      return device.torchMode == .on
    } catch {
      return false
    }
  }

  @MainActor
  func capturePhoto() async -> UIImage? {
    // Asked on the session queue, not here: `startRunning()` executes there
    // for a few hundred milliseconds after presentation, and reading
    // `isRunning` on the main actor inside that window answers false for a
    // camera that is coming up fine — a first tap that "fails" for no
    // reason. Queued behind the start, the answer waits for the truth; the
    // same ordering `stop()` already relies on.
    nonisolated(unsafe) let running = session
    let isRunning = await withCheckedContinuation { continuation in
      sessionQueue.async { continuation.resume(returning: running.isRunning) }
    }
    guard isRunning else { return nil }
    // Asking for a codec the output does not offer raises
    // `NSInvalidArgumentException`, which is a crash rather than a failed
    // capture — so the availability check is load-bearing, not defensive
    // padding. Either way the bytes are re-encoded as JPEG by `ScanFrame`
    // before they are sent, so HEIC here costs nothing.
    let settings =
      photo.availablePhotoCodecTypes.contains(.jpeg)
      ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
      : AVCapturePhotoSettings()
    settings.flashMode = .off
    if let connection = photo.connection(with: .video) {
      // The preview's angle, not the horizon-level one: the user framed what
      // they can see, and the model reads pixels rather than EXIF.
      let angle = preview?.connection?.videoRotationAngle ?? 90
      if connection.isVideoRotationAngleSupported(angle) {
        connection.videoRotationAngle = angle
      }
    }
    let token = UUID()
    return await withCheckedContinuation { continuation in
      // Retained in `delegates` until it fires: `AVCapturePhotoOutput` keeps
      // only an unowned reference to its delegate, so one that is not held here
      // is deallocated between the call and the callback and the photo never
      // arrives — a capture that hangs forever rather than failing.
      let delegate = PhotoDelegate(token: token) { [weak self] image in
        Task { @MainActor in
          self?.delegates.removeAll { $0.token == token }
          continuation.resume(returning: image)
        }
      }
      delegates.append(delegate)
      photo.capturePhoto(with: settings, delegate: delegate)
    }
  }
}

/// One-shot photo delegate. `AVCapturePhotoOutput` does not retain it.
private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
  let token: UUID
  private let completion: @Sendable (UIImage?) -> Void
  private var finished = false

  init(token: UUID, completion: @escaping @Sendable (UIImage?) -> Void) {
    self.token = token
    self.completion = completion
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
    error: Error?
  ) {
    guard !finished else { return }
    finished = true
    guard error == nil, let data = photo.fileDataRepresentation() else {
      completion(nil)
      return
    }
    completion(UIImage(data: data))
  }

  /// The terminal callback, and the reason it is implemented at all.
  ///
  /// `capturePhoto` suspends on a continuation that only
  /// `didFinishProcessingPhoto` resumes — so a capture that is abandoned
  /// before any photo is processed (the session interrupted by a call, the
  /// app backgrounded mid-shutter, the device seized by another client) leaks
  /// a task that never finishes and a shutter that silently does nothing for
  /// the rest of the screen's life. AVFoundation guarantees *this* method
  /// runs last for every request, successful or not, so it is the one place a
  /// missing photo can still be reported as one. The `finished` flag makes it
  /// a no-op on the ordinary path, where the photo already arrived.
  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?
  ) {
    guard !finished else { return }
    finished = true
    completion(nil)
  }
}
