import Foundation

/// A meal the user intends to cook.
///
/// Stores recipe *identity* rather than a fetched `RecipeDetail`: details are
/// large, change when the corpus is reseeded, and are already memoised by
/// `RecipeService.detail(id:)`. Keeping the plan light means it survives
/// corpus updates and stays cheap to persist.
///
/// `day` is nil in `.simpleList` planning mode, and one of
/// `MealPlanBuilder.days` in `.byDay` mode.
struct PlannedMeal: Codable, Identifiable, Equatable, Sendable {
  var id: UUID = UUID()
  var recipeID: String = ""
  var recipeName: String = ""
  var thumbnailURL: String?
  var day: String?
  var servings: Int = 2
  var addedAt: Date = .now

  // MARK: - Household sync
  //
  // Optional and hand-decoded for the same reason as on `GroceryLine`:
  // `MealPlanStore._load` falls back to `[]`, so a field that fails to decode
  // erases the week rather than raising anything the user can see.

  var stamp: SyncStamp?
  var deletedAt: Date?
  /// `HouseholdMember.id` of whoever put this dish on the plan.
  var addedBy: UUID?

  init(
    id: UUID = UUID(),
    recipeID: String,
    recipeName: String,
    thumbnailURL: String? = nil,
    day: String? = nil,
    servings: Int = 2,
    addedAt: Date = .now,
    stamp: SyncStamp? = nil,
    deletedAt: Date? = nil,
    addedBy: UUID? = nil
  ) {
    self.id = id
    self.recipeID = recipeID
    self.recipeName = recipeName
    self.thumbnailURL = thumbnailURL
    self.day = day
    self.servings = servings
    self.addedAt = addedAt
    self.stamp = stamp
    self.deletedAt = deletedAt
    self.addedBy = addedBy
  }

  /// Builds a planned meal from a ranked recipe the user picked.
  init(from recipe: RankedRecipe, day: String? = nil, servings: Int) {
    self.init(
      recipeID: recipe.id,
      recipeName: recipe.summary.name,
      thumbnailURL: recipe.summary.thumbnailURL?.absoluteString,
      day: day,
      servings: servings
    )
  }

  var thumbnail: URL? {
    guard let thumbnailURL, !thumbnailURL.isEmpty else { return nil }
    return URL(string: thumbnailURL)
  }

  // Tolerant decoding, same rule as `PantryItem` and `HouseholdMember`: the
  // store falls back to an empty plan on failure, so a single unreadable
  // field must not wipe the week.
  enum CodingKeys: String, CodingKey {
    case id, recipeID, recipeName, thumbnailURL, day, servings, addedAt
    case stamp, addedBy
    /// Seconds since the reference date rather than a `Date` — see the same
    /// key on `GroceryLine` for why the encoder's date strategy must not be
    /// able to reach a tombstone.
    case deletedAtSeconds = "deletedAt"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
    recipeID = (try? c.decode(String.self, forKey: .recipeID)) ?? ""
    recipeName = (try? c.decode(String.self, forKey: .recipeName)) ?? ""
    thumbnailURL = try? c.decodeIfPresent(String.self, forKey: .thumbnailURL)
    day = try? c.decodeIfPresent(String.self, forKey: .day)
    servings = (try? c.decode(Int.self, forKey: .servings)) ?? 2
    addedAt = (try? c.decode(Date.self, forKey: .addedAt)) ?? .now
    stamp = try? c.decodeIfPresent(SyncStamp.self, forKey: .stamp)
    deletedAt = (try? c.decodeIfPresent(Double.self, forKey: .deletedAtSeconds))
      .flatMap { $0 }
      .map { Date(timeIntervalSinceReferenceDate: $0) }
    addedBy = try? c.decodeIfPresent(UUID.self, forKey: .addedBy)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(recipeID, forKey: .recipeID)
    try c.encode(recipeName, forKey: .recipeName)
    try c.encodeIfPresent(thumbnailURL, forKey: .thumbnailURL)
    try c.encodeIfPresent(day, forKey: .day)
    try c.encode(servings, forKey: .servings)
    // Left to the encoder's date strategy on purpose: `addedAt` is what
    // existing files hold and older builds still read it.
    try c.encode(addedAt, forKey: .addedAt)
    try c.encodeIfPresent(stamp, forKey: .stamp)
    try c.encodeIfPresent(deletedAt?.timeIntervalSinceReferenceDate, forKey: .deletedAtSeconds)
    try c.encodeIfPresent(addedBy, forKey: .addedBy)
  }
}

extension PlannedMeal: HouseholdSyncable {
  /// In `.byDay` mode the *day* is the slot: `MealPlanStore.add` already
  /// replaces whatever was on Tuesday when you assign Tuesday, and the plan
  /// screen renders one dish per day. So two phones that each fill Tuesday
  /// have to converge on one dish, or the loser becomes a row nobody can see
  /// or delete.
  ///
  /// Undated meals (`.simpleList` mode) get no merge key: a flat list may
  /// legitimately hold the same dish twice, and collapsing those would delete
  /// a meal the user deliberately added.
  var mergeKey: String? {
    guard let day, !day.isEmpty else { return nil }
    return "day:\(day)"
  }

  var syncTieBreak: String {
    "\(recipeID)|\(recipeName)|\(day ?? "")|\(servings)"
  }
}
