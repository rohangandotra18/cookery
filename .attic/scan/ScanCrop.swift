import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// Cuts a Vision-space region out of a frame, ready to hand to a model.
///
/// Shared by every appearance-based path — the classifier and the visual
/// memory — so they crop identically and a print taken today matches a crop
/// taken tomorrow.
enum ScanCrop {
  static let context = CIContext(options: [.cacheIntermediates: false])

  /// Converts a Vision-normalised box (origin bottom-left) into a pixel rect on
  /// an oriented `CIImage`, padded outwards and clamped to the image.
  ///
  /// The padding matters. Boxes here come from OCR label clusters and
  /// rectangle detection, which hug the printed label rather than the package.
  /// Training images are whole-product shots, so a label-tight crop is out of
  /// distribution and classifies badly. Widening the box gives the model the
  /// jar or box around the text.
  /// **No y flip here, deliberately.** Core Image's coordinate space has its
  /// origin at the bottom left, exactly like Vision's, so the mapping is a pure
  /// scale. The `1 - maxY` that used to be on the `y` line mirrored every crop
  /// about the frame's horizontal centre line: a jar on the top shelf was
  /// classified, remembered and re-read from the bottom shelf, and only boxes
  /// sitting at y ≈ 0.5 landed anywhere near right.
  ///
  /// It reads like the flips elsewhere in the scan code, which is how it
  /// survived — but those convert into spaces whose origin really is top-left:
  /// `ScanGeometry.viewRect` into UIKit, `ScanSilhouette.tint` into CGImage
  /// pixel rows. Neither applies to a `CIImage` extent.
  static func rect(for box: CGRect, in extent: CGRect, pad: CGFloat = 0.12) -> CGRect? {
    let padded = box.insetBy(dx: -box.width * pad, dy: -box.height * pad)
    let unclamped = CGRect(
      x: extent.minX + padded.minX * extent.width,
      y: extent.minY + padded.minY * extent.height,
      width: padded.width * extent.width,
      height: padded.height * extent.height
    )
    let clamped = unclamped.intersection(extent)
    guard !clamped.isNull, clamped.width >= 48, clamped.height >= 48 else { return nil }
    return clamped
  }

  static func cgImage(from image: CIImage, cropping box: CGRect, maxSide: CGFloat = 0) -> CGImage? {
    guard let rect = rect(for: box, in: image.extent) else { return nil }
    var cropped = image.cropped(to: rect)
    guard !cropped.extent.isEmpty else { return nil }
    // Downscale when asked. Vision resizes to the model's input anyway, so
    // carrying full-resolution pixels through only costs memory — and a stored
    // crop that lives on disk should be small.
    if maxSide > 0 {
      let scale = min(1, maxSide / max(cropped.extent.width, cropped.extent.height))
      if scale < 1 {
        cropped = cropped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      }
    }
    return context.createCGImage(cropped, from: cropped.extent)
  }

  /// The same crop, taken straight from a camera frame.
  static func cgImage(
    from pixel: CVPixelBuffer,
    cropping box: CGRect,
    orientation: CGImagePropertyOrientation,
    maxSide: CGFloat = 0
  ) -> CGImage? {
    cgImage(from: CIImage(cvPixelBuffer: pixel).oriented(orientation), cropping: box, maxSide: maxSide)
  }
}
