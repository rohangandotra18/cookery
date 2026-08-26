import Foundation

/// One line on the shopping list.
///
/// Lines come from two places and behave differently on refresh:
/// - **derived** (`isManual == false`) — computed from planned meals minus the
///   pantry, and recomputed whenever the plan or pantry changes.
/// - **manual** (`isManual == true`) — typed by the user (milk, paper towels)
///   and never removed by a recompute.
struct GroceryLine: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  var name: String = ""
  /// Combined amount across every meal that wants it, e.g. "3 cups".
  var measure: String?
  var checked: Bool = false
  var isManual: Bool = false
  /// Meals that need this ingredient, for the "for Chicken Curry, Soup" line.
  var fromRecipes: [String] = []

  // MARK: - Household sync
  //
  // All three are Optional and hand-decoded, which is load-bearing rather than
  // stylistic — see the comment block in `PantryItem`. `GroceryListStore.load`
  // decodes through `try?` and falls back to `[]`, so a non-optional field
  // added here would silently empty the shopping list of every install that
  // upgrades. They stay Optional even though every new row sets them.

  /// When and where this row was last written. Nil on rows created before
  /// household sharing existed.
  var stamp: SyncStamp?
  /// Set when the row is deleted; the row lingers as a tombstone so the
  /// deletion can reach the other phones instead of being undone by them.
  var deletedAt: Date?
  /// `HouseholdMember.id` of whoever put it on the list, when known.
  var addedBy: UUID?
  /// On a tombstone: true when the *recompute* dropped the row rather than the
  /// user swiping it away. (Whether the household is told about it is a
  /// separate question — see `localOnly`.)
  ///
  /// Both are real deletions, but they mean different things to the next
  /// recompute. A swipe is "I don't
  /// want this, stop deriving it" and suppresses re-derivation for
  /// `GroceryListStore.derivedDeleteWindow`; a recompute drop is merely "the
  /// plan no longer asks for it", and suppressing *that* would mean putting
  /// Chicken Curry back on Tuesday failed to put its coconut milk back on the
  /// list. Always false on a live row.
  var droppedByRecompute: Bool = false
  /// On a tombstone: true when the deletion is only true **on this phone**.
  ///
  /// One thing is left in that category. Allergies and diets never leave the
  /// device that entered them — `HouseholdRosterEntry` is a stripped-down
  /// `HouseholdMember` precisely so they cannot — so "the only dish wanting
  /// this is one somebody here reacts to" is a local fact, not a household
  /// one. Published as an ordinary delete it strips the ingredient from the
  /// list of someone with no such allergy, and because that phone re-derives
  /// the row from the shared plan and re-stamps it, the two then delete and
  /// re-create it forever. So the row is buried here and the household is not
  /// told: `GroceryListStore.shareableRaw` holds these back from the push.
  ///
  /// "I already have this in the cupboard" used to be here too, and is not any
  /// more: the pantry syncs, so every phone reaches that conclusion from the
  /// same shelves and the tombstone is safe to publish. Always false on a live
  /// row.
  var localOnly: Bool = false

  /// A deletion this device must keep to itself. See `localOnly`.
  var isLocalDeletion: Bool { deletedAt != nil && localOnly }

  init(
    id: UUID = UUID(),
    name: String,
    measure: String? = nil,
    checked: Bool = false,
    isManual: Bool = false,
    fromRecipes: [String] = [],
    stamp: SyncStamp? = nil,
    deletedAt: Date? = nil,
    addedBy: UUID? = nil,
    droppedByRecompute: Bool = false,
    localOnly: Bool = false
  ) {
    self.id = id
    self.name = name
    self.measure = measure
    self.checked = checked
    self.isManual = isManual
    self.fromRecipes = fromRecipes
    self.stamp = stamp
    self.deletedAt = deletedAt
    self.addedBy = addedBy
    self.droppedByRecompute = droppedByRecompute
    self.localOnly = localOnly
  }

  /// Supermarket section, reusing the classifier the pantry already groups by
  /// so the list walks the store in the same order the pantry is organised.
  var aisle: GroceryAisle {
    GroceryAisle.classify(name)
  }

  /// Stable identity for carrying checked state across a recompute. Derived
  /// lines get new UUIDs each time, so ticking is matched by name instead.
  var matchKey: String {
    PantryStore.normalize(name)
  }

  var subtitle: String? {
    guard !fromRecipes.isEmpty else { return nil }
    if fromRecipes.count == 1 { return "for \(fromRecipes[0])" }
    return "for \(fromRecipes.count) meals"
  }

  // Tolerant decode, same rule as the other persisted models.
  enum CodingKeys: String, CodingKey {
    case id, name, measure, checked, isManual, fromRecipes
    case stamp, addedBy, droppedByRecompute, localOnly
    /// Seconds since the reference date, not a `Date`. `GroceryListStore` and
    /// `MealPlanStore` configure their date strategies differently, and a
    /// tombstone that fails to decode because it was written by the other
    /// coder stops being a tombstone — which resurrects a deleted row.
    case deletedAtSeconds = "deletedAt"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    measure = try? c.decodeIfPresent(String.self, forKey: .measure)
    checked = (try? c.decode(Bool.self, forKey: .checked)) ?? false
    isManual = (try? c.decode(Bool.self, forKey: .isManual)) ?? false
    fromRecipes = (try? c.decode([String].self, forKey: .fromRecipes)) ?? []
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
    deletedAt = (try? c.decodeIfPresent(Double.self, forKey: .deletedAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
    addedBy = try? c.decodeIfPresent(UUID.self, forKey: .addedBy)
    droppedByRecompute = (try? c.decode(Bool.self, forKey: .droppedByRecompute)) ?? false
    localOnly = (try? c.decode(Bool.self, forKey: .localOnly)) ?? false
  }

  // Hand-written so `deletedAt` is written as a raw Double regardless of the
  // encoder's date strategy. Everything else matches what the synthesized
  // encoder wrote, so files stay readable by older builds.
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encodeIfPresent(measure, forKey: .measure)
    try c.encode(checked, forKey: .checked)
    try c.encode(isManual, forKey: .isManual)
    try c.encode(fromRecipes, forKey: .fromRecipes)
    try c.encodeIfPresent(stamp, forKey: .stamp)
    try c.encodeIfPresent(deletedAt?.timeIntervalSinceReferenceDate, forKey: .deletedAtSeconds)
    try c.encodeIfPresent(addedBy, forKey: .addedBy)
    // Only written when set, so a live row's JSON is byte-for-byte what older
    // builds already wrote and still read.
    if droppedByRecompute { try c.encode(true, forKey: .droppedByRecompute) }
    if localOnly { try c.encode(true, forKey: .localOnly) }
  }
}

extension GroceryLine: HouseholdSyncable {
  /// Two phones that both add "milk" before they have ever synced create two
  /// rows with two ids; the normalized name is what collapses them into one.
  /// It is the same key `GroceryListStore.refresh` already uses to carry
  /// checked state across a recompute, so the two agree by construction.
  var mergeKey: String? {
    matchKey.isEmpty ? nil : matchKey
  }

  var syncTieBreak: String {
    "\(name)|\(measure ?? "")|\(checked)|\(isManual)|\(fromRecipes.joined(separator: ","))"
  }
}
