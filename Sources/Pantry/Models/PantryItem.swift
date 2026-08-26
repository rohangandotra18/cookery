import Foundation

/// A single item in the user's pantry. Tracks optional quantity, expiry date,
/// and the aisle-derived icon. Replaces the old GroceryItem model for pantry
/// storage.
struct PantryItem: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  var name: String
  var addedAt: Date = .now
  /// Remaining amount in `unit`s. nil means quantity is unknown.
  var quantity: Double?
  /// Unit label: "items", "g", "ml", "cups", "tbsp", "cloves", etc.
  var unit: String?
  /// Best-before / use-by date. nil means no expiry tracked.
  var expiryDate: Date?
  /// The amount this item was stocked at. PantryStore sets it on add and
  /// raises it on top-ups and edit-sheet restocks, so "low stock" can mean
  /// depleted below the starting point instead of merely "one item".
  var initialQuantity: Double?
  /// SF Symbol name for the item's grocery category, set at add time.
  var categoryIcon: String
  /// Barcode value if the item was added via scanner (EAN-13 / UPC-A / etc.).
  var barcode: String?
  /// Product photo URL. Packaged catalog / barcode adds store an Open Food
  /// Facts front image when available; plain grocery names store a TheMealDB
  /// ingredient illustration so pantry rows always have a photo to show.
  var imageURL: String?
  /// Retail brand when the scanner or barcode lookup named one.
  var brand: String?
  /// Package size as printed on the label or confirmed by the user — "1.89 L",
  /// "12 oz", "18 count". Display text, not arithmetic: `quantity` counts how
  /// many packages there are; this says how big each one is.
  var packageSize: String?
  /// One sentence about what the product is, written by the scanner's vision
  /// model at scan time. Nil for typed adds and legacy rows.
  var itemDescription: String?
  /// The grocery catalogue item this row is, when the scan matched one.
  ///
  /// The row a *recipe's* ingredients also resolve to, which is what turns
  /// "can I cook this tonight" from string matching into an integer join.
  /// Nil for a typed add, and for a scan whose label matched nothing — both
  /// still work, on the name, exactly as before.
  var catalogItemID: Int?
  /// The wording the scanner read off the package, kept as read.
  ///
  /// Not shown in the pantry — `name` is the catalogue's name for the thing —
  /// but kept so a wrong match can be re-run against the catalogue without
  /// photographing the shelf again, and so a person correcting a row can see
  /// what the camera actually saw.
  var labelText: String?
  /// Remaining fill of the package, 0...1, when the user or a high-confidence scan set it.
  var fillFraction: Double?
  /// When the item was actually bought, from a scanned receipt's printed date
  /// and time. Distinct from `addedAt`, which is when it entered the app: food
  /// bought on Saturday and scanned on Tuesday must not be given three extra
  /// days of shelf life. Nil when nothing told us — every other add path.
  ///
  /// Optional for the same load-bearing reason as the attribution fields below.
  var purchasedAt: Date?

  // MARK: - Household sync
  //
  // Every field here is Optional, and that is load-bearing rather than
  // stylistic. `PantryStore._load` decodes through `try?` and falls back to
  // `[]` — so a field that fails to decode does not throw anything visible,
  // it silently empties the user's pantry. Swift's synthesized `init(from:)`
  // does NOT fall back to property defaults, so a defaulted non-optional
  // would do exactly that to every existing install. Hence the hand-written
  // tolerant coder at the bottom of this file, which is also what lets
  // `deletedAt` be written as raw seconds — see the note on `CodingKeys`.

  /// Which household member added this row. Nil for rows added before sharing
  /// was enabled, and for solo users — both render with no colour pointer.
  var addedBy: UUID?
  /// Who last changed it, when that differs from who added it.
  var updatedByMemberID: UUID?
  /// Last local mutation time. Kept for display and for `addOrTopUp`'s
  /// bookkeeping; it is **not** the sync cursor — `stamp` is, and only `stamp`
  /// is compared by `HouseholdMerge`.
  var updatedAt: Date?
  /// When and where this row was last written, for the household merge. Nil
  /// on rows created before the pantry was shared.
  var stamp: SyncStamp?
  /// Set when the row is deleted; the row lingers as a tombstone so the
  /// deletion can reach the other phones instead of being undone by them.
  var deletedAt: Date?

  // MARK: - Computed

  var expiryStatus: ExpiryStatus {
    guard let expiry = expiryDate else { return .none }
    let today = Calendar.current.startOfDay(for: .now)
    let target = Calendar.current.startOfDay(for: expiry)
    let days = Calendar.current.dateComponents([.day], from: today, to: target).day ?? 0
    if days < 0 { return .expired }
    if days <= 2 { return .critical }
    if days <= 7 { return .warning }
    return .ok
  }

  enum ExpiryStatus: String, Codable {
    case none, ok, warning, critical, expired

    var label: String? {
      switch self {
      case .none, .ok: nil
      case .warning: "Exp soon"
      case .critical: "Exp in 1-2d"
      case .expired: "Expired"
      }
    }

    /// Food that needs using. What ranking seeds from first, and what the
    /// "uses food that expires soon" badge is counted from.
    var isPressing: Bool {
      switch self {
      case .warning, .critical, .expired: true
      case .none, .ok: false
      }
    }
  }

  /// "2 cans", "1.5 kg".
  ///
  /// Total, and it has to be: this is rendered for every row on the pantry
  /// list, so anything it can trap on is a crash on the screen the app opens
  /// to — and one that repeats on every launch, because the offending row is on
  /// disk before it is ever drawn and there is no way to reach a delete button
  /// past the crash.
  ///
  /// `Int(q)` was that trap. It is a *trapping* conversion above `Int.max`, and
  /// nothing on the way in bounded the value: the typed-quantity field is a
  /// plain decimal-pad `TextField`, and `fromReceiptLine` reads a leading token
  /// as a count, so a receipt line beginning with a twenty-digit SKU produced
  /// `1.2e20` from an ordinary scan. Formatting a `Double` never traps.
  var quantityLabel: String? {
    guard let q = quantity, q > 0, q.isFinite else { return nil }
    // Grouping off: this is a count of tins, not a financial figure, and
    // "1,000 g" reads worse than "1000 g" on a pantry row. It also keeps the
    // output identical to the old `"\(Int(q))"` for every quantity anyone
    // actually has.
    let s =
      q == q.rounded()
      ? q.formatted(.number.precision(.fractionLength(0)).grouping(.never))
      : q.formatted(.number.precision(.fractionLength(1)).grouping(.never))
    guard let u = unit, !u.isEmpty else { return s }
    return "\(s) \(q == 1 ? Self.singularUnit(u) : Self.pluralUnit(u))"
  }

  /// The largest count worth believing from a scan or a typed field.
  ///
  /// Nobody has ten thousand of anything in a kitchen, so a number past this is
  /// a misread barcode, a SKU, or a fat finger — and treating it as a quantity
  /// is how absurd values reach the pantry file in the first place.
  static let maxBelievableQuantity: Double = 9999

  /// A quantity as typed, or nil when the string is not one.
  ///
  /// Locale-aware with a fallback: the decimal keypad shows the device's
  /// separator, so on a comma-locale phone `Double("0,5")` is nil and half a
  /// bottle silently became one. The plain initialiser is tried first so a
  /// pasted or hardware-typed "0.5" keeps working everywhere.
  static func believableQuantity(_ text: String) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return nil }
    let parsed =
      Double(trimmed)
      ?? Double(
        trimmed.replacingOccurrences(
          of: Locale.current.decimalSeparator ?? ".", with: "."))
    guard let parsed, parsed.isFinite, parsed > 0, parsed <= maxBelievableQuantity else {
      return nil
    }
    return parsed
  }

  /// Countable units agree with the number in both directions: typed adds
  /// store plurals ("cans") and the product sheet stores FoodUnit singulars
  /// ("can"), and rows must read right either way. Measured units (g, ml,
  /// oz) pass through untouched.
  private static let unitForms: [(singular: String, plural: String)] = [
    ("item", "items"), ("can", "cans"), ("bottle", "bottles"), ("jar", "jars"),
    ("bag", "bags"), ("box", "boxes"), ("pack", "packs"), ("carton", "cartons"),
    ("loaf", "loaves"), ("bunch", "bunches"), ("head", "heads"), ("stick", "sticks"),
    ("slice", "slices"), ("piece", "pieces"), ("cup", "cups"), ("serving", "servings"),
    ("container", "containers"), ("clove", "cloves"), ("egg", "eggs"),
  ]

  private static func singularUnit(_ unit: String) -> String {
    let u = unit.lowercased()
    return Self.unitForms.first { $0.singular == u || $0.plural == u }?.singular ?? unit
  }

  private static func pluralUnit(_ unit: String) -> String {
    let u = unit.lowercased()
    return Self.unitForms.first { $0.singular == u || $0.plural == u }?.plural ?? unit
  }

  /// True when a known quantity has run down to ≤ 1 unit. Items stocked at
  /// one (a single milk) aren't "low" until they dip below what was added;
  /// legacy rows with no recorded initial keep the old behavior.
  var isLowStock: Bool {
    guard let q = quantity, q > 0, q <= 1 else { return false }
    guard let initial = initialQuantity else { return true }
    return q < initial
  }

  /// True when the user said it's gone: the row stays as a restock reminder.
  var isOut: Bool { quantity == 0 }

  /// Ceiling used by the remaining-amount slider: what this item was stocked
  /// at, or the current amount, or 1 when nothing has been recorded yet.
  var stockCeiling: Double {
    max(initialQuantity ?? 0, quantity ?? 0, 1)
  }

  /// 0…1 fraction of stock left for the use slider.
  var remainingFraction: Double {
    guard let quantity else { return isOut ? 0 : 1 }
    return min(1, max(0, quantity / stockCeiling))
  }

  /// "Bought Sat 16 Aug", when a receipt told us when. Deliberately NOT folded
  /// into `summaryDescription`: that line already carries aisle, amount, brand,
  /// fill and expiry, is rendered on every pantry row, and does not have room
  /// for a sixth clause. This one is for the receipt review sheet.
  var purchaseLabel: String? {
    guard let purchasedAt else { return nil }
    return "Bought "
      + purchasedAt.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
  }

  /// Plain-language line under the name: aisle, how much is left, expiry.
  var summaryDescription: String {
    let aisle = (GroceryAisle.from(icon: categoryIcon) ?? GroceryAisle.classify(name)).title
    var parts: [String] = [aisle]
    if isOut {
      parts.append("None left")
    } else if let label = quantityLabel {
      parts.append("\(label) left")
    } else if remainingFraction < 1 {
      let pct = Int((remainingFraction * 100).rounded())
      parts.append("\(pct)% left")
    } else {
      parts.append("Amount not set")
    }
    if let brand, !brand.isEmpty {
      parts.insert(brand, at: 0)
    }
    if let size = packageSize, !size.isEmpty {
      parts.append(size)
    }
    if let fill = fillFraction {
      parts.append("\(Int((fill * 100).rounded()))% full")
    }
    if let expiry = expiryStatus.label {
      parts.append(expiry)
    }
    return parts.joined(separator: " · ")
  }

  /// Applies a 0…1 use-slider value onto `quantity`, establishing a baseline
  /// the first time the user sets an amount on an unknown row.
  mutating func applyRemainingFraction(_ fraction: Double) {
    let clamped = min(1, max(0, fraction))
    let ceiling = stockCeiling
    if initialQuantity == nil || (initialQuantity ?? 0) < ceiling {
      initialQuantity = ceiling
    }
    let raw = ceiling * clamped
    quantity = (raw * 100).rounded() / 100
    if unit == nil { unit = "items" }
  }
}

extension PantryItem {
  /// Convenience constructor for text-entry and grocery-list transfer.
  static func from(
    name: String,
    quantity: Double? = nil,
    unit: String? = nil,
    expiryDate: Date? = nil,
    barcode: String? = nil,
    imageURL: String? = nil,
    brand: String? = nil,
    fillFraction: Double? = nil
  ) -> PantryItem {
    let trimmed = name.trimmingCharacters(in: .whitespaces)
    return PantryItem(
      name: trimmed,
      quantity: quantity,
      unit: unit,
      expiryDate: expiryDate,
      categoryIcon: GroceryAisle.classify(trimmed).icon,
      barcode: barcode,
      imageURL: PantryProductImage.urlString(for: trimmed, preferred: imageURL),
      brand: brand?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
      fillFraction: fillFraction
    )
  }

  /// `from(...)` plus purchase defaults: a receipt or checkout line with no
  /// spoken amount is still one real item bought, and expiry starts at the
  /// category's shelf-life guess so the expiring-soon system has data to
  /// watch. Typed and spoken adds keep nil amounts on purpose — see
  /// PantryStore.addOrTopUp's "never invent stock" rule.
  static func stocked(
    name: String,
    quantity: Double? = nil,
    unit: String? = nil,
    barcode: String? = nil,
    brand: String? = nil,
    fillFraction: Double? = nil,
    purchasedAt: Date? = nil
  ) -> PantryItem {
    // Shelf life counts from the till, not from the scan. A receipt read on
    // Tuesday for a Saturday shop has already used three of the milk's twelve
    // days, and dating it from `.now` would hide that. `addedAt` still means
    // when the row entered the app — the two are not the same fact.
    var item = from(
      name: name,
      quantity: quantity ?? 1,
      unit: unit ?? "items",
      expiryDate: PantryShelfLife.defaultExpiry(for: name, from: purchasedAt ?? .now),
      barcode: barcode,
      brand: brand,
      fillFraction: fillFraction
    )
    item.purchasedAt = purchasedAt
    return item
  }

  /// Builds a pantry item from one OCR receipt line. Trailing bare numbers
  /// are prices ("MILK 2.49") and drop; a leading count becomes the stored
  /// quantity ("2 GREEN PEPPERS" → green peppers ×2). Returns nil when
  /// nothing item-like remains.
  static func fromReceiptLine(_ line: String, purchasedAt: Date? = nil) -> PantryItem? {
    var tokens = line.lowercased().split(separator: " ").map(String.init)
    while let last = tokens.last, isReceiptTrailer(last) {
      tokens.removeLast()
    }
    var nameTokens = tokens
    var quantity: Double? = 1
    let unit: String? = "items"
    // Bounded on purpose. An unbounded leading number reads a SKU or a UPC
    // printed at the head of the line as a count of nine hundred quintillion
    // tins, and that number then has to survive every screen that renders it.
    if let first = nameTokens.first, let amount = Double(first), amount > 0,
      amount <= 999
    {
      nameTokens.removeFirst()
      if let next = nameTokens.first, isCountUnit(next) {
        nameTokens.removeFirst()
        quantity = amount
      } else if let next = nameTokens.first, isSizeUnit(next) {
        nameTokens.removeFirst()
        quantity = 1
      } else {
        quantity = amount
      }
    }
    let cleaned = nameTokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    guard cleaned.contains(where: \.isLetter) else { return nil }
    guard !LabelText.isJunk(cleaned) else { return nil }
    return .stocked(name: cleaned, quantity: quantity, unit: unit, purchasedAt: purchasedAt)
  }

  private static let receiptCountUnits: Set<String> = ["ct", "ea", "pk", "pack", "pcs", "pc"]
  private static let receiptSizeUnits: Set<String> = [
    "lb", "lbs", "oz", "kg", "g", "ml", "l", "gal", "qt", "pt",
  ]

  private static func foldedUnit(_ token: String) -> String {
    token.trimmingCharacters(in: CharacterSet(charactersIn: ".,"))
  }

  private static func isCountUnit(_ token: String) -> Bool {
    receiptCountUnits.contains(foldedUnit(token))
  }

  private static func isSizeUnit(_ token: String) -> Bool {
    receiptSizeUnits.contains(foldedUnit(token))
  }

  private static func isReceiptTrailer(_ token: String) -> Bool {
    if Double(token) != nil || token == "@" || token == "x" { return true }
    return isCountUnit(token) || isSizeUnit(token)
  }

  /// Turns a spoken or typed measure ("2 lbs", "a dozen", "3 cans", "2")
  /// into a stored quantity and unit, so pantry rows show real amounts and
  /// meal deduction has something to draw down. Vague amounts ("a few")
  /// stay unknown rather than storing a guess.
  static func parsedMeasure(_ measure: String?) -> (quantity: Double?, unit: String?) {
    guard let measure = measure?.lowercased().trimmingCharacters(in: .whitespaces),
      !measure.isEmpty
    else { return (nil, nil) }
    if measure == "a dozen" || measure == "dozen" { return (12, "items") }
    if measure == "half a dozen" { return (6, "items") }

    let tokens = measure.split(separator: " ").map(String.init)
    guard let first = tokens.first else { return (nil, nil) }

    // Recipe measures often arrive unspaced ("200g", "2lbs"): peel the
    // numeric prefix off so the unit still counts.
    var amountText = first
    var attachedUnit: String?
    if Double(first) == nil {
      let digits = first.prefix { $0.isNumber || $0 == "." }
      let rest = first.dropFirst(digits.count)
      guard !digits.isEmpty, !rest.isEmpty else { return (nil, nil) }
      amountText = String(digits)
      attachedUnit = String(rest)
    }
    guard let amount = Double(amountText), amount > 0 else { return (nil, nil) }

    guard let unitToken = attachedUnit ?? (tokens.count > 1 ? tokens[1] : nil) else {
      return (amount, "items")
    }
    if unitToken == "dozen" { return (amount * 12, "items") }
    return (amount, canonicalUnit(unitToken))
  }

  private static func canonicalUnit(_ token: String) -> String {
    switch token {
    case "lb", "lbs", "pound", "pounds": "lb"
    case "kg", "kilo", "kilos", "kilogram", "kilograms": "kg"
    case "g", "gram", "grams": "g"
    case "oz", "ounce", "ounces": "oz"
    case "l", "liter", "liters", "litre", "litres": "L"
    case "gallon", "gallons": "gal"
    case "quart", "quarts": "qt"
    case "pint", "pints": "pt"
    case "cup", "cups": "cups"
    case "pack", "packs", "packet", "packets": "packs"
    case "bottle", "bottles": "bottles"
    case "can", "cans": "cans"
    case "jar", "jars": "jars"
    case "bag", "bags": "bags"
    case "box", "boxes": "boxes"
    case "loaf", "loaves": "loaves"
    case "bunch", "bunches": "bunches"
    case "carton", "cartons": "cartons"
    case "head", "heads": "heads"
    case "stick", "sticks": "sticks"
    default: token
    }
  }
}

// MARK: - Coding

// Hand-written, and deliberately in an extension: declaring an initializer in
// the struct body would suppress the memberwise init that every call site
// uses. Two things force it to be hand-written at all.
//
// First, tolerance. `PantryStore._load` falls back to `[]`, so one unreadable
// field must not empty the pantry — every property below decodes through
// `try?` onto its default.
//
// Second, `deletedAt`. `PantryStore` encodes dates as `.iso8601`, which has no
// sub-second component, and `HouseholdSnapshot` uses its own coder. A tombstone
// that fails to round-trip stops being a tombstone, which resurrects a deleted
// row on every phone in the household — so the deletion time is written as raw
// seconds, immune to whatever date strategy the enclosing coder happens to
// have. `SyncStamp` already does the same for its own timestamp.
extension PantryItem {
  enum CodingKeys: String, CodingKey {
    case id, name, addedAt, quantity, unit, expiryDate, initialQuantity
    case categoryIcon, barcode, imageURL, brand, fillFraction, purchasedAt
    case packageSize, itemDescription, catalogItemID, labelText
    case addedBy, updatedByMemberID, updatedAt, stamp
    /// Seconds since the reference date, not a `Date`. See the note above.
    case deletedAtSeconds = "deletedAt"
    /// What `addedBy` was called before it had to match `HouseholdSyncable`.
    /// Read-only: nothing has ever written it, but a file that carries one
    /// should not lose its attribution to a rename.
    case legacyAddedBy = "addedByMemberID"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    addedAt = (try? c.decode(Date.self, forKey: .addedAt)) ?? .now
    quantity = try? c.decodeIfPresent(Double.self, forKey: .quantity)
    unit = try? c.decodeIfPresent(String.self, forKey: .unit)
    expiryDate = try? c.decodeIfPresent(Date.self, forKey: .expiryDate)
    initialQuantity = try? c.decodeIfPresent(Double.self, forKey: .initialQuantity)
    categoryIcon = (try? c.decode(String.self, forKey: .categoryIcon)) ?? ""
    barcode = try? c.decodeIfPresent(String.self, forKey: .barcode)
    imageURL = try? c.decodeIfPresent(String.self, forKey: .imageURL)
    brand = try? c.decodeIfPresent(String.self, forKey: .brand)
    fillFraction = try? c.decodeIfPresent(Double.self, forKey: .fillFraction)
    purchasedAt = try? c.decodeIfPresent(Date.self, forKey: .purchasedAt)
    packageSize = try? c.decodeIfPresent(String.self, forKey: .packageSize)
    itemDescription = try? c.decodeIfPresent(String.self, forKey: .itemDescription)
    catalogItemID = try? c.decodeIfPresent(Int.self, forKey: .catalogItemID)
    labelText = try? c.decodeIfPresent(String.self, forKey: .labelText)
    addedBy =
      (try? c.decodeIfPresent(UUID.self, forKey: .addedBy)).flatMap { $0 }
      ?? (try? c.decodeIfPresent(UUID.self, forKey: .legacyAddedBy)).flatMap { $0 }
    updatedByMemberID = try? c.decodeIfPresent(UUID.self, forKey: .updatedByMemberID)
    updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
    deletedAt = (try? c.decodeIfPresent(Double.self, forKey: .deletedAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(addedAt, forKey: .addedAt)
    try c.encodeIfPresent(quantity, forKey: .quantity)
    try c.encodeIfPresent(unit, forKey: .unit)
    try c.encodeIfPresent(expiryDate, forKey: .expiryDate)
    try c.encodeIfPresent(initialQuantity, forKey: .initialQuantity)
    try c.encode(categoryIcon, forKey: .categoryIcon)
    try c.encodeIfPresent(barcode, forKey: .barcode)
    try c.encodeIfPresent(imageURL, forKey: .imageURL)
    try c.encodeIfPresent(brand, forKey: .brand)
    try c.encodeIfPresent(fillFraction, forKey: .fillFraction)
    try c.encodeIfPresent(purchasedAt, forKey: .purchasedAt)
    try c.encodeIfPresent(packageSize, forKey: .packageSize)
    try c.encodeIfPresent(itemDescription, forKey: .itemDescription)
    try c.encodeIfPresent(catalogItemID, forKey: .catalogItemID)
    try c.encodeIfPresent(labelText, forKey: .labelText)
    try c.encodeIfPresent(addedBy, forKey: .addedBy)
    try c.encodeIfPresent(updatedByMemberID, forKey: .updatedByMemberID)
    try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    try c.encodeIfPresent(stamp, forKey: .stamp)
    try c.encodeIfPresent(deletedAt?.timeIntervalSinceReferenceDate, forKey: .deletedAtSeconds)
  }
}

// MARK: - Household sync

extension PantryItem: HouseholdSyncable {
  /// Two phones that both stock "oat milk" before they have ever synced create
  /// two rows with two ids; this is what collapses them into one.
  ///
  /// Deliberately `PantryStore.identityKey` and not a key of its own: that is
  /// the function `add` and `addOrTopUp` already use to decide whether a row
  /// is the same item, so the merge and the store agree by construction. A
  /// merge key that disagreed with the local dedup rule would produce a row
  /// that splits in two on every sync and re-merges on every add, forever.
  var mergeKey: String? {
    let key = PantryStore.identityKey(self)
    return key.isEmpty ? nil : key
  }

  /// Only reachable when one device wrote the same row twice inside a single
  /// clock tick, but it still has to be total — see `HouseholdMerge.winner`.
  var syncTieBreak: String {
    let quantity = self.quantity.map { String($0) } ?? ""
    let expiry = expiryDate.map { String($0.timeIntervalSinceReferenceDate) } ?? ""
    let fill = fillFraction.map { String($0) } ?? ""
    return "\(name)|\(brand ?? "")|\(quantity)|\(unit ?? "")|\(expiry)|\(fill)"
  }
}
