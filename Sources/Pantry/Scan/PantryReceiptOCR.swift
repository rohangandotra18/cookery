import Foundation

/// Turns receipt text into pantry rows.
///
/// Text only — the paper is read by `ReceiptFrameOCR`, and the rows normally
/// go to the Worker for a text model to expand ("GV WHL MLK GAL" → "whole
/// milk"). This parser is the no-network answer: `ScanService` falls back to
/// it when the Worker is unreachable, so a kitchen with no bars still gets
/// rows — abbreviated, unticked, correctable — instead of a dead scanner.
enum PantryReceiptOCR {
  struct ParseResult {
    let candidates: [PantryItem]
    let unreadLineCount: Int
  }

  /// Keeps item descriptions while removing receipt totals and payment rows.
  /// Currency markers are stripped instead of dropping the whole line, so
  /// common OCR such as "WHOLE MILK $3.49" still reaches item parsing.
  static func itemLines(from recognizedLines: [String]) -> [String] {
    var seen = Set<String>()
    return recognizedLines.compactMap { rawLine in
      let withoutCurrency = rawLine.replacingOccurrences(
        of: #"[$£€]"#, with: "", options: .regularExpression)
      let line = withoutCurrency
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard line.count >= 2, line.count <= 80 else { return nil }

      let lower = line.lowercased()
      let metadataPrefixes = [
        "total", "subtotal", "tax", "amount due", "balance", "change",
        "cash", "credit", "debit", "payment", "visa", "mastercard",
        "receipt", "thank you", "savings", "coupon", "loyalty", "member",
        "wgt", "tare", "qty", "sku",
      ]
      guard !metadataPrefixes.contains(where: { hasMetadataPrefix(lower, prefix: $0) }) else {
        return nil
      }
      // The header names the store, and a store is not a grocery. Exact and
      // prefix both drop: tills print "WALMART" alone and "WALMART
      // SUPERCENTER" alike. The known-chain list is the bundled lexicon's.
      guard !storeNames.contains(where: { lower == $0 || lower.hasPrefix($0 + " ") }) else {
        return nil
      }
      // The header's street address parses like an item ("555 MAIN ST" would
      // land as main st ×555). A line ending in a street word is an address.
      guard
        lower.range(
          of: #"^\d+ .*\b(st|ave|rd|blvd|dr|ln|hwy|street|avenue|road|drive|lane|plaza|pkwy)\.?$"#,
          options: .regularExpression) == nil
      else { return nil }
      guard !LabelText.isJunk(line) else { return nil }
      // Store, register and transaction numbers — "SAFEWAY #1123", "REG #04",
      // "TRANS #88910" — are printed exactly like item rows and pass every
      // other filter here: mostly letters, no metadata prefix, not junk. A hash
      // followed by a digit is never a grocery, and the live scanner captures
      // the header of the receipt now, so it reaches this filter every time.
      guard line.range(of: #"#\s*\d"#, options: .regularExpression) == nil else { return nil }

      let digitCount = line.count(where: \.isNumber)
      guard digitCount < line.count / 2 else { return nil }
      guard seen.insert(lower).inserted else { return nil }
      return line
    }
  }

  private static func hasMetadataPrefix(_ line: String, prefix: String) -> Bool {
    line == prefix || line.hasPrefix("\(prefix) ") || line.hasPrefix("\(prefix):")
  }

  private static let storeNames = ScanLexicon.file.stores.keys.map { $0.lowercased() }

  /// Converts cleaned OCR lines into reviewable pantry rows and reports any
  /// remaining line that could not safely become an item.
  ///
  /// `purchasedAt` is the till time read off the same receipt, and it drives
  /// every row's expiry. Defaulted so the existing still-photo path keeps
  /// working unchanged when no date could be read.
  static func parse(lines: [String], purchasedAt: Date? = nil) -> ParseResult {
    var candidates: [PantryItem] = []
    var unreadLineCount = 0
    for line in lines {
      if let item = PantryItem.fromReceiptLine(line, purchasedAt: purchasedAt) {
        candidates.append(item)
      } else {
        unreadLineCount += 1
      }
    }
    return ParseResult(candidates: candidates, unreadLineCount: unreadLineCount)
  }
}
