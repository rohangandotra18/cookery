import CoreGraphics
import Foundation
import Vision

/// Reads a shelf photo on the phone: codes, words and package outlines, in
/// one pass over one decode of the pixels.
///
/// The point of doing all three in a single `VNImageRequestHandler` is not
/// speed, though it is faster. It is that every observation comes back in the
/// *same* normalized coordinate space, so a barcode can be joined to the
/// label above it by geometry alone. Run separately — the way the live
/// scanner reads codes through `AVCaptureMetadataOutput` — the two results
/// have nothing in common to join on.
///
/// What this replaces: a `POST /scan` where a vision model was asked to read
/// the wording off each package, followed by up to ten more model calls to
/// put a box round each thing it named (`groundItems` in
/// `server/worker/src/scan.js`). Eleven round trips, against the same
/// measurement that moved receipts on-device — Vision reads printed text the
/// vision models cannot, 100% of lines against 41%
/// (`scripts/receipt_bench.py`). The Worker still does what it is good at:
/// turning a GTIN or a label into a catalogue item.
///
/// A model is still the right answer for a package with no legible print and
/// no visible code — naming a jar from its shape is not OCR's job — so this
/// reports what it found and leaves that fallback to the caller.
enum ShelfFrameReader {
  /// One frame's raw evidence, before it is joined.
  struct Frame: Equatable, Sendable {
    var text: [OCRSpan]
    var barcodes: [BarcodeSight]
    /// Rough package outlines. Saliency is the cheapest source of these and
    /// the least trustworthy, which is why `ShelfFusion` treats them as a
    /// hint and never as the truth.
    var packages: [CGRect]
  }

  /// How many regions get a second, closer look for a barcode.
  static let rescanCap = 12

  /// Whether what the phone read is worth sending in place of the photo.
  ///
  /// A GTIN settles it alone: a check digit identifies a product more exactly
  /// than any model reading the same package ever will, so one is enough.
  ///
  /// Without one the question is whether the frame was read at all, and a
  /// single label off a whole shelf is the signature of a frame that was not
  /// — glare, distance, packages turned away. Two is the smallest number that
  /// tells "this shelf reads" apart from "one thing happened to be legible",
  /// and being wrong here is cheap in one direction only: too strict spends a
  /// model call that was not needed, too loose sends two rows and silently
  /// drops the rest of the shelf.
  static func worthSending(_ read: [FusedItem]) -> Bool {
    if read.contains(where: { $0.gtin != nil }) { return true }
    return read.filter { $0.catalogQuery.count >= 4 }.count >= 2
  }

  /// Shelf packages, ready for the catalogue.
  ///
  /// Vision's work happens off the main actor — `.accurate` recognition on a
  /// full-resolution shelf photo is real CPU time, and the camera UI is
  /// mid-dismissal when this is called.
  static func read(fromJPEG data: Data, store: String = "") async throws -> [FusedItem] {
    let frame = try await Task.detached(priority: .userInitiated) {
      try scan(data)
    }.value
    return ShelfFusion.fuse(
      text: frame.text, barcodes: frame.barcodes, packages: frame.packages, store: store
    )
  }

  /// The three requests, one handler, one decode of the pixels.
  ///
  /// Orientation is left at Vision's default the way `ReceiptFrameOCR` leaves
  /// it, and for the same reason: `CaptureScannerView` sets
  /// `videoRotationAngle` on the photo connection and `ScanService.jpeg`
  /// redraws through a renderer, so the pixels reaching here are already
  /// upright.
  static func scan(_ data: Data) throws -> Frame {
    let handler = VNImageRequestHandler(data: data, options: [:])

    // Performed one at a time, deliberately.
    //
    // `perform` takes an array and fails the whole array together, and these
    // three requests do not fail together. Text recognition and saliency run
    // on neural networks; barcode decoding is a classical decoder that needs
    // no model at all. A machine that cannot create an inference context —
    // a simulator, an OS that will not load the model — reads every code in
    // the frame and not one word. Joining two signals is worth nothing if
    // either one's failure takes the other down with it, so each gets its
    // own call and is allowed to come back empty.
    var failures: [Error] = []

    let words = textRequest()
    do { try handler.perform([words]) } catch { failures.append(error) }

    let codes = barcodeRequest()
    do { try handler.perform([codes]) } catch { failures.append(error) }

    // Neither kind of identity survived: the frame itself is the problem,
    // and the caller needs to hear that rather than be handed an empty shelf.
    if failures.count == 2, let first = failures.first { throw first }

    // Outlines are decoration. They regroup labels and catch a code printed
    // far from its own name, and a frame without them still scans.
    let saliency = VNGenerateObjectnessBasedSaliencyImageRequest()
    let packages = (try? handler.perform([saliency])) == nil ? [] : outlines(from: saliency)

    let text = spans(from: words)
    var barcodes = sights(from: codes)

    // Codes are small, and a shelf photo is wide. A code that is twelve
    // pixels across in the full frame is most of an inch across once the
    // region round one package is all Vision is looking at, which is the
    // difference between reading it and not. Only packages that came back
    // without a code are worth the second look.
    let missing = ShelfFusion
      .fuse(text: text, barcodes: barcodes, packages: packages)
      .filter { $0.gtin == nil }
      .map(\.box)
      .prefix(rescanCap)
    if !missing.isEmpty {
      barcodes = merged(barcodes + rescanBarcodes(with: handler, regions: Array(missing)))
    }

    return Frame(text: text, barcodes: barcodes, packages: packages)
  }

  /// A second barcode pass, one region at a time.
  ///
  /// The classical decoder — revision 1 — reports an observation's box in
  /// the whole image's coordinates even when `regionOfInterest` narrows what
  /// it looks at. The model-backed revisions report it normalized to the
  /// region itself. Measured here: the same code sitting at x 0.58 of the
  /// frame comes back at x 0.17 under a half-frame region on revision 4, and
  /// unchanged on revision 1. So model results are mapped back into image
  /// space before they drop in beside the first pass — unmapped, a
  /// rescan-found code lands inside a different package's column and hands
  /// its GTIN to the wrong label.
  static func rescanBarcodes(
    with handler: VNImageRequestHandler,
    regions: [CGRect]
  ) -> [BarcodeSight] {
    var extra: [BarcodeSight] = []

    for region in regions {
      let request = barcodeRequest()
      // A little slack: a code near the edge of a package outline is often
      // half outside it.
      request.regionOfInterest =
        region
        .insetBy(dx: -0.02, dy: -0.02)
        .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      guard !request.regionOfInterest.isNull, !request.regionOfInterest.isEmpty else { continue }
      guard (try? handler.perform([request])) != nil else { continue }
      let roi = request.regionOfInterest
      extra += sights(from: request) { box in
        request.revision == 1
          ? box
          : CGRect(
            x: roi.minX + box.minX * roi.width,
            y: roi.minY + box.minY * roi.height,
            width: box.width * roi.width,
            height: box.height * roi.height)
      }
    }
    return extra
  }

  // MARK: - Requests

  private static func textRequest() -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    // A label is brand names and product words, not prose. Correction
    // "fixes" exactly those into different words — the same reason receipts
    // turn it off. `LabelText.ocrVariants` repairs the 0/O and 1/I swaps
    // this leaves behind, downstream, where a wrong guess is recoverable.
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ScanLexicon.recognitionLanguages
    // Vision ignores text below 1/32 of frame height by default. On a shelf
    // shot that is most of the print on most of the packages.
    request.minimumTextHeight = 0.012
    return request
  }

  private static func barcodeRequest() -> VNDetectBarcodesRequest {
    let request = VNDetectBarcodesRequest()
    // Revision before symbologies: which symbologies exist is a property of
    // the revision, and `supportedSymbologies()` answers for whichever one is
    // set when it is asked.
    if let revision = workingBarcodeRevision { request.revision = revision }
    // Ask for what this OS build actually supports, the way the live scanner
    // filters `metadataObjectTypes`: setting an unsupported symbology throws
    // and would take the whole pass down with it.
    if let supported = try? request.supportedSymbologies() {
      let wanted = Set(BarcodeCodec.visionSymbologies)
      request.symbologies = supported.filter { wanted.contains($0) }
    }
    return request
  }

  /// The newest barcode revision this machine can actually run, or nil if it
  /// can run none.
  ///
  /// Vision's barcode detector became model-backed, and that model does not
  /// load everywhere. Measured on the simulators here: revisions 2, 3 and 4
  /// all answer `Could not create inference context` (`com.apple.Vision`
  /// error 9), while revision 1 — the classical decoder, no model, no
  /// inference context — reads a Code 128 correctly.
  ///
  /// So the revision is chosen by asking, newest first, rather than assumed.
  /// A device that can run the model still gets the model; a machine that
  /// cannot falls back to a decoder that needs nothing, instead of reporting
  /// a shelf with no barcodes on it. Probed once and remembered: the answer
  /// is a property of the OS build, not of the frame.
  static let workingBarcodeRevision: Int? = {
    guard
      let context = CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
      let image = context.makeImage()
    else { return nil }
    for revision in VNDetectBarcodesRequest.supportedRevisions.sorted(by: >) {
      let request = VNDetectBarcodesRequest()
      request.revision = revision
      if (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil {
        return revision
      }
    }
    return nil
  }()

  /// Whether codes can be read here at all. False only where every revision
  /// refuses, which is a broken Vision install rather than an old one.
  static var canReadBarcodes: Bool { workingBarcodeRevision != nil }

  // MARK: - Observations

  static func spans(from request: VNRecognizeTextRequest) -> [OCRSpan] {
    (request.results ?? []).compactMap { observation in
      guard let top = observation.topCandidates(1).first else { return nil }
      let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { return nil }
      return OCRSpan(text: text, box: observation.boundingBox, confidence: Double(top.confidence))
    }
  }

  /// `remap` translates an observation's box into image space first — the
  /// identity for a full-frame pass, the region transform for a rescan.
  static func sights(
    from request: VNDetectBarcodesRequest,
    remap: (CGRect) -> CGRect = { $0 }
  ) -> [BarcodeSight] {
    merged(
      (request.results ?? []).compactMap { observation in
        guard let raw = BarcodeCodec.payload(observation.payloadStringValue) else { return nil }
        return BarcodeSight(
          raw: raw,
          canonical: BarcodeCodec.canonical(raw, symbology: observation.symbology),
          box: usableCodeBox(remap(observation.boundingBox)),
          isReliable: BarcodeCodec.isReliableGrocery(raw, symbology: observation.symbology)
        )
      })
  }

  /// About as tall as a printed barcode is, as a fraction of the frame.
  static let minimumCodeHeight: CGFloat = 0.03

  /// A barcode's box, made into something geometry can be done with.
  ///
  /// The classical decoder reports the *scan line* it read along, not the
  /// printed rectangle — measured on a rendered Code 128, two thousandths of
  /// the frame tall and a quarter of it wide. Against a line every question
  /// downstream is meaningless: nothing contains it, nothing overlaps it, and
  /// three readings of one barcode look like three barcodes stacked in a
  /// column with no area between them.
  ///
  /// So a degenerate box is grown about its own centre. The position it
  /// reports is real; only the height is missing, and a barcode's height is
  /// roughly known. A revision that does report a rectangle is left alone.
  static func usableCodeBox(_ box: CGRect) -> CGRect {
    guard box.height < minimumCodeHeight else { return box }
    return CGRect(
      x: box.minX, y: box.midY - minimumCodeHeight / 2,
      width: box.width, height: minimumCodeHeight)
  }

  /// One sighting per code per package.
  ///
  /// The classical decoder reports a hit per scan line — thirteen identical
  /// payloads for one printed barcode, measured. Left alone each becomes its
  /// own row, and downstream each becomes its own *count*: a jar of olive oil
  /// entering the pantry thirteen times over.
  ///
  /// Merging on the payload alone would be the opposite mistake. Two of the
  /// same product standing side by side are two, and the Worker adds their
  /// quantities on purpose. So identical payloads merge only when their boxes
  /// are the same piece of packaging — which is the question
  /// `ScanClustering.samePackage` already answers.
  static func merged(_ sights: [BarcodeSight]) -> [BarcodeSight] {
    var out: [BarcodeSight] = []
    for sight in sights {
      var joined = sight
      // Folded in transitively, not just against the first overlap: the
      // decoder returns scan lines out of vertical order, so the reading
      // that bridges two earlier clusters can arrive last. Every existing
      // sighting of this code the growing box reaches is the same printed
      // barcode; merging against a single running union in arrival order
      // left one code as several sights — and several rows downstream.
      var changed = true
      while changed {
        changed = false
        for index in out.indices.reversed()
        where out[index].canonical == joined.canonical
          && ScanClustering.samePackage(out[index].box, joined.box) {
          joined.box = joined.box.union(out[index].box)
          out.remove(at: index)
          changed = true
        }
      }
      out.append(joined)
    }
    return out
  }

  static func outlines(from request: VNGenerateObjectnessBasedSaliencyImageRequest) -> [CGRect] {
    guard let observation = request.results?.first as? VNSaliencyImageObservation else { return [] }
    return (observation.salientObjects ?? [])
      .map(\.boundingBox)
      .filter(ScanClustering.isPackageSized)
  }
}
