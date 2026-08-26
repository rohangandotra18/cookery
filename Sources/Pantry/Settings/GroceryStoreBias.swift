import Foundation

enum GroceryStoreBias {
  static func privateLabels(for store: String) -> [String] {
    ScanLexicon.privateLabels(for: store)
  }

  /// Prefer store-brand lines and attach the store as brand when the receipt names it.
  static func apply(to items: [PantryItem], store: String) -> [PantryItem] {
    let labels = privateLabels(for: store)
    guard !labels.isEmpty else { return items }
    return items.map { item in
      var next = item
      let haystack = "\((item.brand ?? "").lowercased()) \(item.name.lowercased())"
      if let hit = labels.first(where: { haystack.contains($0) }), next.brand == nil {
        next.brand = prettyBrand(hit, store: store)
      }
      return next
    }
    .sorted { score($0, labels: labels) > score($1, labels: labels) }
  }

  static func score(_ item: PantryItem, labels: [String]) -> Int {
    let haystack = "\((item.brand ?? "").lowercased()) \(item.name.lowercased())"
    return labels.contains(where: { haystack.contains($0) }) ? 1 : 0
  }

  private static func prettyBrand(_ label: String, store: String) -> String {
    if label.count <= store.count { return store.trimmingCharacters(in: .whitespacesAndNewlines) }
    return label.split(separator: " ").map { $0.capitalized }.joined(separator: " ")
  }
}
