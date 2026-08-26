import Foundation

extension String {
  var nilIfEmpty: String? {
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

enum ConfidenceGate {
  /// Hard accept floor for identity and fill. Below this, the user confirms.
  static let required = 0.99

  static func accepts(_ value: Double?) -> Bool {
    (value ?? 0) >= required
  }
}
