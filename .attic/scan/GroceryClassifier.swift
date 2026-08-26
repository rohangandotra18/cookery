import CoreImage
import CoreML
import CoreVideo
import Foundation
import UIKit
import Vision

// MARK: - Shared model plumbing

/// Loads and runs a bundled CoreML vision model.
///
/// Two things this type exists for, both of which are easy to get wrong:
///
/// 1. **Thread safety.** `VNCoreMLModel` is not safe to use from more than one
///    thread at a time. The scan pipeline runs up to four refine tasks
///    concurrently, so every inference goes through one lock. Inference is
///    Neural Engine bound and serialises in the driver anyway, so the lock
///    costs throughput nothing while removing a real crash.
/// 2. **Request reuse.** Building a `VNCoreMLRequest` per frame re-walks the
///    model description each time. One request is built at load and reused.
private final class VisionModel: @unchecked Sendable {
  private let lock = NSLock()
  private let request: VNCoreMLRequest

  init?(resource: String) {
    guard let mlModel = VisionModel.loadMLModel(resource: resource),
      VisionModel.isFitForCamera(mlModel),
      let visionModel = try? VNCoreMLModel(for: mlModel)
    else { return nil }
    request = VNCoreMLRequest(model: visionModel)
  }

  /// Run the model over one image. `option` is applied per call because the
  /// right choice differs between a pre-cropped region and a full frame.
  func perform(
    option: VNImageCropAndScaleOption,
    handler: @autoclosure () -> VNImageRequestHandler
  ) -> [VNObservation] {
    lock.lock()
    defer { lock.unlock() }
    request.imageCropAndScaleOption = option
    do {
      try handler().perform([request])
    } catch {
      return []
    }
    return request.results ?? []
  }

  // MARK: Loading

  /// Refuses a model trained on drawings rather than photographs.
  ///
  /// `scripts/generate_training_data.py` produces flat-colour shapes with the
  /// class name printed across them. That is enough to exercise the pipeline
  /// end to end and nothing like what a camera sees. A closed-set classifier
  /// given out-of-distribution input still returns a confident winner — the
  /// synthetic model scores a plain gaussian blob as `tuna` at 0.97 — so a
  /// model built from that data does nothing but seed the review list with
  /// invented names. Refusing it here puts the scan on the OCR and barcode
  /// path it already takes when no model is bundled at all.
  ///
  /// The stamp is written by `scripts/train_grocery_classifier.py` from
  /// `training_data/PROVENANCE.json`. Retrain on photographs, set `synthetic`
  /// to false, and the model loads with no change here.
  private static func isFitForCamera(_ model: MLModel) -> Bool {
    let creator = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
    return creator?["trainingData"]?.lowercased() != "synthetic"
  }


  /// Built fresh per load rather than held in a static: `MLModelConfiguration`
  /// is a mutable class and not `Sendable`, and it is only wanted for the
  /// handful of milliseconds a model takes to load.
  private static func configuration() -> MLModelConfiguration {
    let config = MLModelConfiguration()
    // Let CoreML pick the Neural Engine when the model can run there and fall
    // back to GPU/CPU when it cannot. Without this the default is `.all`
    // already, but stating it keeps the intent explicit alongside the
    // low-precision hint, which is what actually buys speed on the GPU path.
    config.computeUnits = .all
    config.allowLowPrecisionAccumulationOnGPU = true
    return config
  }

  private static func loadMLModel(resource: String) -> MLModel? {
    let bundle = Bundle(for: PantryModel.self)
    // Preferred: an already-compiled model directory shipped in the app.
    if let url = bundle.url(forResource: resource, withExtension: "mlmodelc"),
      let model = try? MLModel(contentsOf: url, configuration: configuration())
    {
      return model
    }
    // Fallback: a raw `.mlmodel` source. `MLModel(contentsOf:)` only accepts
    // compiled models, so this has to be compiled first. Compilation takes a
    // second or two, so the result is cached in Caches and reused.
    guard let source = bundle.url(forResource: resource, withExtension: "mlmodel") else {
      return nil
    }
    if let cached = cachedCompiledURL(for: resource),
      FileManager.default.fileExists(atPath: cached.path),
      let model = try? MLModel(contentsOf: cached, configuration: configuration())
    {
      return model
    }
    guard let compiled = try? MLModel.compileModel(at: source) else { return nil }
    if let cached = cachedCompiledURL(for: resource) {
      try? FileManager.default.removeItem(at: cached)
      if (try? FileManager.default.copyItem(at: compiled, to: cached)) != nil,
        let model = try? MLModel(contentsOf: cached, configuration: configuration())
      {
        return model
      }
    }
    return try? MLModel(contentsOf: compiled, configuration: configuration())
  }

  private static func cachedCompiledURL(for resource: String) -> URL? {
    try? FileManager.default
      .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("\(resource).mlmodelc")
  }
}

/// Turns a training-directory label (`tomato_ketchup`) into something fit to
/// show a person (`Tomato Ketchup`). Labels come straight from the folder
/// names the model was trained on, so without this the pantry ends up holding
/// rows literally named "whole_milk".
enum GroceryLabel {
  /// Labels a training set may use to mean "none of the above". A model with
  /// one of these classes can abstain, which is the single most effective way
  /// to stop a closed-set classifier confidently naming a wall.
  static let negatives: Set<String> = ["background", "unknown", "other", "none", "not_grocery"]

  static func isNegative(_ label: String) -> Bool {
    negatives.contains(label.lowercased())
  }

  static func display(_ label: String) -> String {
    label
      .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
      .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
      .joined(separator: " ")
  }
}

// MARK: - Classifier

/// On-device grocery product recognition using a CoreML image classifier.
///
/// This is the Penn State food-recognition approach: a transfer-learned
/// image classifier trained on grocery product images, running entirely
/// on-device. It identifies products by *appearance*, not by reading text — so
/// it works on fresh produce, jars with worn labels, foreign-language
/// packaging, and anything else OCR cannot handle.
///
/// The classifier is used as a fallback in the scan pipeline: when OCR and
/// barcode detection fail to clear the identity gate but a package region was
/// detected, the cropped region is sent through the classifier. A confident
/// classification names the candidate without any network call.
///
/// `isAvailable` is false when no model is bundled *or* when the bundled model
/// was trained on synthetic data (see `VisionModel.isFitForCamera`, and the
/// README). In both cases every call returns nil and the pipeline falls back to
/// the OCR and barcode path unchanged. That is the state the app ships in
/// today.
enum GroceryClassifier {
  /// The bundled model, loaded once. Nil when no model ships in the app.
  nonisolated(unsafe) private static let model = VisionModel(resource: "GroceryClassifier")

  /// True when a trained model is bundled in the app.
  static var isAvailable: Bool { model != nil }

  /// Absolute probability floor for accepting a classification.
  ///
  /// Deliberately far above a naive 0.5. The model is a closed set of a few
  /// dozen classes whose probabilities always sum to one, so *every* input
  /// gets a winner — a hand, a shelf edge, a brand the model has never seen.
  /// The floor is the first of two defences against that.
  static let minConfidence = 0.75

  /// Minimum lead the top class must hold over the runner-up.
  ///
  /// The second and more important defence. Out-of-domain input tends to
  /// produce a flat distribution — 0.31 / 0.28 / 0.19 — which can still clear
  /// an absolute floor once the class count is small, while a genuine match
  /// leaves the runner-up far behind. Requiring a lead is what distinguishes
  /// "this is clearly rice" from "rice is the least-bad of thirty-one".
  static let minMargin = 0.30

  /// Result of a classification pass.
  struct Classification: Sendable {
    /// Display-formatted name, e.g. `Tomato Ketchup`.
    var label: String
    /// The raw training label, e.g. `tomato_ketchup`. Use this for keys and
    /// dedupe, never for anything the user reads.
    var rawLabel: String
    var confidence: Double
    /// How far ahead of the runner-up the winner finished.
    var margin: Double
  }

  /// Classify a cropped region of a pixel buffer.
  static func classify(
    pixel: CVPixelBuffer,
    box: CGRect,
    orientation: CGImagePropertyOrientation,
    minConfidence: Double = minConfidence,
    minMargin: Double = minMargin
  ) -> Classification? {
    guard let model else { return nil }
    // Vision boxes for this frame are relative to the image after `orientation`
    // is applied, so orient before cropping.
    let oriented = CIImage(cvPixelBuffer: pixel).oriented(orientation)
    guard let cgImage = ScanCrop.cgImage(from: oriented, cropping: box) else { return nil }
    let results = model.perform(
      // The region is already localised on the product, so squeeze the whole
      // crop into the model's input. `.centerCrop` would throw away the ends
      // of a tall bottle or a wide cereal box before the model ever sees them.
      option: .scaleFill,
      handler: VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
    )
    return best(from: results, minConfidence: minConfidence, minMargin: minMargin)
  }

  /// Classify a cropped region of a still photo (the shelf-reader path).
  static func classify(
    image: UIImage,
    box: CGRect,
    minConfidence: Double = minConfidence,
    minMargin: Double = minMargin
  ) -> Classification? {
    guard let model, let cgImage = image.cgImage else { return nil }
    let oriented = CIImage(cgImage: cgImage).oriented(ScanGeometry.visionOrientation(image))
    guard let crop = ScanCrop.cgImage(from: oriented, cropping: box) else { return nil }
    let results = model.perform(
      option: .scaleFill,
      handler: VNImageRequestHandler(cgImage: crop, orientation: .up, options: [:])
    )
    return best(from: results, minConfidence: minConfidence, minMargin: minMargin)
  }

  /// Classify a crop the caller has already cut out.
  static func classify(
    crop: CGImage,
    minConfidence: Double = minConfidence,
    minMargin: Double = minMargin
  ) -> Classification? {
    guard let model else { return nil }
    let results = model.perform(
      // The crop is already localised on the product, so squeeze all of it into
      // the model's input. `.centerCrop` would throw away the ends of a tall
      // bottle or a wide cereal box before the model ever saw them.
      option: .scaleFill,
      handler: VNImageRequestHandler(cgImage: crop, orientation: .up, options: [:])
    )
    return best(from: results, minConfidence: minConfidence, minMargin: minMargin)
  }

  /// Applies the floor-and-margin gate to a Vision result set.
  private static func best(
    from results: [VNObservation],
    minConfidence: Double,
    minMargin: Double
  ) -> Classification? {
    let ranked = (results as? [VNClassificationObservation])?
      .sorted { $0.confidence > $1.confidence } ?? []
    guard let top = ranked.first else { return nil }
    // An explicit "none of the above" class winning is a rejection, not a
    // result — that is the whole point of training one.
    guard !GroceryLabel.isNegative(top.identifier) else { return nil }
    let confidence = Double(top.confidence)
    let runnerUp = ranked.dropFirst().first.map { Double($0.confidence) } ?? 0
    let margin = confidence - runnerUp
    guard confidence >= minConfidence, margin >= minMargin else { return nil }
    return Classification(
      label: GroceryLabel.display(top.identifier),
      rawLabel: top.identifier,
      confidence: confidence,
      margin: margin
    )
  }
}

// MARK: - Detector

/// Multi-product object detection using a CoreML detector model.
///
/// Unlike the classifier (which takes a single crop and returns one label),
/// the detector takes the full frame and returns bounding boxes + labels for
/// every product it recognizes in one pass. This is the Amazon Fresh / Penn
/// State CV approach: one inference per frame finds all items at once.
///
/// When no model is bundled, `isAvailable` is false and detection returns
/// empty — the pipeline falls back to OCR + rectangle detection.
enum GroceryDetector {
  nonisolated(unsafe) private static let model = VisionModel(resource: "GroceryDetector")

  static var isAvailable: Bool { model != nil }

  static let minConfidence = 0.5

  struct Detection: Sendable {
    /// Display-formatted name, e.g. `Tomato Ketchup`.
    var label: String
    /// The raw training label. Use this for keys and dedupe.
    var rawLabel: String
    var confidence: Double
    var box: CGRect  // Vision-normalized (origin bottom-left)
  }

  /// Detect grocery products in a full pixel buffer. Returns all detections
  /// above the confidence threshold, strongest first, with overlapping boxes
  /// for the same product merged.
  static func detect(
    pixel: CVPixelBuffer,
    orientation: CGImagePropertyOrientation,
    minConfidence: Double = minConfidence
  ) -> [Detection] {
    guard let model else { return [] }
    let results = model.perform(
      option: .scaleFill,
      handler: VNImageRequestHandler(cvPixelBuffer: pixel, orientation: orientation, options: [:])
    )
    guard let observations = results as? [VNRecognizedObjectObservation] else { return [] }
    let found = observations.compactMap { obs -> Detection? in
      guard let top = obs.labels.max(by: { $0.confidence < $1.confidence }),
        Double(top.confidence) >= minConfidence,
        !GroceryLabel.isNegative(top.identifier)
      else { return nil }
      return Detection(
        label: GroceryLabel.display(top.identifier),
        rawLabel: top.identifier,
        confidence: Double(top.confidence),
        box: obs.boundingBox
      )
    }
    return suppressOverlaps(found)
  }

  /// Non-maximum suppression across the frame. Detector models routinely emit
  /// several boxes for one jar; without this the scan registers the same item
  /// two or three times and inflates its count.
  private static func suppressOverlaps(_ detections: [Detection]) -> [Detection] {
    var kept: [Detection] = []
    for detection in detections.sorted(by: { $0.confidence > $1.confidence }) {
      let duplicate = kept.contains {
        $0.rawLabel == detection.rawLabel && ScanClustering.iou($0.box, detection.box) > 0.45
      }
      if !duplicate { kept.append(detection) }
    }
    return kept
  }
}
