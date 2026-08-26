import Foundation

/// What a piece of equipment is *for*.
///
/// The role drives two things: how a missing item is grouped in the brief, and
/// what generic advice we can honestly give when nothing in the substitution
/// table applies. The seven roles the design called for are here; `strainer`
/// and `handTool` were added because a colander is not a mixing bowl and a
/// rolling pin is not a knife, and forcing them into the nearest role made the
/// "missing" advice read as nonsense.
enum UtensilRole: String, Codable, Sendable, CaseIterable {
  case pan
  case pot
  case ovenVessel
  case mixing
  case cutting
  case measuring
  case smallAppliance
  case strainer
  case handTool

  var title: String {
    switch self {
    case .pan: "Pans"
    case .pot: "Pots"
    case .ovenVessel: "Oven dishes"
    case .mixing: "Mixing"
    case .cutting: "Knives and boards"
    case .measuring: "Measuring"
    case .smallAppliance: "Appliances"
    case .strainer: "Straining"
    case .handTool: "Hand tools"
    }
  }
}

/// The nominal size of a vessel, in the unit that vessel is actually sold in.
///
/// Pans are sold by diameter and pots by volume, and converting one into the
/// other invents precision nobody has. Both convert into a single "how much
/// food fits" number (`workingGrams`) which is the only thing the batching
/// maths needs.
enum UtensilCapacity: Equatable, Sendable, Hashable {
  case diameter(inches: Double)
  case volume(litres: Double)

  /// Grams of food this vessel can hold and still do its job.
  ///
  /// Deliberately conservative and deliberately rough. For a pan the limiting
  /// factor is *surface*, not volume — food piled two deep steams rather than
  /// browns — so capacity scales with area, at roughly 6.4 g/in². That puts a
  /// 10" skillet at about 500 g of chicken and a 12" at about 720 g, which is
  /// what a single layer actually looks like.
  ///
  /// For a pot the limit is volume with headroom for a boil, so about 700 g of
  /// mixed contents per litre of nominal capacity.
  static let gramsPerSquareInch = 6.4

  var workingGrams: Double {
    switch self {
    case .diameter(let inches):
      let radius = max(0, inches) / 2
      return .pi * radius * radius * Self.gramsPerSquareInch
    case .volume(let litres):
      return max(0, litres) * 700
    }
  }

  var shortLabel: String {
    switch self {
    case .diameter(let inches):
      return "\(IngredientMeasure.amountText(inches))\""
    case .volume(let litres):
      return "\(IngredientMeasure.amountText(litres)) L"
    }
  }
}

/// A canonical piece of kitchen equipment.
///
/// A closed enum rather than free text on purpose: the substitution knowledge
/// base, the extractor and the inventory all have to agree on identity, and
/// "frying pan" vs "fry pan" vs "skillet" typed by three different people would
/// break all three. Raw values are stable strings — they are what lands on disk.
enum Utensil: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
  // Pans
  case skillet
  case nonstickSkillet
  case grillPan
  case wok
  // Pots
  case saucepan
  case stockpot
  case dutchOven
  case heavyLiddedPot
  // Oven vessels
  case sheetPan
  case roastingPan
  case casseroleDish
  case cakeTin
  // Straining
  case colander
  case sieve
  case steamerBasket
  // Mixing
  case mixingBowl
  case whisk
  case woodenSpoon
  case tongs
  // Cutting
  case chefsKnife
  case cuttingBoard
  case boxGrater
  case mandoline
  // Small appliances
  case blender
  case immersionBlender
  case foodProcessor
  case standMixer
  case handMixer
  case kettle
  case riceCooker
  case slowCooker
  case pressureCooker
  case airFryer
  // Measuring
  case thermometer
  case scale
  case measuringCups
  case measuringSpoons
  // Hand tools
  case mortarAndPestle
  case rollingPin

  var id: String { rawValue }

  var title: String {
    switch self {
    case .skillet: "Skillet"
    case .nonstickSkillet: "Nonstick skillet"
    case .grillPan: "Grill pan"
    case .wok: "Wok"
    case .saucepan: "Saucepan"
    case .stockpot: "Stockpot"
    case .dutchOven: "Dutch oven"
    case .heavyLiddedPot: "Heavy lidded pot"
    case .sheetPan: "Sheet pan"
    case .roastingPan: "Roasting pan"
    case .casseroleDish: "Casserole dish"
    case .cakeTin: "Cake tin"
    case .colander: "Colander"
    case .sieve: "Sieve"
    case .steamerBasket: "Steamer basket"
    case .mixingBowl: "Mixing bowl"
    case .whisk: "Whisk"
    case .woodenSpoon: "Wooden spoon"
    case .tongs: "Tongs"
    case .chefsKnife: "Chef’s knife"
    case .cuttingBoard: "Cutting board"
    case .boxGrater: "Box grater"
    case .mandoline: "Mandoline"
    case .blender: "Blender"
    case .immersionBlender: "Immersion blender"
    case .foodProcessor: "Food processor"
    case .standMixer: "Stand mixer"
    case .handMixer: "Hand mixer"
    case .kettle: "Kettle"
    case .riceCooker: "Rice cooker"
    case .slowCooker: "Slow cooker"
    case .pressureCooker: "Pressure cooker"
    case .airFryer: "Air fryer"
    case .thermometer: "Thermometer"
    case .scale: "Kitchen scale"
    case .measuringCups: "Measuring cups"
    case .measuringSpoons: "Measuring spoons"
    case .mortarAndPestle: "Mortar and pestle"
    case .rollingPin: "Rolling pin"
    }
  }

  /// SF Symbol. Chosen from the iOS 17 catalog or older so nothing renders
  /// blank on the 18.0 deployment floor; several are shared between siblings
  /// because the catalog has no separate glyph for a wok or a colander.
  var icon: String {
    switch self {
    case .skillet, .wok: "frying.pan"
    case .nonstickSkillet: "frying.pan.fill"
    case .grillPan: "flame"
    case .saucepan: "cooktop"
    case .stockpot, .dutchOven, .heavyLiddedPot: "cooktop.fill"
    case .sheetPan: "rectangle"
    case .roastingPan: "rectangle.fill"
    case .casseroleDish: "square.fill"
    case .cakeTin: "birthday.cake"
    case .colander: "circle.dotted"
    case .sieve: "circle.grid.3x3"
    case .steamerBasket: "basket"
    case .mixingBowl: "circle.bottomhalf.filled"
    case .whisk: "tornado"
    case .woodenSpoon: "fork.knife"
    case .tongs: "scissors"
    case .chefsKnife: "fork.knife.circle"
    case .cuttingBoard: "rectangle.portrait"
    case .boxGrater: "square.grid.3x3.fill"
    case .mandoline: "line.3.horizontal"
    case .blender: "cylinder.fill"
    case .immersionBlender: "wand.and.rays"
    case .foodProcessor: "fan.fill"
    case .standMixer: "gearshape.fill"
    case .handMixer: "gearshape"
    case .kettle: "mug.fill"
    case .riceCooker: "microwave.fill"
    case .slowCooker: "timer"
    case .pressureCooker: "gauge.medium"
    case .airFryer: "wind"
    case .thermometer: "thermometer.medium"
    case .scale: "scalemass.fill"
    case .measuringCups: "cup.and.saucer.fill"
    case .measuringSpoons: "ruler.fill"
    case .mortarAndPestle: "circle.bottomhalf.filled"
    case .rollingPin: "capsule"
    }
  }

  var role: UtensilRole {
    switch self {
    case .skillet, .nonstickSkillet, .grillPan, .wok: .pan
    case .saucepan, .stockpot, .dutchOven, .heavyLiddedPot: .pot
    case .sheetPan, .roastingPan, .casseroleDish, .cakeTin: .ovenVessel
    case .colander, .sieve, .steamerBasket: .strainer
    case .mixingBowl, .whisk, .woodenSpoon, .tongs: .mixing
    case .chefsKnife, .cuttingBoard, .boxGrater, .mandoline: .cutting
    case .blender, .immersionBlender, .foodProcessor, .standMixer, .handMixer,
      .kettle, .riceCooker, .slowCooker, .pressureCooker, .airFryer: .smallAppliance
    case .thermometer, .scale, .measuringCups, .measuringSpoons: .measuring
    case .mortarAndPestle, .rollingPin: .handTool
    }
  }

  /// Nominal size of a typical example. `nil` for anything whose size does not
  /// change what will fit in it — a whisk has no capacity worth reasoning about.
  var nominalCapacity: UtensilCapacity? {
    switch self {
    case .skillet, .nonstickSkillet, .grillPan: .diameter(inches: 10)
    case .wok: .diameter(inches: 14)
    case .saucepan: .volume(litres: 2)
    case .stockpot: .volume(litres: 8)
    case .dutchOven, .heavyLiddedPot: .volume(litres: 5)
    // Rectangular trays are recorded as the diameter of a circle with the
    // same area, so one `workingGrams` formula covers every flat vessel: a
    // half sheet is 18x13", which is a 17" circle.
    case .sheetPan: .diameter(inches: 17)
    case .roastingPan: .diameter(inches: 15)
    case .casseroleDish: .volume(litres: 3)
    case .cakeTin: .diameter(inches: 8)
    case .steamerBasket: .volume(litres: 2)
    case .mixingBowl: .volume(litres: 3)
    default: nil
    }
  }

  /// True when the user should be asked what size theirs is.
  var isSized: Bool { nominalCapacity != nil }

  /// Whether this vessel is the thing food actually cooks in, which is what
  /// the batching maths cares about. A mixing bowl has a capacity but nothing
  /// sears in it.
  var isCookingVessel: Bool {
    switch role {
    case .pan, .pot, .ovenVessel: true
    default: false
    }
  }
}

/// A utensil the user actually owns, at the size they actually own.
///
/// A plain value type with no persistence of its own — `UtensilInventory` owns
/// the disk. A 10" skillet is not a 12" one, and the difference is exactly what
/// turns "sear the chicken" into "sear the chicken in two batches", so the size
/// override lives on the owned row rather than on the canonical `Utensil`.
struct OwnedUtensil: Codable, Identifiable, Equatable, Sendable, Hashable {
  var id: UUID = UUID()
  var utensil: Utensil
  /// Diameter in inches, when the user has told us. nil falls back to nominal.
  var inches: Double?
  /// Volume in litres, when the user has told us. nil falls back to nominal.
  var litres: Double?

  init(id: UUID = UUID(), utensil: Utensil, inches: Double? = nil, litres: Double? = nil) {
    self.id = id
    self.utensil = utensil
    self.inches = inches
    self.litres = litres
  }

  /// The size to reason with: what the user told us, else the nominal size.
  var capacity: UtensilCapacity? {
    switch utensil.nominalCapacity {
    case .diameter(let nominal):
      return .diameter(inches: inches ?? nominal)
    case .volume(let nominal):
      return .volume(litres: litres ?? nominal)
    case nil:
      // A size was recorded for something with no nominal size (a newer build
      // may have made it sizeable). Honour it rather than dropping it.
      if let inches { return .diameter(inches: inches) }
      if let litres { return .volume(litres: litres) }
      return nil
    }
  }

  var title: String {
    guard let capacity, utensil.isSized else { return utensil.title }
    return "\(capacity.shortLabel) \(utensil.title.lowercased())"
  }
}
