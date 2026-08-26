import Foundation

/// Tolerant text matching for OCR errors. Fast OCR regularly swaps characters
/// (0↔O, 1↔I↔L, 5↔S, 8↔B), so an exact token comparison drops a match that is
/// obviously the same word. `ocrVariants` already handles the common swaps for
/// brand matching; this generalises the idea with a bounded Levenshtein
/// distance for the rest.
enum FuzzyMatch {
  /// True when `ocrToken` matches `catalogToken` exactly or within
  /// `maxDistance` edits. Only used for tokens long enough that a 1-char swap
  /// is not a completely different word.
  static func token(_ ocrToken: String, _ catalogToken: String, maxDistance: Int = 1) -> Bool {
    let a = ocrToken.lowercased()
    let b = catalogToken.lowercased()
    if a == b { return true }
    guard a.count >= 4, b.count >= 4 else { return false }
    if abs(a.count - b.count) > maxDistance { return false }
    return levenshtein(a, b) <= maxDistance
  }

  /// True when any token in `haystack` fuzzy-matches `needle`.
  static func haystackContains(_ haystack: String, _ needle: String, maxDistance: Int = 1) -> Bool {
    let needleTokens = haystackTokens(needle)
    let hayTokens = haystackTokens(haystack)
    guard !needleTokens.isEmpty, !hayTokens.isEmpty else { return false }
    for n in needleTokens where n.count >= 4 {
      if hayTokens.contains(where: { token($0, n, maxDistance: maxDistance) }) {
        return true
      }
    }
    return false
  }

  /// Split into lowercase alphanumeric tokens.
  private static func haystackTokens(_ text: String) -> [String] {
    text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
  }

  /// Iterative Levenshtein with two rolling rows. Cheap for short tokens.
  static func levenshtein(_ a: String, _ b: String) -> Int {
    let s = Array(a)
    let t = Array(b)
    if s.isEmpty { return t.count }
    if t.isEmpty { return s.count }
    var prev = Array(0...t.count)
    var curr = Array(repeating: 0, count: t.count + 1)
    for i in 1...s.count {
      curr[0] = i
      for j in 1...t.count {
        let cost = s[i - 1] == t[j - 1] ? 0 : 1
        curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
      }
      swap(&prev, &curr)
    }
    return prev[t.count]
  }
}
