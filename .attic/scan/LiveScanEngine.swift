@preconcurrency import AVFoundation
import CoreImage
import CoreVideo
import Observation
import UIKit
import Vision

/// One publish from the scan pipeline. Small and `Sendable` on purpose: this is
/// the only thing that crosses onto the main thread while the camera runs.
struct ScanUpdate: Sendable {
  var overlays: [ScanOverlay]
  var tagged: [ScanCandidate]
  var status: String
  var torchOn: Bool
  var imageSize: CGSize
}

/// Main-thread face of the scanner. Holds no scanning logic — every frame is
/// read, clustered and identified on the capture queue, so tapping Done or
/// Cancel never waits on Vision.
@MainActor
@Observable
final class LiveScanEngine {
  private(set) var overlays: [ScanOverlay] = []
  private(set) var tagged: [ScanCandidate] = []
  private(set) var torchOn = false
  private(set) var status = ScanPipeline.idleStatus
  private(set) var imageSize = CGSize(width: 720, height: 1280)

  let pipeline = ScanPipeline()

  init() {
    pipeline.setSink { [weak self] update in
      MainActor.assumeIsolated {
        self?.apply(update)
      }
    }
  }

  /// The rotation AVFoundation says a frame needs to look upright. Pushed in
  /// by the camera controller whenever the device turns.
  func setVideoRotationAngle(_ angle: CGFloat) {
    pipeline.setOrientation(ScanGeometry.visionOrientation(videoRotationAngle: angle))
  }

  /// Snapshots the main-actor-only bits the pipeline needs, so it never has to
  /// hop back for them mid-frame.
  func attach(device: AVCaptureDevice?) {
    pipeline.configure(
      device: device,
      stock: PantryStore.shared.loadAll(),
      store: HouseholdSettings.shared.storeLabel
    )
  }

  /// Stops publishing and returns the pipeline's own list, not the last one
  /// that made it to the main thread — an item registered on the final frame
  /// would otherwise be dropped by the tap that ends the scan.
  func finish() -> [ScanCandidate] {
    pipeline.setSink(nil)
    let final = pipeline.snapshot()
    tagged = final
    return final
  }

  func stop() {
    pipeline.setSink(nil)
  }

  private func apply(_ update: ScanUpdate) {
    if overlays != update.overlays { overlays = update.overlays }
    if tagged != update.tagged { tagged = update.tagged }
    if torchOn != update.torchOn { torchOn = update.torchOn }
    if status != update.status { status = update.status }
    if imageSize != update.imageSize { imageSize = update.imageSize }
  }
}

/// Everything expensive. Confined to the capture queue: `process` is only ever
/// called from the video-data delegate, and async results hop back onto that
/// same queue before touching state.
final class ScanPipeline: @unchecked Sendable {
  static let idleStatus = "Point at your shelf"

  private let queue = DispatchQueue(label: "pantry.scan.frames", qos: .userInitiated)
  private static let ciContext = CIContext(options: [.cacheIntermediates: false])
  private let sinkLock = NSLock()
  private var sink: ((ScanUpdate) -> Void)?
  private var deliveryInFlight = false

  // MARK: capture-queue state

  private var tagged: [ScanCandidate] = []
  private var keys: [String: UUID] = [:]
  private var tracks: [(id: UUID, box: CGRect)] = []
  private var frameTick = 0
  /// How a frame has to be turned to be read upright. Portrait until the
  /// camera controller says otherwise; every Vision pass in this file reads it.
  private var orientation: CGImagePropertyOrientation = .right
  private var imageSize = CGSize(width: 720, height: 1280)
  private var status = idleStatus
  private var lastOverlays: [ScanOverlay] = []
  private var lastRectangles: [CGRect] = []
  /// Detections from the most recent CoreML pass, held between passes.
  private var lastProducts: [GroceryDetector.Detection] = []
  private var refining: Set<String> = []
  private var refineQueue: [(id: UUID, key: String)] = []
  private var silhouetteTries: [UUID: Int] = [:]
  /// The most recent pixel buffer, kept so the refine path can run an
  /// `.accurate` OCR pass on the cropped label region without a network call.
  private var lastPixelBuffer: CVPixelBuffer?
  private var silhouetteBusy = false
  private var torchOn = false
  private var darkStreak = 0
  private var brightStreak = 0
  /// The blur gate. See `ScanSharpness` — the shelf and receipt pipelines share
  /// one implementation so they cannot drift apart.
  private var blurGate = ScanSharpnessGate()
  private var stock: [PantryItem] = []
  private var storeLabel = ""
  private weak var device: AVCaptureDevice?

  /// The camera delivers sample buffers straight onto this queue, so every
  /// frame is already serialized against the pipeline's state.
  var frameQueue: DispatchQueue { queue }

  func setSink(_ sink: ((ScanUpdate) -> Void)?) {
    sinkLock.lock()
    self.sink = sink
    sinkLock.unlock()
  }

  /// Blocks until the frame in flight finishes, which is the point: it is the
  /// only way to be sure nothing registered a moment ago is still in transit.
  func snapshot() -> [ScanCandidate] {
    queue.sync { tagged }
  }

  func setOrientation(_ orientation: CGImagePropertyOrientation) {
    queue.async { self.orientation = orientation }
  }

  func configure(device: AVCaptureDevice?, stock: [PantryItem], store: String) {
    queue.async {
      self.device = device
      if self.stock.isEmpty { self.stock = stock }
      self.storeLabel = store
    }
  }

  // MARK: - Frame entry point

  /// Called on the capture queue. `alwaysDiscardsLateVideoFrames` provides the
  /// backpressure: while this runs, incoming frames are dropped rather than
  /// queued, so the scanner can never fall behind and stall.
  func process(_ pixel: CVPixelBuffer) {
    frameTick += 1
    if frameTick % 3 == 1 { updateTorch(luma: Self.luma(of: pixel)) }
    guard !blurGate.tooBlurredToRead(pixel) else {
      // Marks stay where they are; this frame just is not worth reading.
      publish()
      return
    }
    let wantRectangles = frameTick % 3 == 0
    // The detector is a whole-frame CoreML pass, far and away the most
    // expensive thing in this function. Every other frame keeps it well ahead
    // of a hand moving a jar while halving its share of the capture queue;
    // between passes the previous detections stand, exactly as rectangles do.
    let wantProducts = GroceryDetector.isAvailable && frameTick % 2 == 0
    var detected = Self.detect(
      pixel, orientation: orientation,
      includeRectangles: wantRectangles, includeProducts: wantProducts)
    if detected.orientedSize.width > 1 { imageSize = detected.orientedSize }
    if wantRectangles { lastRectangles = detected.packages }
    if wantProducts { lastProducts = detected.products } else { detected.products = lastProducts }
    lastPixelBuffer = pixel

    for id in apply(detected) { silhouetteTries[id] = 0 }
    dispatchSilhouettes(from: pixel)
    publish()
  }

  // MARK: - Vision

  private struct Detected {
    var texts: [OCRSpan] = []
    var codes: [(code: String, box: CGRect)] = []
    var packages: [CGRect] = []
    /// Grocery product detections from a CoreML object detector, when one is
    /// bundled. Each carries a label and a bounding box, like OCR but driven
    /// by visual appearance rather than readable text.
    var products: [GroceryDetector.Detection] = []
    var orientedSize: CGSize = .zero
  }

  /// One `.fast` text pass plus barcodes plus, when the caller asks for it, a
  /// CoreML object detection pass that recognises grocery products by
  /// appearance — the Penn State / Amazon Fresh approach: one inference finds
  /// every product in the shot, including items with no readable label.
  private static func detect(
    _ pixel: CVPixelBuffer,
    orientation: CGImagePropertyOrientation,
    includeRectangles: Bool,
    includeProducts: Bool
  ) -> Detected {
    let text = VNRecognizeTextRequest()
    text.recognitionLevel = .fast
    // Off on purpose, and `customWords` is therefore left off too rather than
    // set and ignored. Vision only consults the custom vocabulary while
    // language correction is running, so assigning the lexicon here did
    // nothing at all — a dead line that read as load-bearing, and would have
    // been "fixed" by turning correction on, which costs per-frame time in the
    // one pass that runs on every frame. The hints do apply where they are
    // worth paying for: `accurateRead` on the label crop, which is the pass
    // that exists to rescue a fast misread.
    text.usesLanguageCorrection = false
    text.minimumTextHeight = 0.02
    text.recognitionLanguages = OnDeviceLexicon.recognitionLanguages

    let barcode = VNDetectBarcodesRequest()
    barcode.symbologies = BarcodeCodec.visionSymbologies

    var requests: [VNRequest] = [text, barcode]
    var rectangles: VNDetectRectanglesRequest?
    var contours: VNDetectContoursRequest?
    if includeRectangles {
      let request = VNDetectRectanglesRequest()
      request.minimumAspectRatio = 0.22
      request.maximumAspectRatio = 1.6
      request.minimumSize = 0.055
      request.maximumObservations = 8
      request.quadratureTolerance = 22
      request.minimumConfidence = 0.45
      rectangles = request
      requests.append(request)

      // Contour detection catches curved and irregular packages (cans, bottles,
      // jars) that rectangle detection misses. Runs on the same every-3rd-frame
      // cadence and merges into the packages list.
      let contourRequest = VNDetectContoursRequest()
      contourRequest.contrastAdjustment = 1.0
      contourRequest.maximumImageDimension = 360
      contours = contourRequest
      requests.append(contourRequest)
    }

    let handler = VNImageRequestHandler(
      cvPixelBuffer: pixel, orientation: orientation, options: [:])
    try? handler.perform(requests)

    var out = Detected()
    out.texts = (text.results ?? []).compactMap { obs -> OCRSpan? in
      let options = obs.topCandidates(2).map { ($0.string, Double($0.confidence)) }
      guard let best = OnDeviceIdentity.pickBestOCR(options) else { return nil }
      return OCRSpan(text: best.text, box: obs.boundingBox, confidence: best.confidence)
    }
    out.codes = (barcode.results ?? []).compactMap { obs -> (String, CGRect)? in
      guard let value = BarcodeCodec.payload(obs.payloadStringValue),
        BarcodeCodec.isReliableGrocery(value)
      else { return nil }
      // Canonicalise here, where the symbology is still known. Eight digits on
      // their own cannot say whether they are a UPC-E to expand or an EAN-8 to
      // leave alone, and the two are different products.
      return (BarcodeCodec.canonical(value, symbology: obs.symbology), obs.boundingBox)
    }
    out.packages = (rectangles?.results ?? []).compactMap { obs in
      ScanClustering.isPackageSized(obs.boundingBox) ? obs.boundingBox : nil
    }
    // Merge contour-detected package boundaries. Contours catch curved items
    // (cans, bottles, jars) that rectangles miss. We take the bounding box of
    // each top-level contour and filter by the same package-size heuristic.
    if let contourResults = contours?.results as? [VNContoursObservation] {
      for observation in contourResults {
        // Each VNContoursObservation holds a tree of contours; the top-level
        // ones are the object outlines. Their points are already in Vision's
        // normalized space (origin bottom-left), same as `boundingBox`.
        //
        // Bounded and measured from the points rather than from
        // `normalizedPath`. A cluttered shelf yields hundreds of contours, and
        // asking each for a path built a CGPath per contour purely to read its
        // bounding box — hundreds of allocations per pass, on the capture
        // queue, for a number that is a min/max over the points.
        for contour in observation.topLevelContours.prefix(Self.maxContoursPerFrame) {
          guard let box = Self.bounds(of: contour) else { continue }
          // Cheap test first: most contours are specks or span the whole frame,
          // and neither is a package. Rejecting those before the overlap scan
          // keeps it off the quadratic path.
          guard ScanClustering.isPackageSized(box) else { continue }
          // Skip contours that already overlap a package found by rectangles or
          // by an earlier contour.
          if out.packages.contains(where: { ScanClustering.iou($0, box) > 0.3 }) { continue }
          out.packages.append(box)
        }
      }
    }
    // CoreML object detection: one pass, all products in the frame.
    // No-op when no detector model is bundled.
    if includeProducts {
      out.products = GroceryDetector.detect(pixel: pixel, orientation: orientation)
    }
    out.orientedSize = ScanGeometry.orientedSize(of: pixel, orientation: orientation)
    return out
  }

  /// Contours past this are ignored. Package outlines come out near the front
  /// of the list; the tail is texture, print and shelf edging.
  private static let maxContoursPerFrame = 96

  /// A contour's bounding box, straight from its points.
  private static func bounds(of contour: VNContour) -> CGRect? {
    let points = contour.normalizedPoints
    guard let first = points.first else { return nil }
    var minX = first.x
    var maxX = first.x
    var minY = first.y
    var maxY = first.y
    for point in points.dropFirst() {
      minX = min(minX, point.x)
      maxX = max(maxX, point.x)
      minY = min(minY, point.y)
      maxY = max(maxY, point.y)
    }
    return CGRect(
      x: CGFloat(minX), y: CGFloat(minY),
      width: CGFloat(maxX - minX), height: CGFloat(maxY - minY))
  }

  /// One-off `.accurate` OCR pass on the label crop, used by the refine path
  /// to rescue borderline `.fast` reads before hitting the network. Cheap
  /// because it only covers the label, not the whole frame. Returns the best
  /// readable line, or nil if accurate OCR did not improve on `.fast`.
  private static func accurateRead(_ cgImage: CGImage) -> String? {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = OnDeviceLexicon.recognitionLanguages
    request.customWords = OnDeviceLexicon.ocrHints

    let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return nil
    }
    let candidates = (request.results ?? []).compactMap { obs -> (text: String, confidence: Double)? in
      let options = obs.topCandidates(3).map { ($0.string, Double($0.confidence)) }
      return OnDeviceIdentity.pickBestOCR(options)
    }
    guard let best = candidates.max(by: { $0.confidence < $1.confidence }) else { return nil }
    return best.text
  }

  // MARK: - Per-frame reconciliation

  /// Reconciles one frame against what is already registered and returns the
  /// ids registered on this frame. Every readable label in the frame is handled
  /// in the same pass — nothing waits its turn.
  private func apply(_ detected: Detected) -> [UUID] {
    let clusters = ScanClustering.labels(from: detected.texts)
    var overlays: [ScanOverlay] = []
    var claimed: [CGRect] = []
    var registered: [UUID] = []
    var seenThisFrame: [String: [CGRect]] = [:]

    // Barcodes lock on sight. A symbology that passes its own check digit does
    // not need a second frame to agree with it.
    for item in detected.codes {
      let key = "bc:\(BarcodeCodec.canonical(item.code))"
      seenThisFrame[key, default: []].append(item.box)
      if let id = keys[key] {
        touch(id, box: item.box)
        claimed.append(item.box)
        if let known = tagged.first(where: { $0.id == id }) { claimed.append(known.box) }
        continue
      }
      let nearby = ScanClustering.nearestInColumn(to: item.box, in: clusters)
      let text = ScanClustering.usableIdentityText(nearby?.text ?? "")
      let box = nearby.map { $0.box.union(item.box) } ?? item.box
      claimed.append(box)
      // The title may already have registered this jar a frame or two ago.
      if let id = matchRegistered(key: "", text: text, box: box) {
        touch(id, box: box)
        attachBarcode(id, code: item.code, key: key)
        continue
      }
      if let candidate = register(
        text: text, confidence: nearby?.confidence ?? 1, box: box, barcode: item.code, key: key)
      {
        registered.append(candidate.id)
      }
    }

    for cluster in clusters {
      if claimed.contains(where: { ScanClustering.iou($0, cluster.box) > 0.2 }) { continue }
      let text = ScanClustering.usableIdentityText(cluster.text)
      let key = PantryStore.normalize(text)

      if let id = matchRegistered(key: key, text: text, box: cluster.box) {
        touch(id, box: cluster.box)
        adoptTitle(id, text: text, confidence: cluster.confidence, key: key)
        claimed.append(cluster.box)
        if !key.isEmpty { seenThisFrame[key, default: []].append(cluster.box) }
        continue
      }
      guard Self.registerable(text, confidence: cluster.confidence),
        ScanClustering.isLabelSized(cluster.box)
      else {
        overlays.append(
          ScanOverlay(
            id: trackID(for: cluster.box),
            box: cluster.box,
            tagged: false,
            label: ScanClustering.displayLabel(cluster.text)
          ))
        continue
      }
      let code = overlappingCode(for: cluster.box, in: detected.codes)
      // The code beside this title may already own a row. Name that row instead
      // of starting a second one for the same package.
      if let code, let id = keys["bc:\(BarcodeCodec.canonical(code))"] {
        touch(id, box: cluster.box)
        adoptTitle(id, text: text, confidence: cluster.confidence, key: key)
        claimed.append(cluster.box)
        continue
      }
      if let candidate = register(
        text: text, confidence: cluster.confidence, box: cluster.box, barcode: code, key: key)
      {
        registered.append(candidate.id)
        claimed.append(cluster.box)
        seenThisFrame[key, default: []].append(cluster.box)
      }
    }

    // CoreML product detections: register items the detector recognised by
    // appearance that OCR and barcodes did not already claim. This is the
    // path that handles produce, worn labels, and foreign-language packaging
    // — anything with no readable text. No-op when no detector model is bundled.
    for product in detected.products {
      // Skip if this region was already claimed by a barcode or OCR label.
      if claimed.contains(where: { ScanClustering.iou($0, product.box) > 0.2 }) { continue }
      if tagged.contains(where: { ScanClustering.iou($0.box, product.box) > 0.2 }) { continue }
      // Skip if already registered from a previous frame.
      let key = "det:\(PantryStore.normalize(product.rawLabel))"
      if let id = keys[key] {
        touch(id, box: product.box)
        claimed.append(product.box)
        continue
      }
      let candidate = register(
        text: product.label,
        // Appearance alone never clears the identity gate: the detector knows
        // "ketchup", not whose ketchup. The name goes on screen and the item
        // arrives in review unticked for the user to confirm.
        confidence: min(product.confidence, ConfidenceGate.required - 0.01),
        box: product.box,
        barcode: nil,
        key: key,
        parseAsOCR: false
      )
      if let candidate {
        registered.append(candidate.id)
        claimed.append(product.box)
        seenThisFrame[key, default: []].append(product.box)
      }
    }

    // Packages with no readable title stay red so it is obvious what was missed.
    for box in lastRectangles {
      if claimed.contains(where: { ScanClustering.samePackage($0, box) }) { continue }
      if tagged.contains(where: { ScanClustering.samePackage($0.box, box) }) { continue }
      if overlays.contains(where: { ScanClustering.samePackage($0.box, box) }) { continue }
      overlays.append(ScanOverlay(id: trackID(for: box), box: box, tagged: false, label: ""))
    }

    // Two of the same jar in one shot is a quantity, not a second row.
    for (key, boxes) in seenThisFrame where boxes.count > 1 {
      guard let id = keys[key], let index = tagged.firstIndex(where: { $0.id == id }) else {
        continue
      }
      let distinct = spatiallyDistinct(boxes)
      if distinct > tagged[index].count { tagged[index].count = distinct }
    }

    tracks = overlays.map { ($0.id, $0.box) }
    lastOverlays = overlays
    if tagged.isEmpty {
      status = overlays.isEmpty ? Self.idleStatus : "Move a little closer to the label"
    }
    return registered
  }

  private func matchRegistered(key: String, text: String, box: CGRect) -> UUID? {
    if !key.isEmpty, let id = keys[key] { return id }
    if let hit = tagged.first(where: { ScanClustering.iou($0.box, box) > 0.35 }) { return hit.id }
    // A barcode-only lock is still nameless. A title in the same column belongs
    // to it rather than to a second row for the same jar.
    if let waiting = tagged.first(where: {
      $0.ocrText.isEmpty && $0.barcode != nil
        && ScanClustering.neighborScore(anchor: $0.box, other: box) > 0
    }) {
      return waiting.id
    }
    guard !text.isEmpty else { return nil }
    return tagged.first { ScanClustering.textAgrees($0.ocrText, text) }?.id
  }

  private func attachBarcode(_ id: UUID, code: String, key: String) {
    keys[key] = id
    guard let index = tagged.firstIndex(where: { $0.id == id }) else { return }
    guard tagged[index].barcode == nil else { return }
    tagged[index].barcode = BarcodeCodec.canonical(code)
    tagged[index].fingerprint = key
    if tagged[index].identityConfidence < ConfidenceGate.required {
      refine(tagged[index], key: key)
    }
  }

  /// Puts a real name on a jar that locked from its barcode alone.
  private func adoptTitle(_ id: UUID, text: String, confidence: Double, key: String) {
    guard !text.isEmpty, let index = tagged.firstIndex(where: { $0.id == id }),
      tagged[index].ocrText.isEmpty,
      Self.registerable(text, confidence: confidence)
    else { return }
    let parsed = OnDeviceIdentity.parse(ocr: text, ocrConfidence: confidence, store: storeLabel)
    tagged[index].ocrText = text
    if tagged[index].identityConfidence < ConfidenceGate.required {
      tagged[index].product = parsed?.product ?? text
      tagged[index].brand = parsed?.brand ?? tagged[index].brand
      tagged[index].identityConfidence = parsed?.identityConfidence ?? confidence
      status = tagged[index].displayName
    }
    if !key.isEmpty, keys[key] == nil { keys[key] = id }
  }

  /// The instant-lock rule. One readable frame is enough — there is no
  /// hold-still window and no second-frame agreement — but a lone word has to
  /// look like a real product name, or the shelf fills with packaging noise.
  static func registerable(_ text: String, confidence: Double) -> Bool {
    guard text.count >= 4, confidence >= 0.3 else { return false }
    if text.split(whereSeparator: \.isWhitespace).count >= 2 { return true }
    if OnDeviceIdentity.hasKnownBrand(text) || OnDeviceIdentity.looksLikeKnownFood(text) { return true }
    // A single unknown word that is long enough to be a real brand or product
    // name (e.g. "Nutella", "Sriracha") should not be silently dropped — it
    // registers below the gate and gets refined via the catalog/OpenFoodFacts.
    // But common packaging adjectives ("PREMIUM", "SELECT", "NATURAL") are
    // noise, not names, so they stay rejected.
    if text.count >= 6, text.contains(where: { "aeiouAEIOU".contains($0) }),
      !packagingNoise.contains(text.lowercased())
    {
      return true
    }
    return false
  }

  /// Single words that appear on packaging but are adjectives, not product or
  /// brand names. Allowing these through would fill the shelf with noise rows.
  private static let packagingNoise: Set<String> = [
    "premium", "select", "natural", "classic", "original", "traditional",
    "organic", "gourmet", "artisan", "homestyle", "country", "golden",
    "signature", "essential", "everyday", "family", "value", "bulk",
    "jumbo", "large", "small", "mini", "mega", "super", "extra", "ultra",
    "pure", "fresh", "wild", "free", "best", "real", "true", "whole",
    "light", "dark", "white", "green", "red", "blue", "black",
  ]

  @discardableResult
  private func register(
    text: String,
    confidence: Double,
    box: CGRect,
    barcode: String?,
    key: String,
    parseAsOCR: Bool = true
  ) -> ScanCandidate? {
    // Detector labels are class names, not scanned text. Running them through
    // the OCR parser would let brand extraction invent a brand out of a word
    // the camera never actually read.
    let parsed =
      parseAsOCR
      ? OnDeviceIdentity.parse(ocr: text, ocrConfidence: confidence, store: storeLabel) : nil
    var brand = parsed?.brand ?? ""
    var product = parsed?.product ?? text
    var identity = parsed?.identityConfidence ?? confidence
    var fill: Double?
    var code = barcode

    if let barcode, let known = PantryStore.shared.peekBarcodeProduct(barcode: barcode) {
      brand = known.brand ?? brand
      product = known.name
      identity = ConfidenceGate.required
    } else if let stocked = ScanStock.match(ocr: text, parsed: parsed, barcode: barcode, in: stock) {
      brand = stocked.brand ?? brand
      product = stocked.name
      identity = ConfidenceGate.required
      fill = stocked.fillFraction
      code = code ?? stocked.barcode
    }

    if product.isEmpty {
      guard let code else { return nil }
      // A barcode that passed check-digit validation is a reliable identity
      // even when no database knows its name. The user can rename it in the
      // review sheet, and the refine path will still try to look it up.
      product = "Code \(BarcodeCodec.canonical(code).suffix(5))"
      if BarcodeCodec.isReliableGrocery(code) {
        identity = ConfidenceGate.required
      } else {
        identity = min(identity, 0.5)
      }
    }

    let resolvedKey = key.isEmpty ? PantryStore.normalize(product) : key
    guard !resolvedKey.isEmpty else { return nil }
    if let existing = keys[resolvedKey] {
      touch(existing, box: box)
      return nil
    }

    let candidate = ScanCandidate(
      id: UUID(),
      fingerprint: ScanCandidate.fingerprint(
        brand: brand, product: product, ocr: text, barcode: code),
      brand: brand,
      product: product,
      ocrText: text,
      box: box,
      tagged: true,
      identityConfidence: identity,
      fillFraction: fill,
      barcode: code.map { BarcodeCodec.canonical($0) }
    )
    tagged.append(candidate)
    keys[resolvedKey] = candidate.id
    status = candidate.displayName
    if identity < ConfidenceGate.required { refine(candidate, key: resolvedKey) }
    return candidate
  }

  private func touch(_ id: UUID, box: CGRect) {
    guard let index = tagged.firstIndex(where: { $0.id == id }) else { return }
    // Once the cut-out exists the mark is pinned where the item actually was.
    // It stays there when the item leaves the frame, which is the whole point.
    guard tagged[index].silhouette == nil else { return }
    tagged[index].box = blend(tagged[index].box, box, t: 0.35)
  }

  private func spatiallyDistinct(_ boxes: [CGRect]) -> Int {
    var kept: [CGRect] = []
    for box in boxes where !kept.contains(where: { ScanClustering.iou($0, box) > 0.05 }) {
      kept.append(box)
    }
    return max(1, kept.count)
  }

  private func overlappingCode(for box: CGRect, in codes: [(code: String, box: CGRect)]) -> String? {
    var best: (String, CGFloat)?
    for item in codes {
      let score = ScanClustering.neighborScore(anchor: box, other: item.box)
      guard score > 0 else { continue }
      if let current = best, score <= current.1 { continue }
      best = (item.code, score)
    }
    return best?.0
  }

  private func trackID(for box: CGRect) -> UUID {
    var best: (id: UUID, score: CGFloat)?
    for track in tracks {
      let score = ScanClustering.trackScore(track.box, box)
      guard score > 0.28 else { continue }
      if let current = best, score <= current.score { continue }
      best = (track.id, score)
    }
    return best?.id ?? UUID()
  }

  // MARK: - Name refinement

  /// The green mark is already on screen; this only improves the wording.
  private func refine(_ candidate: ScanCandidate, key: String) {
    guard !refining.contains(key), !refineQueue.contains(where: { $0.key == key }) else { return }
    guard refining.count < 4 else {
      refineQueue.append((candidate.id, key))
      return
    }
    refining.insert(key)
    let id = candidate.id
    let barcode = candidate.barcode
    let ocr = candidate.ocrText
    let brand = candidate.brand
    let store = storeLabel
    // Cut the label out here, on the capture queue, while this frame is
    // certainly the one the box was measured against. Doing it now rather than
    // inside the task also releases the frame: holding a pixel buffer across a
    // five-second network call keeps a slot out of the camera's pool, and the
    // pool is what `alwaysDiscardsLateVideoFrames` recycles to stay live.
    let box = candidate.box
    let crop = lastPixelBuffer.flatMap {
      ScanCrop.cgImage(from: $0, cropping: box, orientation: orientation)
    }
    Task.detached(priority: .utility) { [weak self] in
      var found: (product: String, brand: String?, confidence: Double)?

      // Tier 1: accurate OCR on the cropped label region. Cheaper than a
      // network call and often rescues a `.fast` misread that fell below the
      // gate — ".fast" Ketchap → ".accurate" Ketchup.
      if found == nil, !ocr.isEmpty, let crop {
        if let accurateText = Self.accurateRead(crop) {
          let parsed = OnDeviceIdentity.parse(ocr: accurateText, ocrConfidence: 1, store: store)
          if let parsed, parsed.identityConfidence >= ConfidenceGate.required {
            found = (parsed.product, parsed.brand, parsed.identityConfidence)
          }
        }
      }

      // Tier 1b: has this exact product been scanned before? Nearest-neighbour
      // on a Vision feature print, against identities the pipeline already
      // resolved. This is the path that handles the jar turned label-inwards,
      // the punnet with no barcode, and the import whose text Vision cannot
      // read — no network, no model, and it only knows what this pantry taught
      // it.
      if found == nil, let crop, let seen = await VisualProductMemory.shared.match(crop) {
        // Strong evidence, but not proof: two jars can look alike, and an
        // allergen filter reads whatever lands in the pantry. It arrives named
        // and unticked for the user to confirm.
        found = (seen.product, seen.brand.nilIfEmpty, ConfidenceGate.required - 0.01)
      }

      // Tier 1c: the bundled image classifier, when a photo-trained one ships.
      // Identifies by appearance with no prior sighting, where the visual
      // memory needs one. No-op otherwise — see GroceryClassifier.
      if found == nil, let crop, GroceryClassifier.isAvailable {
        if let classification = GroceryClassifier.classify(crop: crop) {
          // A better name than the raw OCR, but not proof of identity — the
          // classifier cannot tell one brand of ketchup from another, so this
          // stays below the gate and the user confirms it in review.
          found = (
            classification.label, nil,
            min(classification.confidence, ConfidenceGate.required - 0.01)
          )
        }
      }

      // Tier 2: barcode lookup (Open Food Facts → UPCitemdb fallback).
      if found == nil, let barcode,
        let hit = await PantryStore.shared.lookupBarcodeProduct(barcode: barcode, timeout: 5)
      {
        found = (hit.name, hit.brand, ConfidenceGate.required)
      }

      // Tier 3: text search against Open Food Facts.
      if found == nil, !ocr.isEmpty {
        let parsed = OnDeviceIdentity.parse(ocr: ocr, ocrConfidence: 1, store: store)
        let query = OnDeviceIdentity.catalogQuery(parsed: parsed, ocr: ocr)
        if query.count >= 3,
          let hit = await OpenFoodFacts.search(
            query: query, store: store, knownBrand: brand, timeout: 3)
        {
          found = (hit.name, hit.brand, ConfidenceGate.required)
        }
      }
      // Learn the look of anything the catalog settled, so the next sighting
      // needs neither a readable label nor the network. Only settled
      // identities: a guess remembered is a guess repeated.
      if let found, let crop, found.confidence >= ConfidenceGate.required {
        await VisualProductMemory.shared.remember(
          crop, product: found.product, brand: found.brand ?? "", barcode: barcode)
      }
      self?.finishRefine(id: id, key: key, found: found)
    }
  }

  private func finishRefine(
    id: UUID, key: String, found: (product: String, brand: String?, confidence: Double)?
  ) {
    queue.async {
      self.refining.remove(key)
      defer { self.drainRefineQueue() }
      guard let found, let index = self.tagged.firstIndex(where: { $0.id == id }) else { return }
      self.tagged[index].product = found.product
      if let brand = found.brand?.nilIfEmpty { self.tagged[index].brand = brand }
      // Never walk a confidence backwards: a later tier that is less sure than
      // what the item already had should not un-tick it.
      self.tagged[index].identityConfidence = max(
        self.tagged[index].identityConfidence, found.confidence)
      self.publish(force: true)
    }
  }

  /// Lookups are capped at four at a time, so anything registered during a busy
  /// stretch waits here rather than never being looked up at all.
  private func drainRefineQueue() {
    while refining.count < 4, !refineQueue.isEmpty {
      let next = refineQueue.removeFirst()
      guard let candidate = tagged.first(where: { $0.id == next.id }),
        candidate.identityConfidence < ConfidenceGate.required
      else { continue }
      refine(candidate, key: next.key)
    }
  }

  // MARK: - Silhouettes

  private func dispatchSilhouettes(from pixel: CVPixelBuffer) {
    guard !silhouetteBusy, !silhouetteTries.isEmpty else { return }
    let wanted = silhouetteTries.keys.prefix(4).compactMap { id -> (id: UUID, box: CGRect)? in
      guard let item = tagged.first(where: { $0.id == id }) else { return nil }
      return (id, item.box)
    }
    guard !wanted.isEmpty,
      let scene = ScanSilhouetteMaker.scene(from: pixel, orientation: orientation)
    else { return }
    silhouetteBusy = true
    let job = ScanSilhouetteJob(scene: scene, requests: Array(wanted))
    ScanSilhouetteMaker.queue.async { [weak self] in
      let cuts = ScanSilhouetteMaker.silhouettes(for: job)
      self?.finishSilhouettes(asked: job.requests.map(\.id), cuts: cuts)
    }
  }

  private func finishSilhouettes(asked: [UUID], cuts: [(id: UUID, silhouette: ScanSilhouette)]) {
    queue.async {
      self.silhouetteBusy = false
      let done = Set(cuts.map(\.id))
      for cut in cuts {
        self.silhouetteTries.removeValue(forKey: cut.id)
        guard let index = self.tagged.firstIndex(where: { $0.id == cut.id }) else { continue }
        self.tagged[index].silhouette = cut.silhouette
      }
      // Segmentation misses on a blurred or half-framed shot. Give it a couple
      // more frames before settling for the plain bracket.
      for id in asked where !done.contains(id) {
        let tries = (self.silhouetteTries[id] ?? 0) + 1
        self.silhouetteTries[id] = tries >= 3 ? nil : tries
      }
      if !cuts.isEmpty { self.publish(force: true) }
    }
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

    let update = ScanUpdate(
      overlays: lastOverlays,
      tagged: tagged,
      status: status,
      torchOn: torchOn,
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

  // MARK: - Torch

  private func updateTorch(luma: Double) {
    if torchOn {
      brightStreak = luma > 0.62 ? brightStreak + 1 : 0
    } else if luma < 0.18 {
      darkStreak += 1
    } else {
      darkStreak = 0
    }
    let shouldTorch = torchOn ? brightStreak < 8 : darkStreak >= 3
    guard shouldTorch != torchOn, let device, device.hasTorch else { return }
    do {
      try device.lockForConfiguration()
      if shouldTorch {
        try device.setTorchModeOn(level: 0.55)
      } else {
        device.torchMode = .off
      }
      device.unlockForConfiguration()
      torchOn = shouldTorch
      // Both counters, both directions. Each streak counts evidence *against*
      // the state it is now in, so carrying either across a transition is
      // stale evidence: `brightStreak` was only ever zeroed on a dim frame
      // while the torch was on, so walking from a bright room into a dark
      // cupboard arrived with a streak already past 8 and the torch switched
      // itself straight back off. `darkStreak` had the mirror problem — it kept
      // its ≥3 through the whole lit period and re-armed the torch instantly.
      brightStreak = 0
      darkStreak = 0
    } catch {}
  }

  private func blend(_ a: CGRect, _ b: CGRect, t: CGFloat) -> CGRect {
    CGRect(
      x: a.origin.x + (b.origin.x - a.origin.x) * t,
      y: a.origin.y + (b.origin.y - a.origin.y) * t,
      width: a.width + (b.width - a.width) * t,
      height: a.height + (b.height - a.height) * t
    )
  }

  private static func luma(of pixel: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pixel, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
    let format = CVPixelBufferGetPixelFormatType(pixel)
    let isYUV =
      format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    if isYUV {
      let width = CVPixelBufferGetWidthOfPlane(pixel, 0)
      let height = CVPixelBufferGetHeightOfPlane(pixel, 0)
      let bytes = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0) else { return 1 }
      var total: Double = 0
      var count = 0
      let step = max(16, width / 24)
      for y in stride(from: 0, to: height, by: step) {
        for x in stride(from: 0, to: width, by: step) {
          total += Double(base.advanced(by: y * bytes + x).load(as: UInt8.self))
          count += 1
        }
      }
      guard count > 0 else { return 1 }
      let peak: Double = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 235 : 255
      return (total / Double(count)) / peak
    }
    let width = CVPixelBufferGetWidth(pixel)
    let height = CVPixelBufferGetHeight(pixel)
    guard let base = CVPixelBufferGetBaseAddress(pixel) else { return 1 }
    let bytes = CVPixelBufferGetBytesPerRow(pixel)
    var total: Double = 0
    var count = 0
    let step = max(16, width / 24)
    for y in stride(from: 0, to: height, by: step) {
      for x in stride(from: 0, to: width, by: step) {
        let ptr = base.advanced(by: y * bytes + x * 4)
        let b = Double(ptr.load(as: UInt8.self))
        let g = Double(ptr.advanced(by: 1).load(as: UInt8.self))
        let r = Double(ptr.advanced(by: 2).load(as: UInt8.self))
        total += 0.2126 * r + 0.7152 * g + 0.0722 * b
        count += 1
      }
    }
    guard count > 0 else { return 1 }
    return (total / Double(count)) / 255
  }
}
