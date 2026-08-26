// Offline evaluation for the visual product memory's embedding.
//
// WHY THIS EXISTS
//
// `VisualProductMemory` names a jar by nearest-neighbour on a Vision feature
// print, and the whole thing rests on three numbers — `maxDistance`,
// `minMargin`, `minNovelty` — whose docstring reports a measurement nobody can
// reproduce. Worse, the measurement could not be reproduced *on the phone*
// either: `VNGenerateImageFeaturePrintRequest` is one of the requests the
// Simulator does not implement, so the only way to exercise it was to hold a
// device. That is the same trap the old phone-side scan pipeline fell into, and
// it is why that pipeline was never really tested.
//
// macOS implements the request natively. So the embedding — the one part of
// recognition that is genuinely ours rather than a third party's — can be
// measured here, from the command line, with no simulator and no camera:
//
//   swiftc -O scripts/embed_eval.swift -o /tmp/embed_eval && /tmp/embed_eval --help
//
// WHAT IT MEASURES
//
//   robustness  The question the thresholds actually answer: is one product
//               re-shot closer to itself than to a different product? Each
//               photo is re-cropped, rotated, re-exposed, blurred and
//               recompressed to stand in for a second look at the same item;
//               those distances are the positives, and every other product in
//               the folder supplies the negatives. Reports both distributions
//               and sweeps the threshold across them.
//
//   retrieval   The end-to-end rule. Enrols a few views per product into a
//               catalog, queries with the rest, and applies `winner` exactly
//               as the app does — absolute cutoff plus runner-up margin — so
//               the reported numbers are hits, abstentions and, separately,
//               wrong names. Those three are not interchangeable: an
//               abstention costs one confirmation tap, a wrong name puts the
//               wrong food in a pantry an allergy filter later reads.
//
// A NOTE ON DATA
//
// Prefer photographs — `scripts/fetch_eval_images.py` fetches real
// front-of-pack shots — but not for the reason you would expect, and it is
// worth writing the measured answer down because the obvious guess is wrong.
//
// `training_data/` is flat-colour PIL shapes with the class name printed
// across them (see its PROVENANCE.json), and the expectation was that it would
// flatter the embedding into looking better than it is. Measured side by side,
// 31 synthetic against 37 real, it does not:
//
//   | data      | same re-shot p90 | different products min / p50 | retrieval |
//   |-----------|------------------|------------------------------|-----------|
//   | synthetic | 0.753            | 0.659 / 0.993                | 83.9%     |
//   | real      | 0.762            | 0.683 / 1.206                | 81.6%     |
//
// Real products separate *further* — p50 1.206 against 0.993 — because two
// photographs of different packaging differ in more ways than two flat shapes
// do. Synthetic data remains unfit for training a classifier, for the
// out-of-distribution reasons `generate_training_data.py` sets out at length.
// It is simply not the trap it looks like for this particular measurement.
//
// The real reason to use photographs is the blur result below: camera-shaped
// degradation is the failure mode, and only camera-shaped data can calibrate
// the gate against it.
//
// The thresholds are read out of VisualProductMemory.swift rather than copied,
// so this cannot silently drift from what ships.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - Thresholds, read from the source of truth

/// The tuning constants, parsed out of `VisualProductMemory.swift`.
///
/// Parsed rather than duplicated on purpose. A copy here would drift the first
/// time someone retunes the app, and a harness that measures different numbers
/// from the ones that ship is worse than no harness — it reports confidence in
/// a rule nobody is running.
struct Thresholds {
  var maxDistance: Float
  var minMargin: Float
  var minNovelty: Float
  var viewsPerProduct: Int
  var revisionName: String
  /// `ScanSharpness.sharpnessFloor`, when that file can be found. The blur
  /// gate and the embedding cutoff are one decision in two halves — the gate
  /// decides which frames the embedding ever sees — so they are reported
  /// together or the sweep is misleading.
  var sharpnessFloor: Float?

  static let searchPaths = [
    "Sources/Pantry/Scan/VisualProductMemory.swift",
    ".attic/scan/VisualProductMemory.swift",
  ]

  static let sharpnessPaths = [
    "Sources/Pantry/Scan/ScanSharpness.swift",
    ".attic/scan/ScanSharpness.swift",
  ]

  static func load(root: URL) throws -> Thresholds {
    for candidate in searchPaths {
      let url = root.appendingPathComponent(candidate)
      guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
      func number(_ name: String) throws -> Float {
        // Matches both `static let maxDistance: Float = 0.68` and the
        // un-annotated `static let viewsPerProduct = 3`.
        let pattern = #"static let \#(name)\s*(?::\s*\w+\s*)?=\s*([0-9.]+)"#
        guard let match = source.range(of: pattern, options: .regularExpression),
          let value = Float(
            source[match].split(separator: "=").last?
              .trimmingCharacters(in: .whitespaces) ?? "")
        else { throw Failure("could not parse `\(name)` out of \(candidate)") }
        return value
      }
      let revision =
        source.range(of: #"VNGenerateImageFeaturePrintRequestRevision\d"#, options: .regularExpression)
        .map { String(source[$0]) } ?? "unknown"
      return Thresholds(
        maxDistance: try number("maxDistance"),
        minMargin: try number("minMargin"),
        minNovelty: try number("minNovelty"),
        viewsPerProduct: Int(try number("viewsPerProduct")),
        revisionName: revision,
        sharpnessFloor: loadSharpnessFloor(root: root)
      )
    }
    throw Failure("VisualProductMemory.swift not found in \(searchPaths.joined(separator: " or "))")
  }

  /// Absent rather than fatal: the blur gate is a separate file with its own
  /// life, and the embedding numbers are still worth having without it.
  static func loadSharpnessFloor(root: URL) -> Float? {
    for candidate in sharpnessPaths {
      guard
        let source = try? String(
          contentsOf: root.appendingPathComponent(candidate), encoding: .utf8),
        let match = source.range(
          of: #"static let sharpnessFloor\s*(?::\s*\w+\s*)?=\s*([0-9.]+)"#,
          options: .regularExpression)
      else { continue }
      return Float(
        source[match].split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? "")
    }
    return nil
  }

  var revision: Int {
    revisionName.hasSuffix("1") ? VNGenerateImageFeaturePrintRequestRevision1
      : VNGenerateImageFeaturePrintRequestRevision2
  }
}

struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

// MARK: - The rule under test

/// Which candidate wins, if any, given each product's best distance.
///
/// A transcription of `VisualProductMemory.winner`. It is duplicated because
/// that one lives in an iOS app target this command-line tool cannot link
/// against — the same reason `check_classifier_parity.mjs` exists.
///
/// The duplication is the weak point of this harness and it is not currently
/// guarded: the *thresholds* are parsed from the shipped source, so they cannot
/// drift, but this six-line rule is a hand copy. If the rule ever grows a third
/// condition, it has to be changed in both places, and nothing here will notice
/// if it is not.
///
/// `distances` must be sorted ascending.
func winner(among distances: [Float], _ t: Thresholds) -> (index: Int, distance: Float, margin: Float)? {
  guard let best = distances.first, best <= t.maxDistance else { return nil }
  let runnerUp = distances.dropFirst().first ?? .greatestFiniteMagnitude
  let margin = runnerUp - best
  guard margin >= t.minMargin else { return nil }
  return (0, best, margin)
}

// MARK: - Images

let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func loadImage(_ url: URL) -> CGImage? {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
  return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: true] as CFDictionary)
}

func render(_ ci: CIImage) -> CGImage? {
  // Extent has to be finite and integral or blurs produce an infinite canvas.
  let extent = ci.extent.isInfinite ? CGRect(x: 0, y: 0, width: 512, height: 512) : ci.extent
  return ciContext.createCGImage(ci, from: extent.integral)
}

/// One product photographed a second time — near enough, anyway.
///
/// The point is not photographic realism, it is *coverage of the ways a second
/// look differs from the first*: framed a little differently, held at a
/// slightly different angle, in different light, less steadily, and squeezed
/// through the same JPEG path the app sends frames down. If the embedding
/// survives all of these it will survive a cupboard; if it fails one, that
/// names the failure.
enum Variant: String, CaseIterable {
  case recrop, rotate, exposureUp, exposureDown, blur, recompress, downscale

  var label: String { rawValue }

  func apply(_ image: CGImage) -> CGImage? {
    let ci = CIImage(cgImage: image)
    let w = CGFloat(image.width)
    let h = CGFloat(image.height)
    switch self {
    case .recrop:
      // 84% of the frame, off-centre: a second shot is never framed identically.
      let rect = CGRect(x: w * 0.10, y: h * 0.06, width: w * 0.84, height: h * 0.84)
      return render(ci.cropped(to: rect))
    case .rotate:
      let radians = 7.0 * .pi / 180.0
      return render(ci.transformed(by: CGAffineTransform(rotationAngle: radians)))
    case .exposureUp:
      return render(ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.7]))
    case .exposureDown:
      return render(ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.7]))
    case .blur:
      // Clamped first: an unclamped blur samples transparent black past the
      // edge and darkens the border, which is an artefact, not camera shake.
      let blurred = ci.clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2.5])
        .cropped(to: ci.extent)
      return render(blurred)
    case .recompress:
      return jpegRoundTrip(image, quality: 0.5)
    case .downscale:
      // Shot from further away, then scaled up by the pipeline — the model
      // sees a softer, smaller-detailed version of the same label.
      let small = ci.transformed(by: CGAffineTransform(scaleX: 0.55, y: 0.55))
      guard let rendered = render(small) else { return nil }
      let backUp = CIImage(cgImage: rendered)
        .transformed(by: CGAffineTransform(scaleX: 1 / 0.55, y: 1 / 0.55))
      return render(backUp)
    }
  }
}

// MARK: - Sharpness

/// `ScanSharpness.measure`, ported from CVPixelBuffer to CGImage.
///
/// Same formula deliberately — high-frequency energy over mean brightness, on
/// the same sparse grid — because the point is to predict what the *shipping*
/// gate would do to these frames. A different metric here would measure a
/// filter nobody runs.
///
/// The port is the reason it can be checked at all: the app's version reads a
/// luma plane straight off the camera, which exists only while a camera is
/// running. This one reads a file.
func sharpness(of image: CGImage) -> Double {
  let width = image.width
  let height = image.height
  guard width > 8, height > 4 else { return 0 }
  var pixels = [UInt8](repeating: 0, count: width * height)
  let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
    guard
      let ctx = CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else { return false }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return true
  }
  guard ok else { return 0 }

  let gap = max(1, width / 160)
  guard width > 2 * gap else { return 0 }
  let rowStep = max(1, height / 48)
  var energy = 0.0
  var level = 0.0
  var count = 0
  for y in stride(from: 0, to: height, by: rowStep) {
    let row = y * width
    for x in stride(from: gap, to: width - gap, by: gap) {
      let left = Double(pixels[row + x - gap])
      let here = Double(pixels[row + x])
      let right = Double(pixels[row + x + gap])
      energy += abs(2 * here - left - right)
      level += here
      count += 1
    }
  }
  guard count > 0, level > 0 else { return 0 }
  return energy / level
}

func jpegRoundTrip(_ image: CGImage, quality: CGFloat) -> CGImage? {
  let data = NSMutableData()
  guard
    let dest = CGImageDestinationCreateWithData(
      data, UTType.jpeg.identifier as CFString, 1, nil)
  else { return nil }
  CGImageDestinationAddImage(
    dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
  guard CGImageDestinationFinalize(dest) else { return nil }
  guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
  return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

// MARK: - Embedding

func featurePrint(of image: CGImage, revision: Int) -> VNFeaturePrintObservation? {
  let request = VNGenerateImageFeaturePrintRequest()
  request.revision = revision
  let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
  try? handler.perform([request])
  return request.results?.first
}

func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
  var d = Float(0)
  guard (try? a.computeDistance(&d, to: b)) != nil else { return nil }
  return d
}

// MARK: - Stats

extension Array where Element == Float {
  func percentile(_ p: Double) -> Float {
    guard !isEmpty else { return .nan }
    let sorted = self.sorted()
    let index = Swift.max(0, Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[index]
  }
  var mean: Float { isEmpty ? .nan : reduce(0, +) / Float(count) }
}

func f(_ value: Float, _ places: Int = 3) -> String {
  value.isNaN ? "  —  " : String(format: "%.\(places)f", value)
}

// MARK: - Dataset

struct Sample {
  var product: String
  var url: URL
}

/// Every image under `root`, labelled.
///
/// Two layouts are accepted because the two data sources have different
/// shapes: a flat folder of one photo per product (what
/// `fetch_eval_images.py` produces, filename is the label) and the
/// class-directory layout the classifier training data uses.
func loadDataset(_ root: URL) throws -> [Sample] {
  let fm = FileManager.default
  let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "webp"]
  var samples: [Sample] = []

  guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
  else { throw Failure("cannot read \(root.path)") }

  let directories = entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
  if directories.isEmpty {
    for file in entries where imageExtensions.contains(file.pathExtension.lowercased()) {
      samples.append(Sample(product: file.deletingPathExtension().lastPathComponent, url: file))
    }
  } else {
    for dir in directories {
      let label = dir.lastPathComponent
      guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
      for file in files where imageExtensions.contains(file.pathExtension.lowercased()) {
        samples.append(Sample(product: label, url: file))
      }
    }
  }
  guard !samples.isEmpty else { throw Failure("no images found under \(root.path)") }
  return samples.sorted { $0.url.path < $1.url.path }
}

// MARK: - Robustness

func runRobustness(samples: [Sample], t: Thresholds, verbose: Bool) {
  print("── robustness ─────────────────────────────────────────────────────")
  print("\(samples.count) products · \(Variant.allCases.count) variants each · \(t.revisionName)\n")

  // One print per original, and one per variant. Products with an unreadable
  // image are dropped rather than counted as a miss — a decode failure is a
  // data problem and folding it in would flatter or damn the embedding for
  // something that is not its doing.
  struct Enrolled {
    var product: String
    var original: VNFeaturePrintObservation
    var originalSharpness: Double
    var variants: [(variant: Variant, print: VNFeaturePrintObservation, sharpness: Double)]
  }
  var enrolled: [Enrolled] = []
  var skipped: [String] = []

  for sample in samples {
    guard let image = loadImage(sample.url), let base = featurePrint(of: image, revision: t.revision)
    else {
      skipped.append(sample.product)
      continue
    }
    var variants: [(Variant, VNFeaturePrintObservation, Double)] = []
    for variant in Variant.allCases {
      guard let altered = variant.apply(image),
        let print = featurePrint(of: altered, revision: t.revision)
      else { continue }
      variants.append((variant, print, sharpness(of: altered)))
    }
    enrolled.append(
      Enrolled(
        product: sample.product, original: base, originalSharpness: sharpness(of: image),
        variants: variants))
  }
  if !skipped.isEmpty {
    print("skipped \(skipped.count) undecodable: \(skipped.prefix(6).joined(separator: ", "))\n")
  }
  guard enrolled.count >= 2 else {
    print("need at least 2 decodable products; got \(enrolled.count)")
    return
  }

  // Positives: original vs each of its own variants, each carrying the
  // sharpness of the frame it came from so the blur gate can be evaluated
  // against the same measurements rather than a separate run.
  var positives: [Float] = []
  var perVariant: [Variant: [Float]] = [:]
  var perVariantSharpness: [Variant: [Double]] = [:]
  var scored: [(distance: Float, sharpness: Double)] = []
  for item in enrolled {
    for row in item.variants {
      guard let d = distance(item.original, row.print) else { continue }
      positives.append(d)
      perVariant[row.variant, default: []].append(d)
      perVariantSharpness[row.variant, default: []].append(row.sharpness)
      scored.append((d, row.sharpness))
    }
  }

  // Negatives: original vs every other product's original. Variants are left
  // out of the negative set deliberately — a blurred *other* product is an
  // easier negative than a sharp one, and padding the set with easy negatives
  // is how a threshold gets talked into looking better than it is.
  var negatives: [Float] = []
  for i in enrolled.indices {
    for j in enrolled.indices where j > i {
      guard let d = distance(enrolled[i].original, enrolled[j].original) else { continue }
      negatives.append(d)
    }
  }

  print("same product, re-shot   n=\(positives.count)")
  print("   p10 \(f(positives.percentile(0.10)))   p50 \(f(positives.percentile(0.50)))   p90 \(f(positives.percentile(0.90)))   max \(f(positives.percentile(1.0)))")
  print("different products      n=\(negatives.count)")
  print("   min \(f(negatives.percentile(0.0)))   p10 \(f(negatives.percentile(0.10)))   p50 \(f(negatives.percentile(0.50)))\n")

  let overlap = positives.percentile(0.90) >= negatives.percentile(0.0)
  print("  separation: same-product p90 \(f(positives.percentile(0.90))) vs different-product min \(f(negatives.percentile(0.0)))")
  print("  \(overlap ? "OVERLAP — no single cutoff separates these" : "clean — a cutoff exists between them")\n")

  print("by variant (which second looks are hard)")
  let originalSharpness = enrolled.map(\.originalSharpness)
  print("   \("original".padding(toLength: 13, withPad: " ", startingAt: 0)) \("—".padding(toLength: 26, withPad: " ", startingAt: 0)) sharpness p50 \(f(Float(originalSharpness.reduce(0, +) / Double(max(1, originalSharpness.count))), 2))")
  for variant in Variant.allCases {
    let values = perVariant[variant] ?? []
    let sharp = (perVariantSharpness[variant] ?? []).map(Float.init)
    let over = values.filter { $0 > t.maxDistance }.count
    print("   \(variant.label.padding(toLength: 13, withPad: " ", startingAt: 0)) p50 \(f(values.percentile(0.50)))  p90 \(f(values.percentile(0.90)))  over cutoff \(String(format: "%2d", over))/\(values.count)   sharpness p50 \(f(sharp.percentile(0.50), 2))")
  }
  print("")

  // The blur gate and the distance cutoff are one decision in two halves: the
  // gate decides which frames the embedding is ever asked about. Evaluating
  // the cutoff without it overstates the failure rate, because the app would
  // never have shown it those frames — but only if the gate actually catches
  // them, which is the thing nobody had measured.
  runSharpnessGate(scored: scored, baseline: originalSharpness, t: t)

  // A cutoff is only meaningful against both distributions at once, so sweep
  // it and print what each choice costs on each side.
  print("threshold sweep (cutoff → recall on re-shots / false accepts on different products)")
  var best: (cut: Float, recall: Float, fpr: Float)?
  for step in stride(from: Float(0.20), through: Float(1.20), by: 0.04) {
    let recall = Float(positives.filter { $0 <= step }.count) / Float(max(1, positives.count))
    let fpr = Float(negatives.filter { $0 <= step }.count) / Float(max(1, negatives.count))
    let marker = abs(step - t.maxDistance) < 0.02 ? "  ← shipping" : ""
    if verbose || marker.isEmpty == false || Int((step * 100).rounded()) % 8 == 0 {
      print("   \(f(step, 2))   recall \(f(recall * 100, 1))%   false accept \(f(fpr * 100, 1))%\(marker)")
    }
    // "Best" here means the most recall available at zero false accepts. A
    // false accept is the expensive error: it names the wrong food.
    if fpr == 0 { best = (step, recall, fpr) }
  }
  if let best {
    print("\n  widest cutoff with zero false accepts: \(f(best.cut, 2)) (recall \(f(best.recall * 100, 1))%)")
    print("  shipping cutoff: \(f(t.maxDistance, 2))")
  }
  print("")
}

// MARK: - The blur gate

/// Does rejecting blurred frames remove the frames the embedding gets wrong?
///
/// Two things could be true and only one is useful. The gate might reject
/// blurred frames *and* plenty of good ones, in which case it is trading
/// recall for nothing. Or the frames it rejects might be exactly the ones over
/// the distance cutoff, in which case it converts a wrong answer into a
/// slightly later right one — a frame skipped is a frame re-shot a moment
/// later, which costs nothing on a live feed.
///
/// So this reports both sides at every gate value: what fraction of frames the
/// gate throws away, and how much better the survivors are.
func runSharpnessGate(
  scored: [(distance: Float, sharpness: Double)], baseline: [Double], t: Thresholds
) {
  guard !scored.isEmpty else { return }
  print("blur gate (sharpness floor → what survives, and how good the survivors are)")

  let ungatedRecall = Float(scored.filter { $0.distance <= t.maxDistance }.count) / Float(scored.count)
  print("   no gate        keeps 100.0%   of survivors, \(f(ungatedRecall * 100, 1))% match")

  var recommended: (floor: Double, kept: Float, recall: Float)?
  for step in stride(from: 0.10, through: 0.90, by: 0.05) {
    let survivors = scored.filter { $0.sharpness >= step }
    guard !survivors.isEmpty else { continue }
    let kept = Float(survivors.count) / Float(scored.count)
    let recall = Float(survivors.filter { $0.distance <= t.maxDistance }.count) / Float(survivors.count)
    let shipping = t.sharpnessFloor.map { abs(step - Double($0)) < 0.025 } ?? false
    print("   floor \(f(Float(step), 2))     keeps \(f(kept * 100, 1))%   of survivors, \(f(recall * 100, 1))% match\(shipping ? "   ← shipping" : "")")
    // The gate earns its place where the survivors are essentially all
    // matches. Past that it is discarding usable frames for nothing.
    if recall >= 0.98, recommended == nil { recommended = (step, kept, recall) }
  }
  if let recommended {
    print("\n   lowest floor where ≥98% of survivors match: \(f(Float(recommended.floor), 2)) (keeps \(f(recommended.kept * 100, 1))% of frames)")
  }
  guard let shipping = t.sharpnessFloor else {
    print("   shipping floor: ScanSharpness.swift not found\n")
    return
  }
  print("   shipping floor: \(f(shipping, 2))")

  // Sharpness is not comparable across image sources, and saying so is the
  // whole point of printing it. The shipping floor was tuned against luma
  // planes straight off a camera; a downloaded front-of-pack JPEG has been
  // resized and recompressed by someone else first, so it carries far less
  // high-frequency energy at every level of actual focus. Comparing the two
  // numbers directly would "prove" the gate rejects sharp photographs.
  //
  // What *does* transfer is the ordering — blurred frames score far below
  // their own originals, on the same metric, in the same run — and that is
  // what the recall column above is testing.
  let median = baseline.sorted()[baseline.count / 2]
  if Double(shipping) > median {
    print("""

             NOTE: the median *unmodified* image here scores \(f(Float(median), 2)), below the
             shipping floor of \(f(shipping, 2)). These are web-sourced JPEGs, already resized
             and recompressed; camera luma planes score much higher at the same
             focus. Read the ordering (blur far below its own original), not the
             absolute floor. Calibrating sharpnessFloor needs frames captured
             by the app.
        """)
  }
  print("")
}

// MARK: - Retrieval

func runRetrieval(samples: [Sample], t: Thresholds, verbose: Bool) {
  print("── retrieval ──────────────────────────────────────────────────────")

  // Enrol from variants of each product's first photo, then query with the
  // remaining variants. With one photo per product that is the only honest
  // split available — and it is also the app's real situation, where a
  // product is enrolled from the shot the user confirmed and queried from a
  // different look at the same jar later.
  struct Catalog {
    var product: String
    var prints: [VNFeaturePrintObservation]
  }
  var catalog: [Catalog] = []
  var queries: [(product: String, variant: String, print: VNFeaturePrintObservation)] = []

  for sample in samples {
    guard let image = loadImage(sample.url), let base = featurePrint(of: image, revision: t.revision)
    else { continue }
    var enrolPrints = [base]
    var queryPrints: [(String, VNFeaturePrintObservation)] = []
    for (index, variant) in Variant.allCases.enumerated() {
      guard let altered = variant.apply(image),
        let print = featurePrint(of: altered, revision: t.revision)
      else { continue }
      // The first few variants stand in for the extra views `remember` keeps;
      // everything after is a query. `viewsPerProduct` counts the original.
      if index < t.viewsPerProduct - 1 {
        enrolPrints.append(print)
      } else {
        queryPrints.append((variant.label, print))
      }
    }
    catalog.append(Catalog(product: sample.product, prints: enrolPrints))
    for (label, print) in queryPrints {
      queries.append((sample.product, label, print))
    }
  }

  guard catalog.count >= 2, !queries.isEmpty else {
    print("not enough decodable data for retrieval\n")
    return
  }
  print("\(catalog.count) products enrolled (\(t.viewsPerProduct) views each) · \(queries.count) queries")
  print("rule: distance ≤ \(f(t.maxDistance, 2)) and margin ≥ \(f(t.minMargin, 2))\n")

  var hits = 0
  var abstentions = 0
  var wrong: [(query: String, named: String, distance: Float, margin: Float)] = []

  for query in queries {
    // Best distance per product, not per stored view — matching `match`.
    var ranked: [(product: String, distance: Float)] = []
    for entry in catalog {
      var best = Float.greatestFiniteMagnitude
      for stored in entry.prints {
        guard let d = distance(query.print, stored) else { continue }
        best = min(best, d)
      }
      guard best < .greatestFiniteMagnitude else { continue }
      ranked.append((entry.product, best))
    }
    ranked.sort { $0.distance < $1.distance }
    guard let verdict = winner(among: ranked.map(\.distance), t) else {
      abstentions += 1
      continue
    }
    let named = ranked[verdict.index].product
    if named == query.product {
      hits += 1
    } else {
      wrong.append((query.product, named, verdict.distance, verdict.margin))
    }
  }

  let total = Float(queries.count)
  print("  named correctly   \(hits)/\(queries.count)   \(f(Float(hits) / total * 100, 1))%")
  print("  abstained         \(abstentions)/\(queries.count)   \(f(Float(abstentions) / total * 100, 1))%   (costs one confirmation tap)")
  print("  named wrongly     \(wrong.count)/\(queries.count)   \(f(Float(wrong.count) / total * 100, 1))%   (puts wrong food in the pantry)")

  if !wrong.isEmpty {
    print("\n  wrong names:")
    for row in wrong.prefix(verbose ? 100 : 10) {
      print("     \(row.query) → \(row.named)   d=\(f(row.distance)) margin=\(f(row.margin))")
    }
  }
  print("")
}

// MARK: - Entry point

/// Top-level code rather than `@main`: this is one file handed straight to
/// `swiftc`, and in that mode the compiler treats it as a script. `@main` here
/// needs `-parse-as-library`, which every caller would then have to remember.
func run() {
    var dataPath = "eval_data/real_products"
    var mode = "all"
    var verbose = false
    var root = FileManager.default.currentDirectoryPath

    var args = Array(CommandLine.arguments.dropFirst())
    while let arg = args.first {
      args.removeFirst()
      switch arg {
      case "--data": dataPath = args.isEmpty ? dataPath : args.removeFirst()
      case "--mode": mode = args.isEmpty ? mode : args.removeFirst()
      case "--root": root = args.isEmpty ? root : args.removeFirst()
      case "--verbose", "-v": verbose = true
      case "--help", "-h":
        print("""
          embed_eval — measures VisualProductMemory's embedding offline.

            --data <dir>   images: a flat folder (filename is the label) or
                           class subdirectories. default eval_data/real_products
            --mode <m>     robustness | retrieval | all   (default all)
            --root <dir>   repo root, for locating VisualProductMemory.swift
            --verbose      full sweep rows and every wrong name

          Point it at photographs. training_data/ is synthetic and every
          threshold looks perfect on it.
          """)
        return
      default:
        FileHandle.standardError.write(Data("unknown argument \(arg)\n".utf8))
        exit(2)
      }
    }

    let rootURL = URL(fileURLWithPath: root)
    let thresholds: Thresholds
    let samples: [Sample]
    do {
      thresholds = try Thresholds.load(root: rootURL)
      samples = try loadDataset(URL(fileURLWithPath: dataPath, relativeTo: rootURL))
    } catch {
      FileHandle.standardError.write(Data("\(error)\n".utf8))
      exit(1)
    }

    print("")
    print("embedding  \(thresholds.revisionName)")
    print("thresholds maxDistance \(f(thresholds.maxDistance, 2))  minMargin \(f(thresholds.minMargin, 2))  minNovelty \(f(thresholds.minNovelty, 2))  views \(thresholds.viewsPerProduct)")
    print("data       \(dataPath)  (\(samples.count) images)")
    print("")

    if mode == "all" || mode == "robustness" {
      runRobustness(samples: samples, t: thresholds, verbose: verbose)
    }
    if mode == "all" || mode == "retrieval" {
      runRetrieval(samples: samples, t: thresholds, verbose: verbose)
    }
}

run()
