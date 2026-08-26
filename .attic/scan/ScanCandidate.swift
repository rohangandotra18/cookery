import CoreVideo
import Foundation
import UIKit

struct ScanCandidate: Identifiable, Equatable, Sendable {
  let id: UUID
  var fingerprint: String
  var brand: String
  var product: String
  var ocrText: String
  var box: CGRect
  var tagged: Bool
  var identityConfidence: Double
  var fillFraction: Double?
  var barcode: String?
  /// How many of this product the scan saw at once.
  var count: Int = 1
  /// Segmented cut-out, filled in a beat after the lock and kept afterwards.
  var silhouette: ScanSilhouette?

  var displayName: String {
    if brand.isEmpty { return product }
    if product.lowercased().hasPrefix(brand.lowercased()) { return product }
    return "\(brand) \(product)"
  }

  var identityAccepted: Bool {
    ConfidenceGate.accepts(identityConfidence) && !product.isEmpty
  }

  func toPantryItem() -> PantryItem {
    PantryItem.stocked(
      name: displayName,
      quantity: Double(max(1, count)),
      unit: "items",
      barcode: barcode,
      brand: brand.nilIfEmpty,
      fillFraction: fillFraction
    )
  }

  static func fingerprint(brand: String, product: String, ocr: String, barcode: String?) -> String {
    if let barcode, !barcode.isEmpty { return "bc:\(BarcodeCodec.canonical(barcode))" }
    let joined = [brand, product, ocr].filter { !$0.isEmpty }.joined(separator: " ")
    return PantryStore.normalize(joined)
  }
}

struct ScanOverlay: Identifiable, Equatable, Sendable {
  let id: UUID
  var box: CGRect
  var tagged: Bool
  var label: String
}

enum ScanGeometry {
  /// Maps UIImage orientation into Vision so camera photos are not read sideways.
  static func visionOrientation(_ image: UIImage) -> CGImagePropertyOrientation {
    visionOrientation(image.imageOrientation)
  }

  static func visionOrientation(_ orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
    switch orientation {
    case .up: .up
    case .upMirrored: .upMirrored
    case .down: .down
    case .downMirrored: .downMirrored
    case .left: .left
    case .leftMirrored: .leftMirrored
    case .right: .right
    case .rightMirrored: .rightMirrored
    @unknown default: .up
    }
  }
  /// The Vision orientation for a camera buffer, given the rotation angle
  /// AVFoundation says the frame needs to appear upright.
  ///
  /// Anchored on the one case that is easy to check by eye: held in portrait,
  /// a back-camera connection reports 90°, and Vision reads that frame
  /// correctly as `.right`. The rest follows around the circle. Deriving it
  /// this way rather than from `UIInterfaceOrientation` sidesteps the
  /// long-standing trap that `UIInterfaceOrientation.landscapeLeft` and
  /// `UIDeviceOrientation.landscapeLeft` name opposite rotations.
  static func visionOrientation(videoRotationAngle angle: CGFloat) -> CGImagePropertyOrientation {
    switch Int(angle.rounded()) % 360 {
    case 90: .right
    case 180: .down
    case 270: .left
    default: .up
    }
  }

  /// The size a frame presents to Vision once `orientation` is applied.
  ///
  /// Quarter turns swap the axes; half turns do not. Overlay placement reads
  /// this, so getting it wrong in landscape puts every mark in the wrong place
  /// even when recognition itself is fine.
  static func orientedSize(of pixel: CVPixelBuffer, orientation: CGImagePropertyOrientation)
    -> CGSize
  {
    let width = CGFloat(CVPixelBufferGetWidth(pixel))
    let height = CGFloat(CVPixelBufferGetHeight(pixel))
    switch orientation {
    case .left, .leftMirrored, .right, .rightMirrored:
      return CGSize(width: height, height: width)
    default:
      return CGSize(width: width, height: height)
    }
  }

  /// Maps a Vision bounding box (origin bottom-left, normalized) into view
  /// coordinates, accounting for AVCapture preview aspect-fill cropping.
  static func viewRect(
    visionBox: CGRect,
    viewSize: CGSize,
    orientedImageSize: CGSize
  ) -> CGRect {
    let fallback = CGRect(
      x: visionBox.minX * viewSize.width,
      y: (1 - visionBox.maxY) * viewSize.height,
      width: visionBox.width * viewSize.width,
      height: visionBox.height * viewSize.height
    )
    guard viewSize.width > 1, viewSize.height > 1,
      orientedImageSize.width > 1, orientedImageSize.height > 1
    else { return fallback }

    let pixel = CGRect(
      x: visionBox.minX * orientedImageSize.width,
      y: (1 - visionBox.maxY) * orientedImageSize.height,
      width: visionBox.width * orientedImageSize.width,
      height: visionBox.height * orientedImageSize.height
    )
    let scale = max(
      viewSize.width / orientedImageSize.width,
      viewSize.height / orientedImageSize.height
    )
    let drawn = CGSize(
      width: orientedImageSize.width * scale,
      height: orientedImageSize.height * scale
    )
    let ox = (viewSize.width - drawn.width) / 2
    let oy = (viewSize.height - drawn.height) / 2
    return CGRect(
      x: pixel.minX * scale + ox,
      y: pixel.minY * scale + oy,
      width: pixel.width * scale,
      height: pixel.height * scale
    )
  }

}
