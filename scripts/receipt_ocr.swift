// Receipt OCR bench CLI — the phone-side half of scripts/receipt_bench.py.
//
// Runs the same Vision request the phone would run (`VNRecognizeTextRequest`,
// `.accurate`) over each image argument and prints one JSON object:
//
//   {"receipt.jpg": {"lines": ["WALMART", "GV WHL MLK GAL 3.48", ...], "ms": 412}, ...}
//
// macOS implements the request natively (same engine as iOS), so this measures
// the recognition the app would actually do, from the command line, with no
// simulator and no camera — the same trick `embed_eval.swift` uses for
// feature prints.
//
//   swiftc -O scripts/receipt_ocr.swift -o /tmp/receipt_ocr && /tmp/receipt_ocr *.jpg
//
// Observations are merged into visual rows before printing: a till receipt
// prints the item at the left margin and the price at the right, and Vision
// reports those as separate observations on the same line. The app's parser
// wants "GV WHL MLK GAL 3.48" as one row, so fragments whose vertical centres
// overlap are joined left-to-right — the same merge the app performs.

import Foundation
import ImageIO
import Vision

struct Fragment {
  let text: String
  let box: CGRect  // normalized, origin bottom-left (Vision's convention)
}

func recognize(_ url: URL) throws -> [Fragment] {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
  else { throw NSError(domain: "ocr", code: 1, userInfo: [NSLocalizedDescriptionKey: "unreadable image"]) }
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = .accurate
  request.usesLanguageCorrection = false  // receipts are abbreviations, not prose
  request.recognitionLanguages = ["en-US"]
  try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
  return (request.results ?? []).compactMap { observation in
    guard let top = observation.topCandidates(1).first else { return nil }
    return Fragment(text: top.string, box: observation.boundingBox)
  }
}

/// Fragments joined into visual rows: sorted top-to-bottom, grouped while the
/// vertical centres stay within half a line height, each row joined
/// left-to-right.
func rows(_ fragments: [Fragment]) -> [String] {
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
  return groups.map { group in
    group.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ")
  }
}

var output: [String: Any] = [:]
for path in CommandLine.arguments.dropFirst() {
  let url = URL(fileURLWithPath: path)
  let started = Date()
  do {
    let fragments = try recognize(url)
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    output[url.lastPathComponent] = [
      "lines": rows(fragments),
      // Raw fragments too, with normalized boxes: the shelf-hint eval picks
      // its words by print size, and height is the size signal Vision gives.
      "fragments": fragments.map { f in
        ["text": f.text, "x": f.box.minX, "y": f.box.minY, "w": f.box.width, "h": f.box.height]
      },
      "ms": ms,
    ]
  } catch {
    output[url.lastPathComponent] = ["error": String(describing: error)]
  }
}
let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
