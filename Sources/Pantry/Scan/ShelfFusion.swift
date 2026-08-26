import CoreGraphics
import Foundation

/// One barcode as it was seen in a frame: the digits, and where they sat.
///
/// A plain value rather than a `VNBarcodeObservation`, so the fusion below
/// stays pure. Joining a code to a package is geometry, and geometry is
/// testable without a camera, a photo, or a faked Vision result.
struct BarcodeSight: Equatable, Sendable {
  var raw: String
  var canonical: String
  /// Normalized to the frame, origin bottom-left — Vision's space, the same
  /// one `OCRSpan.box` is in. Sharing the space is the whole point: it is
  /// what lets a code and a label be joined at all.
  var box: CGRect
  /// The check digit passed. A code that fails it is a misread, and naming a
  /// product from a misread is worse than naming nothing.
  var isReliable: Bool
}

/// One package, after a frame's evidence has been joined into a single row.
///
/// The two identity fields fail in opposite directions, which is why both are
/// carried. A barcode is exact but usually faces the back of the shelf; label
/// text faces the camera but comes back with 0/O swaps and half-read words.
/// When both are present the GTIN decides what the product is — it has a
/// check digit and the OCR does not — and the label text stays for display
/// and for the catalogue search that runs when the GTIN is not in the
/// catalogue yet.
struct FusedItem: Equatable, Sendable {
  /// The canonical GTIN, when a code with a valid check digit sat on this
  /// package. Nil is the common case on a shelf: codes face backwards.
  var gtin: String?
  /// The wording read off the package. Empty when only a code was found.
  var labelText: String
  /// Brand and product split out of `labelText`, when the lexicon knew one.
  var parsed: ParsedLabel?
  /// Where the package sits in the frame, normalized, origin bottom-left.
  var box: CGRect
  /// 0 is the top shelf. Counted from the top because that is how people say
  /// it — "top shelf, third from the left".
  var shelf: Int
  /// 0 is the leftmost package on its shelf.
  var slot: Int
  var confidence: Double

  /// What to send the catalogue when there is no GTIN to look up.
  var catalogQuery: String {
    LabelText.catalogQuery(parsed: parsed, ocr: labelText)
  }
}

/// Joins one frame's barcodes, words and package regions into shelf rows.
///
/// Everything here is pure. The frame arrives as three lists of boxes in one
/// coordinate space — `ShelfFrameReader` produces them from a single Vision
/// pass — and leaves as packages that know their own shelf and slot. No
/// network, no model, no quota, and the whole thing runs in microseconds.
///
/// The ordering of evidence matters and is deliberate:
///
///  1. **Label clusters are the anchors.** Text is what a shelf actually
///     shows the camera, and `ScanClustering` already groups words into
///     labels with tests behind it.
///  2. **Package regions only regroup.** A proposal that contains two label
///     clusters merges them; one that contains none is ignored. Region
///     proposals are the least reliable input here, so nothing depends on
///     them being right.
///  3. **Barcodes attach to anchors, or stand alone.** A code with no
///     readable label above it still identifies its product exactly, and is
///     worth more than every other signal in this file put together.
enum ShelfFusion {
  /// How far apart two package bases may sit, as a fraction of frame height,
  /// and still count as standing on the same board.
  static let shelfBaseSlack: CGFloat = 0.05

  /// A code sitting this far inside an anchor's box belongs to it outright,
  /// with no column reasoning needed.
  static let containedEnough: CGFloat = 0.5

  static func fuse(
    text: [OCRSpan] = [],
    barcodes: [BarcodeSight] = [],
    packages: [CGRect] = [],
    store: String = ""
  ) -> [FusedItem] {
    var anchors = self.anchors(text: text, packages: packages)
    attach(barcodes: barcodes, to: &anchors)
    return place(anchors, store: store)
  }

  /// A package under construction: at most one label, at most one code.
  struct Anchor: Equatable, Sendable {
    var label: OCRSpan?
    var barcode: BarcodeSight?
    var box: CGRect
  }

  // MARK: - Anchors

  /// Label clusters, regrouped by any package region that contains more than
  /// one of them.
  ///
  /// The regrouping is what a region proposal is for. `ScanClustering.stack`
  /// joins a brand to the product line under it only while they sit close
  /// together; on a tall jar, brand at the shoulder and product at the waist
  /// are further apart than that, and come back as two labels. A proposal
  /// that swallows both says they are one package after all.
  static func anchors(text: [OCRSpan], packages: [CGRect]) -> [Anchor] {
    let labels = ScanClustering.labels(from: text)
      .filter { ScanClustering.isLabelSized($0.box) && !LabelText.isJunk($0.text) }
    let regions = packages.filter(ScanClustering.isPackageSized)

    var claimed = Array(repeating: false, count: labels.count)
    var out: [Anchor] = []

    for region in regions {
      let inside = labels.indices.filter { index in
        !claimed[index] && ScanClustering.containment(region, labels[index].box) >= containedEnough
      }
      guard inside.count > 1 else { continue }
      for index in inside { claimed[index] = true }
      let merged = inside
        .map { labels[$0] }
        .sorted { $0.box.midY > $1.box.midY }
      out.append(
        Anchor(
          label: OCRSpan(
            text: merged.map(\.text).joined(separator: " "),
            box: merged.dropFirst().reduce(merged[0].box) { $0.union($1.box) },
            confidence: merged.map(\.confidence).min() ?? 0
          ),
          barcode: nil,
          box: region
        )
      )
    }

    for (index, label) in labels.enumerated() where !claimed[index] {
      // A proposal that contains this one label still gives a better box than
      // the words do — the words are a patch on the front of a package, the
      // proposal is the package.
      let region = regions.first { ScanClustering.containment($0, label.box) >= containedEnough }
      out.append(Anchor(label: label, barcode: nil, box: region ?? label.box))
    }

    return out
  }

  // MARK: - Barcodes

  /// Hands each reliable code to the package it sits on, or lets it stand as
  /// a package of its own.
  ///
  /// Codes are dealt largest first so that when two compete for one anchor,
  /// the one the camera saw most clearly wins the argument.
  static func attach(barcodes: [BarcodeSight], to anchors: inout [Anchor]) {
    let sights = barcodes
      .filter(\.isReliable)
      .sorted { area($0.box) > area($1.box) }

    for sight in sights {
      guard let index = bestAnchor(for: sight.box, in: anchors) else {
        // No label above it. Still a product, exactly identified.
        anchors.append(Anchor(label: nil, barcode: sight, box: sight.box))
        continue
      }
      // That package already has a code, so this is a second code on the
      // same package — a GS1 DataBar beside the UPC, a promotional sticker.
      // It is dropped rather than given a package of its own: an item that
      // is not on the shelf is a worse answer than a code that went unused.
      guard anchors[index].barcode == nil else { continue }
      anchors[index].barcode = sight
      // The code is part of the package, so the package is at least as big
      // as both. Only grow a box the words drew; a region proposal is
      // already a package outline and does not want stretching.
      if anchors[index].label?.box == anchors[index].box {
        anchors[index].box = anchors[index].box.union(sight.box)
      }
    }
  }

  /// How far below its own name a code may sit, counted in multiples of that
  /// name's height.
  ///
  /// A multiple rather than a distance, because the distance is not a fixed
  /// fraction of anything. On a tall jar photographed close up the name is at
  /// the shoulder and the code near the base, a sixth of the frame apart; on
  /// a shelf shot from across the kitchen the same pair are a fiftieth apart.
  /// What scales with the scene is the printing itself, so the name's own
  /// height is the ruler. Six is generous for one package and still short of
  /// the next shelf down, where the label is small and the pitch is large.
  static let codeReachInLabelHeights: CGFloat = 6

  /// Which anchor a box belongs to, if any.
  ///
  /// Containment first: a code printed inside a package outline needs no
  /// further argument.
  ///
  /// Otherwise the column rule — a code belongs to the nearest name above it
  /// that shares its column. *Nearest* is what makes it safe: the jar on the
  /// shelf below has its own name closer to its code than anything above it
  /// does, so a code cannot climb a shelf while its own label is legible.
  static func bestAnchor(for box: CGRect, in anchors: [Anchor]) -> Int? {
    var contained: (index: Int, score: CGFloat)?
    for (index, anchor) in anchors.enumerated() {
      let score = ScanClustering.containment(anchor.box, box)
      guard score >= containedEnough else { continue }
      if let current = contained, score <= current.score { continue }
      contained = (index, score)
    }
    if let contained { return contained.index }
    return nearestNameAbove(box, in: anchors)
  }

  /// The nearest label above this box in the same column, within reach.
  static func nearestNameAbove(_ box: CGRect, in anchors: [Anchor]) -> Int? {
    var best: (index: Int, gap: CGFloat)?
    for (index, anchor) in anchors.enumerated() {
      // A code cannot be owned by another code: an anchor with no label is a
      // package identified by its own barcode, not a name this one belongs to.
      guard let label = anchor.label else { continue }
      guard ScanClustering.sameColumn(anchor.box, box) else { continue }
      guard anchor.box.midY > box.midY else { continue }
      let gap = max(0, anchor.box.minY - box.maxY)
      guard gap <= label.box.height * codeReachInLabelHeights else { continue }
      if let current = best, gap >= current.gap { continue }
      best = (index, gap)
    }
    return best?.index
  }

  // MARK: - Shelves and slots

  /// Finished rows, in reading order: top shelf first, left to right.
  static func place(_ anchors: [Anchor], store: String) -> [FusedItem] {
    let boxes = anchors.map(\.box)
    let shelves = shelfIndices(of: boxes)
    var items: [FusedItem] = []

    for (index, anchor) in anchors.enumerated() {
      let text = anchor.label?.text ?? ""
      let ocrConfidence = anchor.label?.confidence ?? 0
      let parsed =
        text.isEmpty
        ? nil : LabelText.parse(ocr: text, ocrConfidence: ocrConfidence, store: store)
      let gtin = anchor.barcode?.canonical
      items.append(
        FusedItem(
          gtin: gtin,
          labelText: text,
          parsed: parsed,
          box: anchor.box,
          shelf: shelves[index],
          slot: 0,
          confidence: confidence(gtin: gtin, parsed: parsed, ocrConfidence: ocrConfidence)
        )
      )
    }

    items.sort {
      $0.shelf != $1.shelf ? $0.shelf < $1.shelf : $0.box.minX < $1.box.minX
    }
    var slot = 0
    for index in items.indices {
      if index > 0, items[index].shelf != items[index - 1].shelf { slot = 0 }
      items[index].slot = slot
      slot += 1
    }
    return items
  }

  /// A shelf number per box, 0 at the top.
  ///
  /// Boxes are walked top-down and each joins the highest existing row it
  /// belongs with, so the numbering comes out ordered without a second sort.
  static func shelfIndices(of boxes: [CGRect]) -> [Int] {
    var rows: [[Int]] = []
    let topDown = boxes.indices.sorted { boxes[$0].midY > boxes[$1].midY }

    for index in topDown {
      let hit = rows.firstIndex { row in
        row.contains { sharesShelf(boxes[$0], boxes[index]) }
      }
      if let hit {
        rows[hit].append(index)
      } else {
        rows.append([index])
      }
    }

    var out = Array(repeating: 0, count: boxes.count)
    for (shelf, row) in rows.enumerated() {
      for index in row { out[index] = shelf }
    }
    return out
  }

  /// Two packages stand on the same board.
  ///
  /// Bases first, because that is the physical fact: things on a shelf rest
  /// on it, so their bottoms line up even when a tall bottle stands next to
  /// a short tub. Height overlap is the fallback for boxes drawn round
  /// labels rather than packages, where the bottom edge means nothing.
  static func sharesShelf(_ a: CGRect, _ b: CGRect) -> Bool {
    if abs(a.minY - b.minY) <= shelfBaseSlack { return true }
    let overlap = max(0, min(a.maxY, b.maxY) - max(a.minY, b.minY))
    let shorter = min(a.height, b.height)
    guard shorter > 0.01 else { return false }
    return overlap / shorter >= 0.55
  }

  // MARK: - Confidence

  /// A valid GTIN is identity, full stop — it clears the gate on its own.
  /// Everything else is the label's word for it, scored as `LabelText` has
  /// always scored it.
  static func confidence(gtin: String?, parsed: ParsedLabel?, ocrConfidence: Double) -> Double {
    if gtin != nil { return ConfidenceGate.required }
    return parsed?.identityConfidence ?? ocrConfidence
  }

  private static func area(_ box: CGRect) -> CGFloat { box.width * box.height }
}
