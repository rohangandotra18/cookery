#!/usr/bin/env python3
"""
Train a CoreML grocery product classifier using Create ML.

This implements the Penn State food-recognition approach: a transfer-learned
image classifier that identifies grocery products by visual appearance.

PREREQUISITES:
  - macOS 15+ with Xcode 16+
  - A folder of training images organized as labeled directories:
      training_data/
        tomato_ketchup/
          img001.jpg
          ...
        whole_milk/
          img001.jpg
          ...
        background/          <- see "The background class" below
          img001.jpg
          ...

USAGE:
  python3 scripts/train_grocery_classifier.py --data training_data/ --augment

OUTPUT (all in Sources/Pantry/Resources/):
  - GroceryClassifier.mlmodelc   compiled model, what the app actually loads
  - GroceryClassifier.mlmodel    source model, for Xcode/Netron inspection
  - GroceryClassifierLabels.json
  - GroceryClassifierMetrics.json  accuracy on train/validation/test

THE BACKGROUND CLASS
  An image classifier is a closed set: its probabilities always sum to one, so
  every input gets a winner, including a hand, a shelf edge, or a brand it has
  never seen. The app defends against that with a probability floor and a
  top-1-over-top-2 margin (see GroceryClassifier.swift), but the far stronger
  fix is at the data level — give the model a way to say "none of these".

  Add a `background/` directory of a few hundred non-grocery photos: kitchen
  counters, hands, floors, shelf edges, appliances, packaging from categories
  the model does not cover. The app treats a winning `background` prediction as
  a rejection. This script warns when the class is missing.

READING THE METRICS
  Validation accuracy is measured on data the model saw during training-time
  selection, so it flatters. The test split is held out before training begins
  and touched exactly once, which makes it the only number worth quoting. A
  large train-vs-test gap means memorised images, usually near-duplicates
  across the split.
"""

import argparse
import json
import random
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png", ".heic", ".heif", ".bmp", ".tiff"}
NEGATIVE_CLASSES = {"background", "unknown", "other", "none", "not_grocery"}

SWIFT_TEMPLATE = '''import CreateML
import CoreML
import Foundation

let trainURL = URL(fileURLWithPath: "{train_path}")
let testURL = URL(fileURLWithPath: "{test_path}")
let outputDir = URL(fileURLWithPath: "{output_path}")

let params = MLImageClassifier.ModelParameters(
    validation: .split(strategy: .automatic),
    maxIterations: {max_iterations},
    augmentation: {augmentation_options},
    // Pin the feature extractor. Left unspecified, Create ML picks whatever
    // the current OS considers newest, so two runs months apart can produce
    // models of different size and accuracy from identical data.
    algorithm: .transferLearning(
        featureExtractor: .scenePrint(revision: 2),
        classifier: .logisticRegressor
    )
)

print("Training grocery classifier from: \\(trainURL.path)")
print("This may take several minutes...")

let model = try MLImageClassifier(
    trainingData: .labeledDirectories(at: trainURL),
    parameters: params
)

// Metrics. Create ML reports error rates; accuracy reads better.
func accuracy(_ metrics: MLClassifierMetrics) -> Double {{
    (1.0 - metrics.classificationError) * 100
}}

let trainingAccuracy = accuracy(model.trainingMetrics)
let validationAccuracy = accuracy(model.validationMetrics)
var testAccuracy: Double? = nil
var perClass: [String: [String: Double]] = [:]

if FileManager.default.fileExists(atPath: testURL.path) {{
    let evaluation = model.evaluation(on: .labeledDirectories(at: testURL))
    testAccuracy = accuracy(evaluation)
    // Per-class precision and recall: an overall number hides the one class
    // that never fires, which is exactly the class worth knowing about.
    let precisions = evaluation.precisionRecall
    for row in 0..<precisions.rows.count {{
        let entry = precisions.rows[row]
        guard let label = entry["Class Label"]?.stringValue else {{ continue }}
        let precision = entry["Precision"]?.doubleValue ?? 0
        let recall = entry["Recall"]?.doubleValue ?? 0
        perClass[label] = ["precision": precision, "recall": recall]
    }}
}}

let metadata = MLModelMetadata(
    author: "Cookery",
    shortDescription: "Grocery product classifier for shelf scanning.",
    license: nil,
    version: "{version}",
    additional: [
        // Read by GroceryClassifier at load. A model built from drawings is
        // refused rather than pointed at a camera.
        "trainingData": "{training_data_kind}",
        "trainingAccuracy": String(format: "%.2f", trainingAccuracy),
        "validationAccuracy": String(format: "%.2f", validationAccuracy),
        "testAccuracy": testAccuracy.map {{ String(format: "%.2f", $0) }} ?? "n/a",
    ]
)

let modelURL = outputDir.appendingPathComponent("GroceryClassifier.mlmodel")
try? FileManager.default.removeItem(at: modelURL)
try model.write(to: modelURL, metadata: metadata)
print("Model written to: \\(modelURL.path)")

// Compile it. The app loads `.mlmodelc`; an uncompiled `.mlmodel` dropped into
// Resources would be silently ignored at runtime.
let compiled = try MLModel.compileModel(at: modelURL)
let compiledURL = outputDir.appendingPathComponent("GroceryClassifier.mlmodelc")
try? FileManager.default.removeItem(at: compiledURL)
try FileManager.default.copyItem(at: compiled, to: compiledURL)
print("Compiled model written to: \\(compiledURL.path)")

let labels = (model.model.modelDescription.classLabels ?? []).compactMap {{ $0 as? String }}
let labelsURL = outputDir.appendingPathComponent("GroceryClassifierLabels.json")
let labelsData = try JSONSerialization.data(withJSONObject: labels, options: [.prettyPrinted, .sortedKeys])
try labelsData.write(to: labelsURL)

var metrics: [String: Any] = [
    "classes": labels.count,
    "trainingAccuracy": trainingAccuracy,
    "validationAccuracy": validationAccuracy,
    "perClass": perClass,
]
if let testAccuracy {{ metrics["testAccuracy"] = testAccuracy }}
let metricsURL = outputDir.appendingPathComponent("GroceryClassifierMetrics.json")
let metricsData = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
try metricsData.write(to: metricsURL)

print("")
print("Training complete!")
print(String(format: "  Classes:              %d", labels.count))
print(String(format: "  Training accuracy:    %.2f%%", trainingAccuracy))
print(String(format: "  Validation accuracy:  %.2f%%", validationAccuracy))
if let testAccuracy {{
    print(String(format: "  Test accuracy:        %.2f%%  (held out, the honest number)", testAccuracy))
}}
let weakest = perClass.filter {{ ($0.value["recall"] ?? 1) < 0.7 }}.keys.sorted()
if !weakest.isEmpty {{
    print("")
    print("  Classes recalled under 70% — add or clean images for these:")
    for label in weakest {{
        let recall = (perClass[label]?["recall"] ?? 0) * 100
        print(String(format: "    %-20@ %.0f%%", label as NSString, recall))
    }}
}}
'''


def class_dirs(root: Path):
    return sorted(d for d in root.iterdir() if d.is_dir() and not d.name.startswith("."))


def images_in(directory: Path):
    return sorted(
        f for f in directory.iterdir()
        if f.is_file() and f.suffix.lower() in IMAGE_SUFFIXES
    )


def audit(root: Path):
    """Report data problems before spending minutes on training."""
    dirs = class_dirs(root)
    if not dirs:
        sys.exit(f"No labeled directories found in {root}")

    counts = {d.name: len(images_in(d)) for d in dirs}
    print(f"Found {len(dirs)} classes, {sum(counts.values())} images.")

    empty = [name for name, n in counts.items() if n == 0]
    if empty:
        sys.exit(f"Classes with no images: {', '.join(empty)}")

    # Create ML needs enough per class to split train/validation meaningfully.
    thin = {name: n for name, n in counts.items() if n < 30}
    if thin:
        print("  WARNING: fewer than 30 images in: "
              + ", ".join(f"{k} ({v})" for k, v in sorted(thin.items())))

    # A class with many times more images than another dominates the loss and
    # becomes the model's default guess.
    smallest, largest = min(counts.values()), max(counts.values())
    if largest > smallest * 3:
        print(f"  WARNING: class imbalance {smallest}-{largest} images per class. "
              "The larger classes will be over-predicted.")

    if not NEGATIVE_CLASSES & set(counts):
        print("  WARNING: no `background/` class. Without one the model must "
              "name every image as some grocery, including hands, shelves and "
              "products it was never trained on. See the module docstring.")

    return counts


def split_out_test(root: Path, workdir: Path, fraction: float, seed: int):
    """Copy the data into train/ and test/ trees, holding out `fraction` per class.

    Splitting per class rather than globally keeps every class represented in
    the test set, which is what makes per-class recall meaningful.
    """
    train_root = workdir / "train"
    test_root = workdir / "test"
    rng = random.Random(seed)

    for directory in class_dirs(root):
        files = images_in(directory)
        rng.shuffle(files)
        held = int(len(files) * fraction) if fraction > 0 else 0
        # Never hold out so much that a class has too little left to learn from.
        held = min(held, max(0, len(files) - 10))
        test_files, train_files = files[:held], files[held:]
        for subset, dest_root in ((train_files, train_root), (test_files, test_root)):
            if not subset:
                continue
            dest = dest_root / directory.name
            dest.mkdir(parents=True, exist_ok=True)
            for f in subset:
                shutil.copy2(f, dest / f.name)

    held_total = sum(len(images_in(d)) for d in class_dirs(test_root)) if test_root.exists() else 0
    print(f"Held out {held_total} images as a test set ({fraction:.0%} per class).")
    return train_root, test_root


def provenance(root: Path):
    """How the training images were made, per training_data/PROVENANCE.json.

    Absent the file the data is assumed photographic, because that is what a
    directory someone assembled by hand almost always is; only the synthetic
    generator writes the marker.
    """
    marker = root / "PROVENANCE.json"
    if not marker.exists():
        return "photographic"
    try:
        record = json.loads(marker.read_text())
    except (OSError, ValueError):
        return "photographic"
    return "synthetic" if record.get("synthetic") else "photographic"


def run_create_ml(
    train_path, test_path, output_dir, augment, max_iterations, version, training_data_kind
):
    # Flips and exposure matter for shelf scanning specifically: a jar can face
    # either way on a shelf and lighting swings between a bright aisle and a
    # dim cupboard. Crop and rotation cover camera framing; blur covers motion.
    augmentation = "[.crop, .rotation, .blur, .flip, .exposure]" if augment else "[]"

    swift_code = SWIFT_TEMPLATE.format(
        train_path=str(train_path),
        test_path=str(test_path),
        output_path=str(output_dir),
        max_iterations=max_iterations,
        augmentation_options=augmentation,
        version=version,
        training_data_kind=training_data_kind,
    )

    with tempfile.NamedTemporaryFile(suffix=".swift", mode="w", delete=False) as f:
        f.write(swift_code)
        script_path = f.name

    print("Running Create ML training script...")
    result = subprocess.run(["swift", script_path], capture_output=True, text=True)
    print(result.stdout)
    if result.returncode != 0:
        print(f"Create ML failed with exit code {result.returncode}", file=sys.stderr)
        print(result.stderr, file=sys.stderr)
        sys.exit(1)
    for line in result.stderr.splitlines():
        if "error:" in line.lower():
            print("ERROR:", line, file=sys.stderr)

    Path(script_path).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(
        description="Train a CoreML grocery product classifier using Create ML."
    )
    parser.add_argument("--data", required=True, help="Path to training data (labeled directories).")
    parser.add_argument("--output", default="Sources/Pantry/Resources/",
                        help="Output directory for the model, labels and metrics.")
    parser.add_argument("--augment", action="store_true",
                        help="Enable data augmentation (crop, rotation, blur, flip, exposure). Recommended.")
    parser.add_argument("--iterations", type=int, default=50,
                        help="Max training iterations (default 50).")
    parser.add_argument("--test-split", type=float, default=0.15,
                        help="Fraction of each class held out for testing (default 0.15, 0 to disable).")
    parser.add_argument("--seed", type=int, default=1234,
                        help="Seed for the test split, so reruns compare like with like.")
    parser.add_argument("--version", default="1",
                        help="Version string stamped into the model metadata.")
    args = parser.parse_args()

    data_root = Path(args.data).resolve()
    if not data_root.is_dir():
        sys.exit(f"No such directory: {data_root}")

    output_dir = Path(args.output).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)

    audit(data_root)

    kind = provenance(data_root)
    if kind == "synthetic":
        print("")
        print("  NOTE: this data is marked synthetic in PROVENANCE.json. The model")
        print("  will be stamped as such and GroceryClassifier will refuse to load")
        print("  it, leaving the scan on its OCR and barcode path. Replace the")
        print("  images with photographs and set `synthetic` to false to enable it.")

    with tempfile.TemporaryDirectory(prefix="grocery-train-") as workdir:
        train_path, test_path = split_out_test(
            data_root, Path(workdir), args.test_split, args.seed
        )
        run_create_ml(
            train_path, test_path, output_dir, args.augment, args.iterations,
            args.version, kind,
        )

    print(f"\nDone! Model is in {output_dir}")
    print("Rebuild: xcodegen generate && xcodebuild")


if __name__ == "__main__":
    main()
