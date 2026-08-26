import CoreGraphics
import Foundation

struct OCRSpan: Equatable, Sendable {
  var text: String
  var box: CGRect
  var confidence: Double
}

/// Groups Vision words into package labels: one line, then stacked brand/product lines.
enum ScanClustering {
  static func labels(from texts: [OCRSpan]) -> [OCRSpan] {
    stack(lines(from: texts.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }))
  }

  static func lines(from texts: [OCRSpan]) -> [OCRSpan] {
    var remaining = texts.sorted { $0.box.minX < $1.box.minX }
    var groups: [OCRSpan] = []
    while let first = remaining.first {
      remaining.removeFirst()
      var box = first.box
      var parts = [(first.box.minX, first.text)]
      var confidence = first.confidence
      var i = remaining.startIndex
      while i < remaining.endIndex {
        let other = remaining[i]
        if canJoinLine(box, other.box) {
          box = box.union(other.box)
          parts.append((other.box.minX, other.text))
          confidence = max(confidence, other.confidence)
          remaining.remove(at: i)
        } else {
          remaining.formIndex(after: &i)
        }
      }
      let text = parts.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: " ")
      groups.append(OCRSpan(text: text, box: box, confidence: confidence))
    }
    return groups
  }

  static func stack(_ lines: [OCRSpan]) -> [OCRSpan] {
    var groups: [OCRSpan] = []
    let ordered = lines.sorted { $0.box.midY > $1.box.midY }
    for line in ordered {
      let matches = groups.indices.filter { canStack(groups[$0], line) }
      if let index = matches.min(by: {
        verticalGap(groups[$0].box, line.box) < verticalGap(groups[$1].box, line.box)
      }) {
        groups[index] = merge(groups[index], line)
      } else {
        groups.append(line)
      }
    }
    return groups
  }

  static func textAgrees(_ a: String, _ b: String) -> Bool {
    let lefts = LabelText.ocrVariants(PantryStore.normalize(a)).filter { !$0.isEmpty }
    let rights = LabelText.ocrVariants(PantryStore.normalize(b)).filter { !$0.isEmpty }
    if lefts.isEmpty || rights.isEmpty { return false }
    for left in lefts {
      for right in rights {
        if left == right { return true }
        if left.count >= 6, right.contains(left) { return true }
        if right.count >= 6, left.contains(right) { return true }
      }
    }
    return false
  }

  static func displayLabel(_ text: String) -> String {
    let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { return "?" }
    let digits = raw.filter(\.isNumber)
    let letters = raw.filter(\.isLetter)
    if digits.count >= 8, digits.count >= letters.count { return "Code" }
    if raw.count <= 22 { return raw }
    return String(raw.prefix(20)) + "..."
  }

  /// Overlay captions are not identity text — never parse "Code" or a truncation.
  static func usableIdentityText(_ text: String) -> String {
    let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty || raw == "?" || raw == "Code" { return "" }
    if raw.hasSuffix("...") { return "" }
    if LabelText.isJunk(raw) { return "" }
    return raw
  }

  static func isLabelSized(_ box: CGRect) -> Bool {
    let area = box.width * box.height
    if area < 0.0012 { return false }
    if box.width < 0.035 && box.height < 0.028 { return false }
    return true
  }

  /// Same-line words sit almost flush. Neighboring jars have a wider gap.
  static func canJoinLine(_ a: CGRect, _ b: CGRect) -> Bool {
    let left = a.minX <= b.minX ? a : b
    let right = a.minX <= b.minX ? b : a
    guard abs(left.midY - right.midY) < 0.048 else { return false }
    let taller = max(left.height, right.height)
    let shorter = min(left.height, right.height)
    guard taller > 0, shorter / taller >= 0.45 else { return false }
    let gap = right.minX - left.maxX
    let limit = max(0.016, shorter * 0.5)
    return gap <= limit
  }

  static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let inter = a.intersection(b)
    if inter.isNull || inter.isEmpty { return 0 }
    let union = a.width * a.height + b.width * b.height - inter.width * inter.height
    guard union > 0 else { return 0 }
    return (inter.width * inter.height) / union
  }

  static func canStack(_ a: OCRSpan, _ b: OCRSpan) -> Bool {
    if LabelText.isJunk(a.text) || LabelText.isJunk(b.text) { return false }
    if LabelText.isVolumeLine(a.text) || LabelText.isVolumeLine(b.text) {
      return false
    }
    let overlap = horizontalOverlap(a.box, b.box)
    let narrower = min(a.box.width, b.box.width)
    guard narrower > 0.01, overlap / narrower >= 0.32 else { return false }
    let gap = verticalGap(a.box, b.box)
    let typical = max(a.box.height, b.box.height)
    guard gap <= max(0.018, typical * 0.9) else { return false }
    let union = a.box.union(b.box)
    guard union.height <= 0.38, union.width <= 0.62 else { return false }
    if a.box.width > 0.42 && b.box.width > 0.42 { return false }
    return true
  }

  static func isPackageSized(_ box: CGRect) -> Bool {
    let area = box.width * box.height
    if area < 0.018 || area > 0.55 { return false }
    if box.width < 0.06 || box.height < 0.08 { return false }
    if box.width > 0.85 || box.height > 0.85 { return false }
    if box.width >= 0.62, box.height <= 0.16 { return false }
    return true
  }

  /// Jar face vs the smaller label on it still belong to the same track.
  static func samePackage(_ a: CGRect, _ b: CGRect) -> Bool {
    if iou(a, b) > 0.28 { return true }
    return containment(a, b) >= 0.55
  }

  /// Title and barcode on one jar share a column. The next jar sits beside.
  static func sameColumn(_ a: CGRect, _ b: CGRect) -> Bool {
    let overlap = horizontalOverlap(a, b)
    let narrower = min(a.width, b.width)
    if narrower > 0.01 { return overlap / narrower >= 0.28 }
    return abs(a.midX - b.midX) < 0.08
  }

  static func neighborScore(anchor: CGRect, other: CGRect) -> CGFloat {
    guard sameColumn(anchor, other) || samePackage(anchor, other) else { return 0 }
    let hunt = anchor.insetBy(dx: -0.05, dy: -0.16)
    guard hunt.intersects(other) || samePackage(anchor, other) else { return 0 }
    return max(iou(anchor, other), containment(anchor, other), iou(hunt, other))
  }

  static func nearestInColumn(to box: CGRect, in spans: [OCRSpan]) -> OCRSpan? {
    var best: (OCRSpan, CGFloat)?
    for span in spans {
      let score = neighborScore(anchor: box, other: span.box)
      guard score > 0 else { continue }
      if let current = best, score <= current.1 { continue }
      best = (span, score)
    }
    return best?.0
  }

  static func trackScore(_ a: CGRect, _ b: CGRect) -> CGFloat {
    max(iou(a, b), containment(a, b))
  }

  static func containment(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let inter = a.intersection(b)
    if inter.isNull || inter.isEmpty { return 0 }
    let smaller = min(a.width * a.height, b.width * b.height)
    guard smaller > 0 else { return 0 }
    return (inter.width * inter.height) / smaller
  }

  private static func merge(_ a: OCRSpan, _ b: OCRSpan) -> OCRSpan {
    let parts = [a, b].sorted { $0.box.midY > $1.box.midY }
    return OCRSpan(
      text: parts.map(\.text).joined(separator: " "),
      box: a.box.union(b.box),
      confidence: max(a.confidence, b.confidence)
    )
  }

  private static func horizontalOverlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    max(0, min(a.maxX, b.maxX) - max(a.minX, b.minX))
  }

  private static func verticalGap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    if a.maxY < b.minY { return b.minY - a.maxY }
    if b.maxY < a.minY { return a.minY - b.maxY }
    return 0
  }
}
