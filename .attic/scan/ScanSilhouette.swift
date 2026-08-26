import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

/// A frozen, pixel-exact cut-out of one registered item: Vision's foreground
/// instance mask, tinted green with a solid rim. Kept after the item leaves the
/// frame so the shelf shows what has already been logged.
struct ScanSilhouette: @unchecked Sendable {
  /// Premultiplied RGBA. Alpha is the segmentation mask, so the fill traces the
  /// real outline of the jar rather than a rectangle.
  var image: CGImage
  /// Vision-normalized region (origin bottom-left) that `image` covers. Frozen
  /// at capture: the mark stays where the item was once it leaves the frame.
  var region: CGRect
}

extension ScanSilhouette: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.image === rhs.image && lhs.region == rhs.region
  }
}

/// One frame's worth of segmentation work: a single Vision pass serves every
/// item registered from that frame.
struct ScanSilhouetteJob: @unchecked Sendable {
  var scene: CGImage
  var requests: [(id: UUID, box: CGRect)]
}

enum ScanSilhouetteMaker {
  /// Foreground segmentation is far too slow for every frame, so it runs on its
  /// own queue and the mark it produces arrives a beat after the green lock.
  static let queue = DispatchQueue(label: "pantry.scan.silhouette", qos: .userInitiated)

  private static let ciContext = CIContext(options: [.cacheIntermediates: false])
  /// Segmentation quality plateaus well below capture resolution.
  private static let sceneMaxSide: CGFloat = 512

  /// Upright, downscaled copy of the live frame. Cheap enough to run on the
  /// capture queue while the pixel buffer is still valid.
  static func scene(from pixel: CVPixelBuffer, orientation: CGImagePropertyOrientation)
    -> CGImage?
  {
    let oriented = CIImage(cvPixelBuffer: pixel).oriented(orientation)
    let extent = oriented.extent
    guard extent.width > 1, extent.height > 1 else { return nil }
    let scale = min(1, sceneMaxSide / max(extent.width, extent.height))
    let scaled =
      scale < 1
      ? oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      : oriented
    return ciContext.createCGImage(scaled, from: scaled.extent)
  }

  /// Segments `scene` once, then cuts one silhouette per requested box.
  static func silhouettes(for job: ScanSilhouetteJob) -> [(id: UUID, silhouette: ScanSilhouette)] {
    guard !job.requests.isEmpty else { return [] }
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: job.scene, orientation: .up, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return []
    }
    guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
      return []
    }
    guard let index = ScanInstanceMask(observation.instanceMask) else { return [] }

    var out: [(id: UUID, silhouette: ScanSilhouette)] = []
    // Two titles on one box resolve to the same instance; cut it once.
    var cutsByInstance: [Int: ScanSilhouette] = [:]
    for item in job.requests {
      guard let instance = index.dominantInstance(in: item.box) else { continue }
      if let ready = cutsByInstance[instance] {
        out.append((item.id, ready))
        continue
      }
      guard let bounds = index.bounds(of: instance),
        let mask = try? observation.generateScaledMaskForImage(
          forInstances: IndexSet(integer: instance), from: handler),
        let cut = tint(mask: mask, region: bounds)
      else { continue }
      let silhouette = ScanSilhouette(image: cut, region: bounds)
      cutsByInstance[instance] = silhouette
      out.append((item.id, silhouette))
    }
    return out
  }

  /// Turns the float mask into a translucent green body with an opaque rim.
  static func tint(mask: CVPixelBuffer, region: CGRect) -> CGImage? {
    CVPixelBufferLockBaseAddress(mask, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
    let width = CVPixelBufferGetWidth(mask)
    let height = CVPixelBufferGetHeight(mask)
    let stride = CVPixelBufferGetBytesPerRow(mask)
    guard width > 4, height > 4, let base = CVPixelBufferGetBaseAddress(mask) else { return nil }

    // Mask rows run top-down; the region is Vision space, which runs bottom-up.
    let minX = clampIndex(Int((region.minX * CGFloat(width)).rounded(.down)), width)
    let maxX = clampIndex(Int((region.maxX * CGFloat(width)).rounded(.up)), width)
    let minY = clampIndex(Int(((1 - region.maxY) * CGFloat(height)).rounded(.down)), height)
    let maxY = clampIndex(Int(((1 - region.minY) * CGFloat(height)).rounded(.up)), height)
    let cropW = maxX - minX
    let cropH = maxY - minY
    guard cropW > 3, cropH > 3 else { return nil }

    var solid = [UInt8](repeating: 0, count: cropW * cropH)
    let isFloat = CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float
    for y in 0..<cropH {
      let row = base.advanced(by: (minY + y) * stride)
      for x in 0..<cropW {
        let value: Float =
          isFloat
          ? row.advanced(by: (minX + x) * 4).load(as: Float.self)
          : Float(row.advanced(by: minX + x).load(as: UInt8.self)) / 255
        solid[y * cropW + x] = value >= 0.5 ? 1 : 0
      }
    }

    let radius = max(1, min(4, min(cropW, cropH) / 60))
    let grown = dilate(solid, width: cropW, height: cropH, radius: radius)

    var rgba = [UInt8](repeating: 0, count: cropW * cropH * 4)
    var covered = 0
    for i in 0..<(cropW * cropH) {
      let inside = solid[i] == 1
      let rim = !inside && grown[i] == 1
      guard inside || rim else { continue }
      covered += inside ? 1 : 0
      let alpha: Double = inside ? 0.34 : 0.95
      let offset = i * 4
      // Premultiplied: Theme.sage, brightened on the rim so the edge reads.
      let r = inside ? 0.357 : 0.55
      let g = inside ? 0.478 : 0.84
      let b = inside ? 0.353 : 0.50
      rgba[offset] = UInt8(r * alpha * 255)
      rgba[offset + 1] = UInt8(g * alpha * 255)
      rgba[offset + 2] = UInt8(b * alpha * 255)
      rgba[offset + 3] = UInt8(alpha * 255)
    }
    // A handful of stray pixels is noise, not a jar. Filling the box is fine —
    // a boxed product legitimately does.
    guard covered > 24 else { return nil }

    return rgba.withUnsafeMutableBytes { buffer -> CGImage? in
      guard let raw = buffer.baseAddress,
        let context = CGContext(
          data: raw,
          width: cropW,
          height: cropH,
          bitsPerComponent: 8,
          bytesPerRow: cropW * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
      else { return nil }
      return context.makeImage()
    }
  }

  /// Separable max filter — the rim only needs a few pixels.
  private static func dilate(_ source: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
    var horizontal = [UInt8](repeating: 0, count: source.count)
    for y in 0..<height {
      let row = y * width
      for x in 0..<width where source[row + x] == 1 {
        let from = max(0, x - radius)
        let to = min(width - 1, x + radius)
        for k in from...to { horizontal[row + k] = 1 }
      }
    }
    var out = [UInt8](repeating: 0, count: source.count)
    for y in 0..<height {
      let row = y * width
      for x in 0..<width where horizontal[row + x] == 1 {
        let from = max(0, y - radius)
        let to = min(height - 1, y + radius)
        for k in from...to { out[k * width + x] = 1 }
      }
    }
    return out
  }

  private static func clampIndex(_ value: Int, _ limit: Int) -> Int {
    min(limit, max(0, value))
  }
}

/// Reads Vision's small per-pixel instance map so a label box can be matched to
/// the object it sits on.
struct ScanInstanceMask {
  let width: Int
  let height: Int
  let values: [UInt8]

  init?(_ buffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let w = CVPixelBufferGetWidth(buffer)
    let h = CVPixelBufferGetHeight(buffer)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    guard w > 4, h > 4, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    var values = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
      let row = base.advanced(by: y * stride)
      for x in 0..<w {
        values[y * w + x] = row.advanced(by: x).load(as: UInt8.self)
      }
    }
    self.width = w
    self.height = h
    self.values = values
  }

  /// The instance covering most of `visionBox`, widened a little because a
  /// product title rarely sits dead centre on its package.
  func dominantInstance(in visionBox: CGRect) -> Int? {
    let hunt = visionBox.insetBy(dx: -visionBox.width * 0.12, dy: -visionBox.height * 0.35)
    var counts: [UInt8: Int] = [:]
    forEachPixel(in: hunt) { value in
      guard value != 0 else { return }
      counts[value, default: 0] += 1
    }
    guard let best = counts.max(by: { $0.value < $1.value }), best.value > 8 else { return nil }
    return Int(best.key)
  }

  /// Vision-normalized bounds of one instance, padded so the rim is not clipped.
  /// Nil when the instance swallows the frame — that is a wall or a shelf edge
  /// segmented as foreground, not a single product.
  func bounds(of instance: Int) -> CGRect? {
    let key = UInt8(clamping: instance)
    var minX = width
    var maxX = -1
    var minY = height
    var maxY = -1
    for y in 0..<height {
      let row = y * width
      for x in 0..<width where values[row + x] == key {
        if x < minX { minX = x }
        if x > maxX { maxX = x }
        if y < minY { minY = y }
        if y > maxY { maxY = y }
      }
    }
    guard maxX > minX, maxY > minY else { return nil }
    let pad = 2
    let x0 = CGFloat(max(0, minX - pad)) / CGFloat(width)
    let x1 = CGFloat(min(width - 1, maxX + pad) + 1) / CGFloat(width)
    let yTop = CGFloat(max(0, minY - pad)) / CGFloat(height)
    let yBottom = CGFloat(min(height - 1, maxY + pad) + 1) / CGFloat(height)
    let box = CGRect(x: x0, y: 1 - yBottom, width: x1 - x0, height: yBottom - yTop)
    guard box.width * box.height <= 0.8 else { return nil }
    return box
  }

  private func forEachPixel(in visionBox: CGRect, _ body: (UInt8) -> Void) {
    let minX = min(width - 1, max(0, Int(visionBox.minX * CGFloat(width))))
    let maxX = min(width - 1, max(0, Int(visionBox.maxX * CGFloat(width))))
    let minY = min(height - 1, max(0, Int((1 - visionBox.maxY) * CGFloat(height))))
    let maxY = min(height - 1, max(0, Int((1 - visionBox.minY) * CGFloat(height))))
    guard maxX >= minX, maxY >= minY else { return }
    for y in minY...maxY {
      let row = y * width
      for x in minX...maxX { body(values[row + x]) }
    }
  }
}
