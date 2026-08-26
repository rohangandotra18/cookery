import CoreGraphics
import CoreImage.CIFilterBuiltins
import Foundation
import Testing
import UIKit
import Vision

@testable import Cookery

/// The scanner's spatial half: wire boxes in, marker rects out.
///
/// The failure mode being defended is quiet and severe — a marker drawn on
/// the wrong jar looks exactly as authoritative as one drawn on the right
/// one — so the arithmetic is pinned with hand-checked numbers rather than
/// round-tripped through itself.
struct ScanBoxDecodingTests {
  @Test func wellFormedBoxBecomesARect() {
    let rect = ScanService.normalizedBox([0.62, 0.11, 0.86, 0.55])
    #expect(rect != nil)
    #expect(abs(rect!.minX - 0.62) < 0.0001)
    #expect(abs(rect!.minY - 0.11) < 0.0001)
    #expect(abs(rect!.width - 0.24) < 0.0001)
    #expect(abs(rect!.height - 0.44) < 0.0001)
  }

  @Test func doubtfulBoxesAreRefused() {
    #expect(ScanService.normalizedBox(nil) == nil)
    #expect(ScanService.normalizedBox([0.1, 0.2, 0.3]) == nil)
    #expect(ScanService.normalizedBox([0.4, 0.4, 0.41, 0.9]) == nil)  // sliver
    #expect(ScanService.normalizedBox([0.9, 0.2, 0.3, 0.8]) == nil)  // inverted
    #expect(ScanService.normalizedBox([Double.nan, 0.2, 0.5, 0.8]) == nil)
  }

  @Test func outOfFrameEdgesAreClampedNotRefused() {
    let rect = ScanService.normalizedBox([-0.05, 0.1, 1.2, 0.9])
    #expect(rect != nil)
    #expect(rect!.minX == 0)
    #expect(rect!.maxX == 1)
  }

  @Test func wireResultCarriesBoxesConfidenceAndOrder() throws {
    let json = """
      {"items":[
        {"name":"ketchup","confidence":0.6,"box":[0.14,0.03,0.38,0.48]},
        {"name":"olive oil","confidence":0.5,"box":[0.62,0.03,0.87,0.44]},
        {"name":"flour","confidence":0.9}
      ],"model":"@cf/moondream/moondream3.1-9B-A2B","ms":3100}
      """
    let result = try #require(ScanService.decodeResult(Data(json.utf8)))
    #expect(result.items.count == 3)
    #expect(result.boxes.count == 2)

    let markers = ScanGeometry.markers(for: result)
    #expect(markers.map(\.name) == ["Ketchup", "Olive oil"])
    // 0.6 meets the review tick bar; 0.5 does not. The dashed stroke on the
    // second marker is how the frame says "this one deserves a look".
    #expect(markers[0].confident)
    #expect(!markers[1].confident)
    #expect(result.detail == "moondream3.1-9B-A2B · 3100 ms")
  }

  @Test func unreadableBodyDecodesToNil() {
    #expect(ScanService.decodeResult(Data("<html>503</html>".utf8)) == nil)
  }
}

struct ScanGeometryTests {
  // A 100×100 image shown aspect-fill in a 50×100 view: scaled 1:1 to cover
  // height, 25 cropped off each side.
  @Test func fillCropsTheWideAxisSymmetrically() {
    let rect = ScanGeometry.fillRect(
      normalized: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
      imageSize: CGSize(width: 100, height: 100),
      viewSize: CGSize(width: 50, height: 100))
    #expect(abs(rect.minX - 0) < 0.0001)
    #expect(abs(rect.minY - 25) < 0.0001)
    #expect(abs(rect.width - 50) < 0.0001)
    #expect(abs(rect.height - 50) < 0.0001)
  }

  // A 4:3 photo (1600×1200) filling a 390×844 phone screen: scale is driven
  // by height (844/1200), and the horizontal middle is what survives.
  @Test func portraitPhoneShowsTheMiddleOfALandscapePhoto() {
    let scale = 844.0 / 1200.0
    let shownWidth = 1600 * scale
    let offsetX = (390 - shownWidth) / 2
    let rect = ScanGeometry.fillRect(
      normalized: CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25),
      imageSize: CGSize(width: 1600, height: 1200),
      viewSize: CGSize(width: 390, height: 844))
    #expect(abs(rect.minX - (0.5 * shownWidth + offsetX)) < 0.001)
    #expect(abs(rect.minY - 422) < 0.001)
    #expect(abs(rect.width - 0.25 * shownWidth) < 0.001)
    #expect(abs(rect.height - 211) < 0.001)
  }

  @Test func degenerateSizesProduceZeroNotCrash() {
    #expect(
      ScanGeometry.fillRect(
        normalized: CGRect(x: 0, y: 0, width: 1, height: 1),
        imageSize: .zero,
        viewSize: CGSize(width: 390, height: 844)) == .zero)
  }

  @Test func offscreenSliversAreNotWorthDrawing() {
    let view = CGSize(width: 390, height: 844)
    // Entirely inside: draw.
    #expect(ScanGeometry.isWorthDrawing(CGRect(x: 40, y: 40, width: 120, height: 90), in: view))
    // Mostly cropped away by the fill: skip.
    #expect(!ScanGeometry.isWorthDrawing(CGRect(x: -200, y: 40, width: 210, height: 90), in: view))
    // Entirely in the cropped strip: skip.
    #expect(!ScanGeometry.isWorthDrawing(CGRect(x: -300, y: 40, width: 80, height: 90), in: view))
  }

  @Test func quantityShowsInTheLabelOnlyPastOne() {
    let one = ScanMarker(
      id: UUID(), name: "Ketchup", quantity: 1, rect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
      confident: true)
    let three = ScanMarker(
      id: UUID(), name: "Eggs", quantity: 3, rect: CGRect(x: 0, y: 0, width: 0.2, height: 0.2),
      confident: true)
    #expect(one.label == "Ketchup")
    #expect(three.label == "Eggs ×3")
  }
}

/// Barcodes and label text joined into shelf rows.
///
/// Every number here is hand-checked in normalized frame coordinates, origin
/// bottom-left, the way Vision reports them. The defended failure is a code
/// landing on the jar next to the one it was printed on: that names the wrong
/// product with a check digit's worth of false authority behind it, which is
/// the one kind of wrong answer this pipeline must never produce.
struct ShelfFusionTests {
  private func word(
    _ text: String, _ x: CGFloat, _ y: CGFloat,
    _ w: CGFloat = 0.18, _ h: CGFloat = 0.05, confidence: Double = 0.8
  ) -> OCRSpan {
    OCRSpan(
      text: text, box: CGRect(x: x, y: y, width: w, height: h), confidence: confidence)
  }

  private func sight(
    _ digits: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 0.10, _ h: CGFloat = 0.03
  ) -> BarcodeSight {
    BarcodeSight(
      raw: digits,
      canonical: BarcodeCodec.canonical(digits),
      box: CGRect(x: x, y: y, width: w, height: h),
      isReliable: BarcodeCodec.isReliableGrocery(digits)
    )
  }

  @Test func codeUnderALabelJoinsThatPackage() {
    let items = ShelfFusion.fuse(
      text: [word("KIRKLAND OLIVE OIL", 0.20, 0.60)],
      barcodes: [sight("049000006346", 0.22, 0.50)]
    )
    #expect(items.count == 1)
    #expect(items[0].gtin == "0049000006346")
    #expect(items[0].labelText == "KIRKLAND OLIVE OIL")
    // A valid check digit is identity. Nothing else in the frame gets to
    // argue with it, and the user is not asked to confirm.
    #expect(ConfidenceGate.accepts(items[0].confidence))
  }

  @Test func codeWithNoLabelIsStillAProduct() {
    let items = ShelfFusion.fuse(barcodes: [sight("078742000114", 0.40, 0.30)])
    #expect(items.count == 1)
    #expect(items[0].gtin == "0078742000114")
    #expect(items[0].labelText.isEmpty)
    #expect(ConfidenceGate.accepts(items[0].confidence))
  }

  @Test func codeGoesToTheJarAboveItNotTheNeighbour() {
    let items = ShelfFusion.fuse(
      text: [word("KIRKLAND", 0.10, 0.60), word("LUCERNE", 0.55, 0.60)],
      barcodes: [sight("049000006346", 0.57, 0.50)]
    )
    #expect(items.count == 2)
    #expect(items[0].labelText == "KIRKLAND")
    #expect(items[0].gtin == nil)
    #expect(items[1].labelText == "LUCERNE")
    #expect(items[1].gtin == "0049000006346")
    #expect(items[1].slot == 1)
  }

  @Test func codeThatFailsItsCheckDigitIsIgnored() {
    let misread = sight("0049000063440", 0.22, 0.50)
    #expect(!misread.isReliable)
    let items = ShelfFusion.fuse(
      text: [word("KIRKLAND OLIVE OIL", 0.20, 0.60)], barcodes: [misread])
    #expect(items.count == 1)
    #expect(items[0].gtin == nil)
  }

  @Test func secondCodeOnTheSameJarIsNotASecondProduct() {
    let items = ShelfFusion.fuse(
      text: [word("KIRKLAND OLIVE OIL", 0.20, 0.60)],
      barcodes: [
        sight("049000006346", 0.22, 0.50),
        sight("078742000114", 0.22, 0.54, 0.06, 0.02),
      ]
    )
    #expect(items.count == 1)
    #expect(items[0].gtin == "0049000006346")
  }

  @Test func oneBarcodeReadThirteenTimesIsOneBarcode() {
    // What the classical decoder actually returns: a hit per scan line.
    let repeats = (0..<13).map { index in
      sight("049000006346", 0.22 + CGFloat(index) * 0.001, 0.50 + CGFloat(index) * 0.0005)
    }
    #expect(ShelfFrameReader.merged(repeats).count == 1)
  }

  @Test func twoJarsOfTheSameThingStayTwo() {
    // Same payload, different packaging. Merging these would lose a jar, and
    // the Worker adds their quantities on purpose.
    let left = sight("049000006346", 0.10, 0.50)
    let right = sight("049000006346", 0.60, 0.50)
    #expect(ShelfFrameReader.merged([left, right]).count == 2)
  }

  @Test func aScanLineBecomesABoxGeometryCanUse() {
    // What revision 1 actually reports for a printed barcode: a line.
    let line = CGRect(x: 0.126, y: 0.499, width: 0.267, height: 0.002)
    let usable = ShelfFrameReader.usableCodeBox(line)
    #expect(usable.height >= ShelfFrameReader.minimumCodeHeight)
    #expect(abs(usable.midY - line.midY) < 0.0001)
    #expect(usable.minX == line.minX)
    // A revision that reports a real rectangle is left alone.
    let real = CGRect(x: 0.126, y: 0.48, width: 0.267, height: 0.06)
    #expect(ShelfFrameReader.usableCodeBox(real) == real)
  }

  @Test func aCodeFarBelowItsNameOnATallJarStillJoinsIt() {
    // The measured case: name at 0.676–0.813, code at 0.499. A sixth of the
    // frame apart, and the same jar.
    let items = ShelfFusion.fuse(
      text: [
        word("KIRKLAND", 0.100, 0.753, 0.292, 0.060),
        word("OLIVE OIL", 0.100, 0.676, 0.273, 0.053),
      ],
      barcodes: [sight("049000006346", 0.126, 0.487, 0.267, 0.030)]
    )
    #expect(items.count == 1)
    #expect(items[0].gtin == "0049000006346")
    #expect(items[0].labelText == "KIRKLAND OLIVE OIL")
  }

  @Test func aCodeGoesToItsOwnShelfNotTheOneAbove() {
    // Two shelves of one product each. The lower code must take the lower
    // name, which is nearer, and never the one a shelf up.
    let items = ShelfFusion.fuse(
      text: [word("UPPER JAR", 0.10, 0.70), word("LOWER JAR", 0.10, 0.40)],
      barcodes: [sight("049000006346", 0.11, 0.34, 0.10, 0.03)]
    )
    #expect(items.count == 2)
    #expect(items[0].labelText == "UPPER JAR")
    #expect(items[0].gtin == nil)
    #expect(items[1].labelText == "LOWER JAR")
    #expect(items[1].gtin == "0049000006346")
  }

  @Test func aCodeTooFarFromAnyNameStandsAlone() {
    // Nothing plausibly owns it — better a package of its own, exactly
    // identified, than a code stapled to a name from across the frame.
    let items = ShelfFusion.fuse(
      text: [word("TINY LABEL", 0.10, 0.90, 0.18, 0.02)],
      barcodes: [sight("049000006346", 0.11, 0.10, 0.10, 0.03)]
    )
    #expect(items.count == 2)
    #expect(items.contains { $0.gtin == "0049000006346" && $0.labelText.isEmpty })
  }

  @Test func codePrintedInsideAPackageOutlineBelongsToIt() {
    // Too far below the label for column reasoning to reach — this one only
    // joins because a package outline says the two are the same jar.
    let jar = CGRect(x: 0.18, y: 0.32, width: 0.28, height: 0.45)
    let items = ShelfFusion.fuse(
      text: [word("OLIVE OIL", 0.22, 0.66)],
      barcodes: [sight("049000006346", 0.24, 0.36)],
      packages: [jar]
    )
    #expect(items.count == 1)
    #expect(items[0].gtin == "0049000006346")
    #expect(items[0].box == jar)
  }

  @Test func packageOutlineMergesBrandAndProductTooFarApartToStack() {
    let jar = CGRect(x: 0.18, y: 0.32, width: 0.28, height: 0.45)
    let brand = word("KIRKLAND", 0.22, 0.66)
    let product = word("OLIVE OIL", 0.22, 0.40)
    #expect(ShelfFusion.fuse(text: [brand, product]).count == 2)
    let items = ShelfFusion.fuse(text: [brand, product], packages: [jar])
    #expect(items.count == 1)
    #expect(items[0].labelText == "KIRKLAND OLIVE OIL")
    #expect(items[0].box == jar)
  }

  @Test func shelvesAreNumberedFromTheTop() {
    let items = ShelfFusion.fuse(
      text: [word("PASTA", 0.20, 0.30), word("CEREAL", 0.20, 0.70)])
    #expect(items.map(\.labelText) == ["CEREAL", "PASTA"])
    #expect(items.map(\.shelf) == [0, 1])
  }

  @Test func slotsRunLeftToRight() {
    let items = ShelfFusion.fuse(
      text: [
        word("FLOUR", 0.60, 0.50), word("RICE", 0.10, 0.50), word("BEANS", 0.35, 0.50),
      ])
    #expect(items.map(\.labelText) == ["RICE", "BEANS", "FLOUR"])
    #expect(items.map(\.slot) == [0, 1, 2])
    #expect(items.map(\.shelf) == [0, 0, 0])
  }

  @Test func readingOrderIsTopLeftFirst() {
    let items = ShelfFusion.fuse(
      text: [
        word("SUGAR", 0.55, 0.30), word("RICE", 0.10, 0.70),
        word("FLOUR", 0.10, 0.30), word("BEANS", 0.55, 0.70),
      ])
    #expect(items.map(\.labelText) == ["RICE", "BEANS", "FLOUR", "SUGAR"])
    #expect(items.map(\.shelf) == [0, 0, 1, 1])
    #expect(items.map(\.slot) == [0, 1, 0, 1])
  }

  @Test func tallBottleAndShortTubShareAShelf() {
    // Different heights, one board. Bases are the physical fact; heights are
    // not, which is why the base test comes first.
    let bottle = CGRect(x: 0.10, y: 0.30, width: 0.12, height: 0.28)
    let tub = CGRect(x: 0.30, y: 0.30, width: 0.16, height: 0.10)
    #expect(ShelfFusion.sharesShelf(bottle, tub))
  }

  @Test func theShelfAboveIsADifferentShelf() {
    let lower = CGRect(x: 0.10, y: 0.30, width: 0.12, height: 0.14)
    let upper = CGRect(x: 0.12, y: 0.55, width: 0.12, height: 0.14)
    #expect(!ShelfFusion.sharesShelf(lower, upper))
  }

  @Test func knownBrandOnALabelClearsTheGateWithoutACode() {
    let items = ShelfFusion.fuse(
      text: [word("K1RKLAND OLIVE OIL", 0.20, 0.60, 0.22, 0.05, confidence: 0.7)],
      store: "Costco"
    )
    #expect(items.count == 1)
    #expect(items[0].gtin == nil)
    #expect(items[0].parsed?.brand.lowercased().contains("kirkland") == true)
    #expect(ConfidenceGate.accepts(items[0].confidence))
  }

  @Test func unreadableLabelDoesNotClearTheGate() {
    let items = ShelfFusion.fuse(
      text: [word("ORGAN C WH LE", 0.20, 0.60, 0.22, 0.05, confidence: 0.4)])
    #expect(items.count == 1)
    #expect(!ConfidenceGate.accepts(items[0].confidence))
  }
}

/// The Vision half, on a shelf drawn for the purpose.
///
/// Everything above this is geometry and runs without a camera. This one
/// renders a shelf — two products, real Code 128 bars under the left one —
/// and pushes it through the actual requests, because the claim being made
/// is about plumbing: that codes and words come back from one pass in one
/// coordinate space, close enough for the join above to find them. A
/// hand-written box cannot check that.
///
/// Both request types are model-backed in current Vision and neither is
/// guaranteed to load. On the simulators this was written against, text
/// recognition runs and barcode detection cannot create an inference context
/// at all, so each test is gated on the capability it needs and says so
/// rather than reporting a machine's missing model as a broken join. On a
/// device all of it runs.
@MainActor
struct ShelfFrameReaderTests {
  @Test(.enabled(if: ShelfFrameReaderTests.visionReadsText))
  func readsBothProductsOffARenderedShelf() throws {
    let frame = try ShelfFrameReader.scan(shelfPhoto())
    let items = ShelfFusion.fuse(
      text: frame.text, barcodes: frame.barcodes, packages: frame.packages)
    #expect(items.contains { $0.labelText.contains("KIRKLAND") })
    #expect(items.contains { $0.labelText.contains("LUCERNE") })
    // One shelf, so both products are on it, left to right.
    #expect(items.allSatisfy { $0.shelf == 0 })
    #expect(items.map(\.slot) == Array(items.indices))
  }

  /// The reason the three requests are performed separately.
  ///
  /// This machine is the case that motivated it: barcode detection and
  /// saliency both fail to load here, and the words still come back. Batched
  /// into one `perform` they would not have.
  @Test(.enabled(if: ShelfFrameReaderTests.visionReadsText))
  func wordsSurviveTheOtherRequestsFailing() throws {
    let frame = try ShelfFrameReader.scan(shelfPhoto())
    #expect(!frame.text.isEmpty)
  }

  @Test(.enabled(if: ShelfFrameReader.canReadBarcodes))
  func joinsTheCodeToTheLabelAboveIt() throws {
    let frame = try ShelfFrameReader.scan(shelfPhoto())
    #expect(frame.barcodes.contains { $0.canonical == "0049000006346" })

    let items = ShelfFusion.fuse(
      text: frame.text, barcodes: frame.barcodes, packages: frame.packages)
    let coded = items.filter { $0.gtin != nil }
    #expect(coded.count == 1)
    #expect(coded.first?.gtin == "0049000006346")
    // The code sat under the left product, so that is the product it names,
    // and the right product must not have borrowed it.
    #expect(coded.first?.labelText.contains("KIRKLAND") == true)
    #expect(items.contains { $0.labelText.contains("LUCERNE") && $0.gtin == nil })
  }

  /// Whether this machine can run Vision's text recognition at all.
  ///
  /// Probed rather than assumed: the failure is "Could not create inference
  /// context", it depends on the simulator runtime rather than on any code
  /// here, and a suite that reported it as a broken join would be lying
  /// about which half is broken.
  nonisolated static let visionReadsText: Bool = {
    canRun(VNRecognizeTextRequest())
  }()

  private nonisolated static func canRun(_ request: VNRequest) -> Bool {
    guard
      let context = CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
      let image = context.makeImage()
    else { return false }
    return (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil
  }

  /// Two products side by side on a white shelf, drawn top-left down.
  private func shelfPhoto() -> Data {
    let size = CGSize(width: 1000, height: 1000)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: UIFont.boldSystemFont(ofSize: 60),
      .foregroundColor: UIColor.black,
    ]
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.white.setFill()
      context.fill(CGRect(origin: .zero, size: size))
      ("KIRKLAND" as NSString).draw(at: CGPoint(x: 100, y: 180), withAttributes: attributes)
      ("OLIVE OIL" as NSString).draw(at: CGPoint(x: 100, y: 260), withAttributes: attributes)
      ("LUCERNE" as NSString).draw(at: CGPoint(x: 580, y: 180), withAttributes: attributes)
      ("WHOLE MILK" as NSString).draw(at: CGPoint(x: 580, y: 260), withAttributes: attributes)
      // Far enough below the words not to stack into them, near enough to
      // stay in the column the join searches.
      code128("049000006346")?.draw(in: CGRect(x: 100, y: 420, width: 320, height: 120))
    }
    return image.jpegData(compressionQuality: 0.9) ?? Data()
  }

  private func code128(_ payload: String) -> UIImage? {
    let filter = CIFilter.code128BarcodeGenerator()
    filter.message = Data(payload.utf8)
    filter.quietSpace = 10
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
    guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cgImage)
  }
}

/// What leaves the phone once a shelf has been read, and what happens when
/// nothing can leave it at all.
struct ShelfWireTests {
  private func item(
    gtin: String? = nil, labelText: String = "", brand: String = "", product: String = "",
    box: CGRect = CGRect(x: 0.15, y: 0.62, width: 0.20, height: 0.26)
  ) -> FusedItem {
    FusedItem(
      gtin: gtin,
      labelText: labelText,
      parsed: brand.isEmpty && product.isEmpty
        ? nil
        : ParsedLabel(brand: brand, product: product, identityConfidence: 0.99),
      box: box,
      shelf: 0,
      slot: 0,
      confidence: gtin == nil ? 0.7 : 0.99
    )
  }

  @Test func aBoxHighInTheFrameLandsHighOnTheWire() throws {
    // Vision counts y up from the bottom of the frame; the wire — and the
    // marker overlay reading it — counts down from the top. A box in the
    // upper third must therefore leave with a *small* top edge.
    let wire = try #require(
      ScanService.wireBox(CGRect(x: 0.15, y: 0.62, width: 0.20, height: 0.26)))
    #expect(abs(wire[0] - 0.15) < 0.0001)
    #expect(abs(wire[1] - 0.12) < 0.0001)
    #expect(abs(wire[2] - 0.35) < 0.0001)
    #expect(abs(wire[3] - 0.38) < 0.0001)
  }

  @Test func aSliverOfABoxIsNotWorthDrawing() {
    #expect(ScanService.wireBox(CGRect(x: 0.4, y: 0.4, width: 0.01, height: 0.5)) == nil)
    #expect(ScanService.wireBox(CGRect(x: 0.4, y: 0.4, width: 0.5, height: 0.01)) == nil)
  }

  @Test func aReadRowCarriesTheCodeTheLabelAndTheBrand() {
    let rows = ScanService.readRows(
      from: [item(gtin: "0049000006346", labelText: "KIRKLAND OLIVE OIL", brand: "Kirkland")])
    #expect(rows.count == 1)
    #expect(rows[0].barcode == "0049000006346")
    #expect(rows[0].labelText == "KIRKLAND OLIVE OIL")
    #expect(rows[0].brand == "Kirkland")
    #expect(rows[0].box != nil)
  }

  @Test func aCodeWithNoLabelSendsNoLabel() {
    // Not an empty string: the Worker's key joins the fields it is given, and
    // a blank term in it is a term that matched nothing.
    let rows = ScanService.readRows(from: [item(gtin: "0078742000114")])
    #expect(rows[0].labelText == nil)
    #expect(rows[0].brand == nil)
    #expect(rows[0].barcode == "0078742000114")
  }

  @Test func oneCodeIsWorthSendingOnItsOwn() {
    #expect(ShelfFrameReader.worthSending([item(gtin: "0049000006346")]))
  }

  @Test func oneLoneLabelGoesToThePhotoPathInstead() {
    #expect(!ShelfFrameReader.worthSending([item(labelText: "Olive Oil")]))
    #expect(!ShelfFrameReader.worthSending([]))
  }

  @Test func twoReadableLabelsAreWorthSending() {
    #expect(
      ShelfFrameReader.worthSending([
        item(labelText: "Olive Oil"), item(labelText: "Whole Milk"),
      ]))
  }

  @Test func theOfflineAnswerNamesWhatItReadAndTicksNothing() {
    let result = ScanService.offlineShelfResult(read: [
      item(labelText: "KIRKLAND OLIVE OIL", brand: "Kirkland", product: "olive oil"),
      item(gtin: "0049000006346"),
    ])
    #expect(result.items.map(\.name) == ["Olive oil", "Code 06346"])
    #expect(result.items[0].brand == "Kirkland")
    #expect(result.items[0].labelText == "KIRKLAND OLIVE OIL")
    #expect(result.items[1].barcode == "0049000006346")
    // Read clearly is not the same as recognised. Nothing enters the pantry
    // unread when the catalogue never saw it.
    #expect(result.confident.isEmpty)
    #expect(result.boxes.count == 2)
  }
}


