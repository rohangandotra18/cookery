import Foundation
import Observation

@MainActor
@Observable
final class HouseholdSettings {
  static let shared = HouseholdSettings()

  private let sizeKey = "household_size"
  private let storeKey = "grocery_store"
  private let metricKey = "measure_in_grams"

  var householdSize: Int {
    didSet { UserDefaults.standard.set(householdSize, forKey: sizeKey) }
  }

  var groceryStore: String {
    didSet { UserDefaults.standard.set(groceryStore, forKey: storeKey) }
  }

  var convertToGrams: Bool {
    didSet { UserDefaults.standard.set(convertToGrams, forKey: metricKey) }
  }

  var storeLabel: String {
    groceryStore.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private init() {
    let storedSize = UserDefaults.standard.object(forKey: sizeKey) as? Int
    householdSize = min(12, max(1, storedSize ?? 2))
    groceryStore = UserDefaults.standard.string(forKey: storeKey) ?? ""
    convertToGrams = UserDefaults.standard.object(forKey: metricKey) as? Bool ?? false
  }
}
