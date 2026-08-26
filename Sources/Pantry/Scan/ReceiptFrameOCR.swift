import CoreGraphics
import Foundation
import Vision

/// Reads the printed rows off a captured receipt photo, on the phone.
///
/// Recognition left the device wholesale (see `ScanService`'s header), and for
/// shelves it is staying there — naming a jar from its shape is a vision
/// model's job. A receipt is not a scene, though; it is *text*, and measured
/// side by side the OS's OCR engine reads a till photo the vision models
/// cannot: 100% of printed lines captured against 41%, through tilt, blur,
/// shadow and recompression alike (`scripts/receipt_bench.py`). So the paper
/// is read here, and only the language work — expanding "GV WHL MLK GAL" into
/// "whole milk" — goes to the Worker, as the exact text Vision read.
/// `ScanService.scan` owns that routing and its fallbacks.
enum ReceiptFrameOCR {
  /// One piece of recognised text and where it sat in the frame, in Vision's
  /// normalized coordinates (origin bottom-left).
  struct Fragment: Equatable, Sendable {
    var text: String
    var box: CGRect
  }

  /// The receipt's printed rows, top to bottom, for one captured JPEG.
  ///
  /// Vision's work happens off the main actor — `.accurate` on a full frame
  /// is tens of milliseconds of CPU, and the camera UI is mid-animation.
  static func rows(fromJPEG data: Data) async throws -> [String] {
    let fragments = try await Task.detached(priority: .userInitiated) {
      try recognize(data)
    }.value
    return mergedRows(fragments)
  }

  private static func recognize(_ data: Data) throws -> [Fragment] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    // Receipts are abbreviations, prices and SKUs; the language model behind
    // correction "fixes" exactly those into different words.
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ScanLexicon.recognitionLanguages
    try VNImageRequestHandler(data: data, options: [:]).perform([request])
    return (request.results ?? []).compactMap { observation in
      guard let top = observation.topCandidates(1).first else { return nil }
      return Fragment(text: top.string, box: observation.boundingBox)
    }
  }

  /// Fragments joined into visual rows.
  ///
  /// A till prints the item at the left margin and the price at the right,
  /// and Vision reports those as separate observations on one line. The
  /// Worker's expander and the offline parser both want "GV WHL MLK GAL 3.48"
  /// as a single row, so fragments are sorted top-to-bottom, grouped while
  /// their vertical centres stay within roughly half a line height, and each
  /// group is joined left-to-right.
  static func mergedRows(_ fragments: [Fragment]) -> [String] {
    let sorted = fragments.sorted { $0.box.midY > $1.box.midY }
    var groups: [[Fragment]] = []
    for fragment in sorted {
      if var last = groups.last, let anchor = last.first,
        abs(fragment.box.midY - anchor.box.midY) < max(anchor.box.height, fragment.box.height) * 0.6
      {
        last.append(fragment)
        groups[groups.count - 1] = last
      } else {
        groups.append([fragment])
      }
    }
    return groups.compactMap { group in
      let row = group.sorted { $0.box.minX < $1.box.minX }
        .map(\.text)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return row.isEmpty ? nil : row
    }
  }

  /// True when the rows carry enough print to be worth expanding — the gate
  /// between "send the text" and "send the photo after all".
  static func looksLikeReceiptText(_ rows: [String]) -> Bool {
    rows.count(where: { $0.count >= 3 && $0.contains(where: \.isLetter) }) >= 2
  }
}
