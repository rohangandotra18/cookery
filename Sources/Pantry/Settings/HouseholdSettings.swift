import Foundation
import Observation

/// Which units a recipe's amounts are shown in.
///
/// It replaced a `convertToGrams` Bool, which could only ever say "put the
/// grams first" — so a cook with cup measures and a US kitchen had no setting
/// at all, and the recipe's own units were the only thing they could read.
///
/// Three choices rather than two, because "leave it alone" is a real answer.
/// A recipe written in cups by somebody who cooks in cups is not a problem to
/// be fixed, and converting it invents precision the source never had.
enum MeasureSystem: String, CaseIterable, Codable, Sendable {
  /// The recipe's own units, whatever they are. The metric figure still
  /// appears underneath when it can be worked out.
  case asWritten = "as_written"
  /// Grams, millilitres, kilos, litres.
  case metric
  /// Ounces, pounds and cups. US customary, which is what the volume tables
  /// in `MeasureConversion` actually hold — a US pint is 473 ml, a UK one is
  /// 568, and the app has never known the difference.
  case imperial

  var title: String {
    switch self {
    case .asWritten: "As written"
    case .metric: "Metric"
    case .imperial: "Imperial"
    }
  }

  var blurb: String {
    switch self {
    case .asWritten: "Keep each recipe's own units. Grams are shown underneath."
    case .metric: "Grams and millilitres, everywhere."
    case .imperial: "Ounces, pounds and cups, everywhere."
    }
  }

  var icon: String {
    switch self {
    case .asWritten: "text.alignleft"
    case .metric: "scalemass.fill"
    case .imperial: "cup.and.saucer.fill"
    }
  }

  /// True when the setting converts rather than leaving the recipe alone.
  var converts: Bool { self != .asWritten }

  /// Whether a unit the recipe already used is one this system speaks.
  ///
  /// This is what stops a second line repeating the first. Under Metric — and
  /// under As written, whose second line is also the metric figure — a recipe
  /// that already says "200 g" needs nothing underneath it. Under Imperial
  /// that is exactly the row that wants an ounce figure, and the check this
  /// replaced (`isMetricUnit`) had the test the wrong way round for it: an
  /// American cook with the setting switched on still read grams.
  func alreadySpeaks(_ unit: String?) -> Bool {
    guard let unit = unit?.trimmingCharacters(in: .whitespaces).lowercased(), !unit.isEmpty else {
      return false
    }
    let stem = Plural.singular(MeasureUnits.cleaned(unit))
    switch self {
    case .asWritten, .metric:
      return [
        "g", "gram", "gramme", "mg", "milligram", "kg", "kilo", "kilogram", "kilogramme",
        "ml", "millilitre", "milliliter", "cl", "dl", "l", "litre", "liter",
      ].contains(stem)
    case .imperial:
      return [
        "oz", "ounce", "lb", "pound", "cup", "fl oz", "fluid ounce",
        "pint", "quart", "gallon", "tsp", "teaspoon", "tbsp", "tablespoon",
      ].contains(stem)
    }
  }
}

@MainActor
@Observable
final class HouseholdSettings {
  static let shared = HouseholdSettings()

  private let sizeKey = "household_size"
  private let storeKey = "grocery_store"
  /// The old Bool. Read once at launch to carry an existing install over, then
  /// left alone — never deleted, so a downgrade still finds what it wrote.
  private let legacyMetricKey = "measure_in_grams"
  private let systemKey = "measure_system"

  var householdSize: Int {
    didSet {
      UserDefaults.standard.set(householdSize, forKey: sizeKey)
      guard householdSize != oldValue else { return }
      onHouseholdSizeChanged?()
    }
  }

  /// Fired when the head count changes, mirroring
  /// `HouseholdProfile.onProfileChanged`. `ProfileSync` hangs its debounced
  /// backup here; a closure rather than an import keeps this type free of any
  /// networking.
  var onHouseholdSizeChanged: (() -> Void)?

  var groceryStore: String {
    didSet { UserDefaults.standard.set(groceryStore, forKey: storeKey) }
  }

  var measureSystem: MeasureSystem {
    didSet { UserDefaults.standard.set(measureSystem.rawValue, forKey: systemKey) }
  }

  var storeLabel: String {
    groceryStore.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private init() {
    let storedSize = UserDefaults.standard.object(forKey: sizeKey) as? Int
    householdSize = min(12, max(1, storedSize ?? 2))
    groceryStore = UserDefaults.standard.string(forKey: storeKey) ?? ""
    // Migration, and it only runs once: an install that had "Lead with metric"
    // switched on lands on Metric, everything else on the recipe's own units.
    // `didSet` does not fire from an initializer, so the new key is written by
    // hand rather than left to the observer.
    if let stored = UserDefaults.standard.string(forKey: systemKey),
      let system = MeasureSystem(rawValue: stored)
    {
      measureSystem = system
    } else {
      let wasMetric = UserDefaults.standard.object(forKey: legacyMetricKey) as? Bool ?? false
      measureSystem = wasMetric ? .metric : .asWritten
      UserDefaults.standard.set(measureSystem.rawValue, forKey: systemKey)
    }
  }
}
