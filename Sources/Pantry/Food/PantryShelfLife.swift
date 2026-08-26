import Foundation

/// Category-level default expiry so every add path starts with a usable
/// best-before guess instead of nothing. Days are conservative middles of
/// published USDA FoodKeeper storage ranges for each aisle; they are meant
/// to be edited, not trusted blindly, and the edit sheet is one tap away.
enum PantryShelfLife {
  static func defaultDays(for name: String) -> Int? {
    switch GroceryAisle.classify(name) {
    case .produce: 6
    case .meatSeafood: 3
    case .dairyEggs: 12
    case .bakery: 5
    case .frozen: 90
    case .pantry: 180
    case .beverages: 120
    // Spices outlive any nudge horizon, and "other" gives no signal to
    // guess from; both stay untracked rather than carrying a made-up date.
    case .spices, .other: nil
    }
  }

  static func defaultExpiry(for name: String, from now: Date = .now) -> Date? {
    guard let days = defaultDays(for: name) else { return nil }
    return Calendar.current.date(byAdding: .day, value: days, to: now)
  }
}
