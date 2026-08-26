import Foundation

/// Pantry persistence and recipe matching, adapted from Pearl's `PantryStore`.
final class PantryStore: @unchecked Sendable {
  static let shared = PantryStore()

  private let lock = NSLock()
  private let key = "cookery_items_v2"

  private init() {}

  enum AddOutcome: Equatable {
    case added(PantryItem)
    case duplicate(existing: PantryItem)
    case toppedUp(PantryItem)
    /// The row was found and its expiry, purchase stamp and photo were
    /// refreshed, but the amount could not be added because the two units do
    /// not describe the same kind of quantity ("1 lb" onto "3 cans"). Distinct
    /// from `.duplicate` so a caller can tell "you already have this" from
    /// "your shopping did not move the stock" instead of silently dropping it.
    case unmergeableUnit(row: PantryItem)
    case invalid
  }

  /// The pantry as the user sees it: tombstones filtered out.
  func loadAll() -> [PantryItem] {
    lock.lock()
    defer { lock.unlock() }
    return HouseholdMerge.alive(_load())
  }

  /// Everything on disk, tombstones included. Only sync and the store's own
  /// mutations need this.
  func loadRaw() -> [PantryItem] {
    lock.lock()
    defer { lock.unlock() }
    return _load()
  }

  /// A name and the unit its row was measured in, for the typed-add
  /// completions.
  struct KnownName: Equatable, Sendable {
    var name: String
    var unit: String?
  }

  /// Names this pantry has ever held — tombstones included, because the thing
  /// being typed back in is usually the thing that ran out. One entry per
  /// identity, the most recently touched spelling winning.
  func knownNames() -> [KnownName] {
    lock.lock()
    defer { lock.unlock() }
    var seen = Set<String>()
    return _load()
      .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
      .compactMap { item in
        let key = Self.identityKey(item)
        guard !key.isEmpty, seen.insert(key).inserted else { return nil }
        return KnownName(name: item.name, unit: item.unit?.nilIfEmpty)
      }
  }

  /// What this phone tells the household about its pantry.
  ///
  /// Nothing is held back, unlike `GroceryListStore.shareableRaw`: the pantry
  /// is shared wholesale, so a row buried here is buried for everyone and a
  /// jar stocked here is stocked for everyone. That is the whole point of the
  /// feature, and it is also what makes the derived grocery list converge —
  /// every phone now recomputes against the same shelves instead of its own.
  func shareableRaw() -> [PantryItem] { loadRaw() }

  @discardableResult
  func add(_ item: PantryItem) -> AddOutcome {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    let normalized = Self.identityKey(item)
    guard !normalized.isEmpty else { return .invalid }
    if let existing = items.first(where: {
      $0.deletedAt == nil && Self.identityKey($0) == normalized
    }) {
      return .duplicate(existing: existing)
    }
    let inserted = _insertOrRevive(item, key: normalized, into: &items)
    _save(items)
    notifyHousehold()
    return .added(inserted)
  }

  /// Appends a new row, or revives the tombstone of the same item if the
  /// household has one.
  ///
  /// Reviving matters more than it looks. A fresh id beside an existing
  /// tombstone gives the other phones two rows for one jar: they merge the new
  /// id as a new item, and go on holding a tombstone that now shadows nothing.
  /// Reusing the id makes the re-add an ordinary edit that beats the deletion
  /// on `stamp`, which is exactly what it is.
  ///
  /// Assumes `lock` is held and `key` is non-empty.
  private func _insertOrRevive(
    _ item: PantryItem, key: String, into items: inout [PantryItem]
  ) -> PantryItem {
    var inserted = Self.withStockBaseline(item)
    inserted.updatedAt = .now
    inserted.deletedAt = nil
    if let idx = items.firstIndex(where: {
      $0.deletedAt != nil && Self.identityKey($0) == key
    }) {
      inserted.id = items[idx].id
      inserted.addedBy = items[idx].addedBy
      items[idx] = HouseholdMerge.stamped(inserted)
      return items[idx]
    }
    let stamped = HouseholdMerge.stamped(inserted)
    items.append(stamped)
    return stamped
  }

  @discardableResult
  func addOrTopUp(_ item: PantryItem) -> AddOutcome {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    let outcome = _addOrTopUp(item, into: &items)
    switch outcome {
    case .added, .toppedUp, .unmergeableUnit:
      _save(items)
      notifyHousehold()
    case .duplicate, .invalid:
      break
    }
    return outcome
  }

  /// Every item in one pass: one file read, one write, one household
  /// notification. "Add 20 to pantry" off a receipt used to be 20 full
  /// decode-merge-encode cycles on the main thread — a visible freeze.
  func addOrTopUpAll(_ incoming: [PantryItem]) -> [AddOutcome] {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    var dirty = false
    let outcomes = incoming.map { item in
      let outcome = _addOrTopUp(item, into: &items)
      switch outcome {
      case .added, .toppedUp, .unmergeableUnit: dirty = true
      case .duplicate, .invalid: break
      }
      return outcome
    }
    if dirty {
      _save(items)
      notifyHousehold()
    }
    return outcomes
  }

  /// The merge itself, against an in-hand array. Callers own the lock, the
  /// load, the save and the notification.
  private func _addOrTopUp(_ item: PantryItem, into items: inout [PantryItem]) -> AddOutcome {
    let normalized = Self.identityKey(item)
    guard !normalized.isEmpty else { return .invalid }
    guard
      let idx = items.firstIndex(where: {
        $0.deletedAt == nil && Self.identityKey($0) == normalized
      })
    else {
      let inserted = _insertOrRevive(item, key: normalized, into: &items)
      return .added(inserted)
    }
    let existing = items[idx]
    guard let addedQuantity = item.quantity, addedQuantity > 0 else {
      return .duplicate(existing: existing)
    }
    let hasStock = (existing.quantity ?? 0) > 0
    // Amounts only add when they describe the same kind of quantity. "500 g"
    // and "1 lb" do — through grams — and used to be dropped on the floor
    // here; "500 g" and "1 items" do not, and inventing a conversion there
    // would be worse than declining one. An out-of-stock row has no amount to
    // contradict, so the incoming one simply becomes the row's.
    let addedInStoredUnit: Double? =
      hasStock
      ? Self.converted(
        amount: addedQuantity, unit: item.unit, to: existing.unit, name: existing.name)
      : addedQuantity
    var merged = existing
    if let addedInStoredUnit {
      merged.quantity = Self.rounded((hasStock ? existing.quantity ?? 0 : 0) + addedInStoredUnit)
      if !hasStock || existing.unit == nil { merged.unit = item.unit ?? existing.unit }
    }
    ensureUserSetExpiriesLoaded()
    merged.expiryDate = Self.toppedUpExpiry(
      existing: merged.expiryDate, incoming: item,
      existingWasUserSet: userSetExpiries.contains(existing.id))
    // Same rule for the purchase stamp, so the row reports the most recent shop
    // rather than whichever receipt happened to be scanned last.
    merged.purchasedAt = Self.extended(merged.purchasedAt, with: item.purchasedAt)
    if let incoming = item.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
      !incoming.isEmpty
    {
      let existingPhoto = merged.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if existingPhoto.isEmpty || existingPhoto.contains("themealdb.com/images/ingredients/") {
        merged.imageURL = incoming
      }
    }
    if let incomingBrand = item.brand?.nilIfEmpty, merged.brand == nil {
      merged.brand = incomingBrand
    }
    if let fill = item.fillFraction { merged.fillFraction = fill }
    merged.initialQuantity = max(merged.initialQuantity ?? 0, merged.quantity ?? 0)
    merged.updatedAt = .now
    // Topping up an existing row is an edit; the row keeps its author or none.
    merged = HouseholdMerge.stamped(merged, author: nil)
    items[idx] = merged
    // The purchase still happened even when the amounts refuse to combine:
    // the expiry, the purchase stamp and the product photo above are all
    // real, and only the number is unknown. Say so rather than reporting a
    // duplicate the caller reads as "nothing to do".
    return addedInStoredUnit == nil ? .unmergeableUnit(row: merged) : .toppedUp(merged)
  }

  func update(_ item: PantryItem) {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    // Alive rows only. An edit sheet is opened from a visible row, so a
    // tombstone matching by id means the household deleted it while the sheet
    // was open — and silently un-deleting it on save is not what either person
    // asked for.
    if let idx = items.firstIndex(where: { $0.id == item.id && $0.deletedAt == nil }) {
      noteExpiryEdit(from: items[idx], to: item)
      var updated = item
      if let quantity = updated.quantity, quantity > 0 {
        updated.initialQuantity = max(updated.initialQuantity ?? 0, quantity)
      }
      updated.updatedAt = .now
      updated.deletedAt = nil
      items[idx] = HouseholdMerge.stamped(updated, author: nil)
    }
    _save(items)
    notifyHousehold()
  }

  /// Deletes by tombstone rather than by dropping the row.
  ///
  /// A hard delete is invisible to the rest of the household — there is
  /// nothing left to say the row ever existed — so the next phone to push
  /// simply puts it back, and the two devices undo each other forever.
  func remove(id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    guard let idx = items.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
    items[idx] = HouseholdMerge.tombstone(items[idx])
    _save(items)
    ensureUserSetExpiriesLoaded()
    if userSetExpiries.remove(id) != nil { persistUserSetExpiries() }
    notifyHousehold()
  }

  /// The Undo half of swipe-to-delete: revives the tombstone with the fields
  /// the row had when it left the screen.
  ///
  /// Stamped fresh rather than restored byte-for-byte, because the tombstone
  /// has already been offered to the household — an un-delete that keeps the
  /// old stamp loses to its own tombstone on the next merge and the row
  /// vanishes again. The restored expiry is marked user-set: it is the date
  /// the user just chose to keep, whatever first wrote it.
  func restore(_ item: PantryItem) {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    var revived = item
    revived.deletedAt = nil
    revived.updatedAt = .now
    let stamped = HouseholdMerge.stamped(revived, author: nil)
    if let idx = items.firstIndex(where: { $0.id == item.id }) {
      items[idx] = stamped
    } else {
      items.append(stamped)
    }
    _save(items)
    if revived.expiryDate != nil {
      ensureUserSetExpiriesLoaded()
      if userSetExpiries.insert(revived.id).inserted { persistUserSetExpiries() }
    }
    notifyHousehold()
  }

  /// Wipes the file outright, tombstones and all.
  ///
  /// Not what the user's "clear pantry" does — that is `clearAll`, which
  /// tombstones so the household hears about it. This is the hard reset the
  /// other two stores expose under the same name, and the only correct use for
  /// it is a device that is leaving the household or a test starting clean.
  func clear() {
    lock.lock()
    defer { lock.unlock() }
    FileStore.clear(key: key)
    userSetExpiries.removeAll()
    userSetExpiriesLoaded = true
    FileStore.clear(key: userSetExpiryKey)
  }

  /// Empties the pantry by tombstoning every row, not by deleting the file.
  ///
  /// Deliberately the same rule as `remove`, and for the same reason: clearing
  /// the file leaves nothing to tell the household the rows are gone, so the
  /// next pull hands the entire pantry straight back. The tombstones cost a
  /// few kilobytes and `_save` collects them once the grace period is up.
  func clearAll() {
    lock.lock()
    let cleared = _load().map { $0.deletedAt == nil ? HouseholdMerge.tombstone($0) : $0 }
    _save(cleared)
    userSetExpiries.removeAll()
    userSetExpiriesLoaded = true
    FileStore.clear(key: userSetExpiryKey)
    lock.unlock()
    notifyHousehold()
  }

  /// Draws a cooked dish's ingredients out of the pantry.
  ///
  /// `scale` is servings-cooked over `RecipeDetail.baseServings` — the yield
  /// the recipe states, falling back to `CookPlan.assumedServings` when it
  /// states none. Both screens that offer "I cooked this" display the measures
  /// multiplied by that factor, so the deduction has to use the same one.
  /// Deducting the unscaled figure took the pantry down by an amount the user
  /// was never shown — wrong by exactly the scale factor, on the default
  /// install, in whichever direction they had moved the stepper.
  ///
  /// **Known limit, accepted.** A deduction is the one pantry edit that is a
  /// *delta* rather than a value, and `HouseholdMerge` merges values. Two
  /// people cooking from the same shelf inside one sync cycle — one taking 2
  /// eggs, one taking 3, from a carton of 10 — resolve to 8 or 7, never 5,
  /// because last-writer-wins keeps one subtraction and discards the other.
  /// Fixing it properly means storing quantity as a per-member ledger of
  /// deltas and summing on read, which is a great deal of machinery for a race
  /// that needs two cooks in one kitchen in the same minute and that the next
  /// receipt scan corrects anyway. If this ever stops being rare, the ledger
  /// is the fix — not a smarter comparison, which cannot work.
  @discardableResult
  func deductIngredients(
    _ ingredients: [RecipeIngredient], scale: Double = 1
  ) -> (deducted: [String], low: [String]) {
    lock.lock()
    defer { lock.unlock() }
    var items = _load()
    var deducted: [String] = []
    var low: [String] = []
    for ingredient in ingredients {
      let ingredientKey = Self.normalize(ingredient.name)
      guard !ingredientKey.isEmpty else { continue }
      let match =
        items.firstIndex(where: {
          $0.deletedAt == nil && Self.normalize($0.name) == ingredientKey
        })
        ?? items.firstIndex(where: {
          $0.deletedAt == nil
            && Self.ingredientMatches(
              pantryItem: Self.normalize($0.name), recipeItem: ingredientKey)
        })
      guard let idx = match, let qty = items[idx].quantity else { continue }
      // The name, when the measure column is empty. Plenty of corpus rows put
      // the whole quantity in the name — "2 eggs" with no measure — because
      // the loader only lifts a leading token out when it is all digits. The
      // recipe screen and the grocery list both read the count out of the name
      // for those rows; reading only `measure` here meant cooking one took
      // nothing at all off the shelf, while the screen said five cups.
      let written = ingredient.measure.trimmingCharacters(in: .whitespaces)
      let source = written.isEmpty ? ingredient.name : written
      guard let taken = Self.deduction(from: items[idx], measure: source, scale: scale)
      else { continue }
      items[idx].quantity = Self.rounded(max(0, qty - taken))
      items[idx].updatedAt = .now
      items[idx] = HouseholdMerge.stamped(items[idx], author: nil)
      deducted.append(items[idx].name)
      if items[idx].isLowStock || items[idx].isOut { low.append(items[idx].name) }
    }
    _save(items)
    notifyHousehold()
    return (deducted, low)
  }

  // MARK: - Sharing

  /// Folds the household's pantry into this phone's. Returns the visible
  /// pantry after the merge so the caller can refresh in one step.
  ///
  /// No `notifyHousehold()` here, deliberately. Notifying on a merge turns
  /// every pull into a push two seconds later, and two phones doing that to
  /// each other never go quiet.
  @discardableResult
  func applyRemote(_ remote: [PantryItem], now: Date = .now) -> [PantryItem] {
    lock.lock()
    defer { lock.unlock() }
    let merged = HouseholdMerge.merge(local: _load(), remote: remote, now: now)
    _save(merged)
    return HouseholdMerge.alive(merged)
  }

  /// Tells the share store this phone changed something.
  ///
  /// Hops to the main actor rather than being called by every view, because
  /// pantry rows are written from a dozen places — receipt scan, shelf scan,
  /// barcode, NFC, the add sheet, the cook screen — and a mutation that forgot
  /// to announce itself is a change the household never hears about. Doing it
  /// here means the announcement cannot be forgotten.
  ///
  /// Fire-and-forget: `noteLocalChange` coalesces on a two-second debounce, so
  /// a receipt registering twenty items is one push, and it returns
  /// immediately when sharing is off.
  private func notifyHousehold() {
    Task { @MainActor in HouseholdShareStore.shared.noteLocalChange() }
  }

  /// How much a recipe measure takes off one pantry row, in that row's own
  /// unit. `nil` when the measure names no amount at all ("Salt to taste").
  ///
  /// The old code subtracted the parsed number and threw the unit away, and
  /// that is not survivable now that every automated add path — receipt line,
  /// shelf scan, barcode, NFC, grocery check-off, starter staples — stores
  /// `quantity 1, unit "items"`. "2 cups" off a one-carton row computed
  /// `max(0, 1 - 2) = 0`: the row read "None left", dropped out of
  /// `normalizedNames()`, and so stopped covering the ingredient — which put
  /// it straight back on the shared grocery list. `addOrTopUp` has refused
  /// cross-family arithmetic since it was written; this is the same rule on
  /// the way out.
  static func deduction(from stored: PantryItem, measure: String, scale: Double) -> Double? {
    let parsed = IngredientMeasure.parse(measure)
    guard let amount = parsed.amount, amount > 0 else { return nil }
    if let exact = converted(
      amount: amount * scale, unit: parsed.unit, to: stored.unit, name: stored.name)
    {
      return exact
    }
    // No conversion exists: "2 cups" against a row counted in cartons, or the
    // "3 cloves" a bulb is not counted in. Nobody told us how many cups are in
    // the carton or how many cloves are on the bulb, so any subtraction is
    // invented — but a cook did draw *some* of it down, and leaving the row
    // untouched is a lie in the other direction.
    //
    // So: a share of what is *left*, not of what was bought. Off the stocked
    // ceiling, a row already down to a tenth went straight to zero in one
    // cook, and zero is the one wrong answer that does damage — `isOut` drops
    // the row out of `normalizedNames()`, Cook stops ranking against it and
    // the shared grocery list re-derives food the user has in the cupboard.
    // Off what remains it decays instead: four cooks leave about a third, and
    // no guess ever empties the row — only the user saying so does.
    //
    // `scale` multiplies the share, because cooking for eight really does use
    // more than cooking for four, and it is capped so that no serving count
    // turns the guess back into an emptied row.
    let remaining = max(0, stored.quantity ?? stored.stockCeiling)
    let share = min(unmeasuredCookFraction * max(0, scale), unmeasuredCookCeiling)
    return rounded(remaining * share)
  }

  /// The share of what is left on an unmeasurable row that one four-serving
  /// cook is assumed to use.
  static let unmeasuredCookFraction = 0.25

  /// The most of what is left one unconvertible cook may take, however many
  /// servings it was scaled to. Something always survives, because the number
  /// is a guess and "None left" is the guess the user cannot ignore.
  static let unmeasuredCookCeiling = 0.75

  func matchScore(for ingredients: [RecipeIngredient]) -> (have: Int, total: Int) {
    matchScore(for: ingredients, pantry: normalizedNames())
  }

  func matchScore(for ingredients: [RecipeIngredient], pantry: [String]) -> (have: Int, total: Int) {
    let valid = ingredients.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
    guard !pantry.isEmpty, !valid.isEmpty else { return (0, valid.count) }
    let have = valid.filter { ing in
      let n = Self.normalize(ing.name)
      return pantry.contains { p in Self.ingredientMatches(pantryItem: p, recipeItem: n) }
    }.count
    return (have, valid.count)
  }

  func normalizedNames() -> [String] {
    loadAll().filter { !$0.isOut }.map { Self.normalize($0.name) }
  }

  struct BarcodeLookup: Codable, Equatable {
    let name: String
    let imageURL: String?
    let brand: String?
    /// Net package size as the product database prints it — "500 g", "1.5 L".
    /// Optional-with-default so rows cached before the field existed decode.
    var size: String?
  }

  private var barcodeCache: [String: BarcodeLookup] = [:]
  private let barcodeCacheKey = "barcode_cache_v1"
  private var barcodeCacheLoaded = false

  // MARK: - User-taught barcode names

  /// Barcodes the user named themselves after no database knew the product.
  /// Persisted to disk so a weekly repeat scan resolves instantly forever.
  private var userBarcodeNames: [String: String] = [:]
  private let userBarcodeNamesKey = "user_barcode_names_v1"
  private var userBarcodeNamesLoaded = false

  private func cachedBarcode(_ barcode: String) -> BarcodeLookup? {
    lock.lock()
    defer { lock.unlock() }
    ensureBarcodeCacheLoaded()
    return barcodeCache[barcode]
  }

  private func storeBarcode(_ barcode: String, _ hit: BarcodeLookup) {
    lock.lock()
    barcodeCache[barcode] = hit
    let snapshot = barcodeCache
    lock.unlock()
    persistBarcodeCache(snapshot)
  }

  /// Loads the on-disk barcode cache lazily on first access so repeat scans
  /// after app restart resolve instantly without hitting Open Food Facts.
  private func ensureBarcodeCacheLoaded() {
    guard !barcodeCacheLoaded else { return }
    barcodeCacheLoaded = true
    guard let data = FileStore.read(key: barcodeCacheKey),
      let disk = try? JSONDecoder().decode([String: BarcodeLookup].self, from: data)
    else { return }
    for (k, v) in disk where barcodeCache[k] == nil { barcodeCache[k] = v }
  }

  private func persistBarcodeCache(_ snapshot: [String: BarcodeLookup]) {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(snapshot) else { return }
    let key = barcodeCacheKey
    FileStore.writeAsync(data, key: key)
  }

  // MARK: - User-taught barcode names

  private func ensureUserBarcodeNamesLoaded() {
    guard !userBarcodeNamesLoaded else { return }
    userBarcodeNamesLoaded = true
    guard let data = FileStore.read(key: userBarcodeNamesKey),
      let disk = try? JSONDecoder().decode([String: String].self, from: data)
    else { return }
    for (k, v) in disk where userBarcodeNames[k] == nil { userBarcodeNames[k] = v }
  }

  /// Returns the user's custom name for a barcode, if they named it before.
  func userNamedBarcode(_ barcode: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    ensureUserBarcodeNamesLoaded()
    let canon = BarcodeCodec.canonical(barcode)
    for key in BarcodeCodec.lookupKeys(barcode) {
      if let name = userBarcodeNames[key] { return name }
    }
    if let name = userBarcodeNames[canon] { return name }
    return nil
  }

  /// Teach the mapping so future scans of this barcode resolve instantly.
  func teachBarcodeName(barcode: String, name: String) {
    let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else { return }
    lock.lock()
    ensureUserBarcodeNamesLoaded()
    // Fault the barcode cache in too, not just the taught names.
    //
    // The whole cache is written back from `barcodeCache` a few lines below.
    // Without this, a fresh launch whose cache had not yet been read wrote a
    // one-entry snapshot over a file holding every barcode the app had ever
    // resolved — so renaming one item in the review sheet silently threw away
    // the lookup cache and every later scan paid a network round trip again.
    ensureBarcodeCacheLoaded()
    let canon = BarcodeCodec.canonical(barcode)
    userBarcodeNames[canon] = cleaned
    // Also cache as a BarcodeLookup so the standard lookup path finds it.
    barcodeCache[canon] = BarcodeLookup(name: cleaned, imageURL: nil, brand: nil)
    let snapshot = userBarcodeNames
    let cacheSnapshot = barcodeCache
    lock.unlock()
    let encoder = JSONEncoder()
    let namesKey = userBarcodeNamesKey
    let cacheKey = barcodeCacheKey
    if let data = try? encoder.encode(snapshot) {
      FileStore.writeAsync(data, key: namesKey)
    }
    if let cacheData = try? encoder.encode(cacheSnapshot) {
      FileStore.writeAsync(cacheData, key: cacheKey)
    }
  }

  func peekBarcodeProduct(barcode: String) -> BarcodeLookup? {
    // User-taught names take priority over everything.
    if let name = userNamedBarcode(barcode) {
      return BarcodeLookup(name: name, imageURL: nil, brand: nil)
    }
    for key in BarcodeCodec.lookupKeys(barcode) {
      if let cached = cachedBarcode(key) { return cached }
    }
    return nil
  }

  func lookupBarcodeProduct(barcode: String, timeout: TimeInterval = 8) async -> BarcodeLookup? {
    if let cached = peekBarcodeProduct(barcode: barcode) { return cached }
    let keys = BarcodeCodec.lookupKeys(barcode)

    let fields = [
      "product_name",
      "brands",
      "quantity",
      "image_front_small_url",
      "image_front_url",
      "image_url",
    ].joined(separator: ",")
    for key in keys {
      guard
        let url = URL(
          string: "https://world.openfoodfacts.org/api/v2/product/\(key)?fields=\(fields)")
      else { continue }
      var request = URLRequest(url: url)
      request.timeoutInterval = timeout
      do {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 { continue }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let product = json["product"] as? [String: Any],
          let name = product["product_name"] as? String,
          !name.trimmingCharacters(in: .whitespaces).isEmpty
        else { continue }
        let imageCandidates = [
          product["image_front_small_url"] as? String,
          product["image_front_url"] as? String,
          product["image_url"] as? String,
        ]
        let imageURL =
          imageCandidates
          .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
          .first { !$0.isEmpty }
        let hit = BarcodeLookup(
          name: name.trimmingCharacters(in: .whitespaces),
          imageURL: imageURL,
          brand: (product["brands"] as? String)?
            .split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) },
          // OFF's `quantity` is the label's own net size ("500 g", "1,5 l") —
          // the most accurate size any scan path can get, since a human typed
          // it off the physical package.
          size: (product["quantity"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        )
        for cachedKey in keys {
          storeBarcode(cachedKey, hit)
        }
        return hit
      } catch {
        continue
      }
    }
    // Fallback: UPCitemdb free trial (100 lookups/day, no key required).
    // Good UPC/EAN coverage, especially for US products that OFF misses.
    if let hit = await lookupUPCitemdb(barcode: barcode, keys: keys, timeout: timeout) {
      return hit
    }
    return nil
  }

  private func lookupUPCitemdb(
    barcode: String, keys: [String], timeout: TimeInterval
  ) async -> BarcodeLookup? {
    let canon = BarcodeCodec.canonical(barcode)
    guard let url = URL(string: "https://api.upcitemdb.com/prod/trial/lookup?upc=\(canon)")
    else { return nil }
    var request = URLRequest(url: url)
    request.timeoutInterval = min(timeout, 5)
    request.setValue("Cookery/1.0", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse, http.statusCode == 200,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let items = json["items"] as? [[String: Any]],
        let first = items.first,
        let title = (first["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
        !title.isEmpty
      else { return nil }
      let brand = (first["brand"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      let imageURL = (first["images"] as? [String])?.first(where: { !$0.isEmpty })
        ?? (first["image"] as? String)?.nilIfEmpty
      let hit = BarcodeLookup(name: title, imageURL: imageURL, brand: brand)
      for cachedKey in keys {
        storeBarcode(cachedKey, hit)
      }
      return hit
    } catch {
      return nil
    }
  }

  static func normalize(_ raw: String) -> String {
    var value = raw.lowercased().trimmingCharacters(in: .whitespaces)
    let qualifiers = [
      "fresh ", "dried ", "chopped ", "sliced ", "diced ", "minced ",
      "ground ", "cooked ", "frozen ", "canned ", "crushed ", "grated ",
      "shredded ", "peeled ", "organic ", "large ", "small ", "medium ",
    ]
    // Qualifiers stack in any order — "organic fresh spinach" must reach
    // "spinach" even though "organic" sits later in the list than "fresh" —
    // so one pass in list order is not enough; strip until a pass drops
    // nothing.
    var strippedAny = true
    while strippedAny {
      strippedAny = false
      for q in qualifiers where value.hasPrefix(q) {
        value = String(value.dropFirst(q.count))
        strippedAny = true
      }
    }
    return IngredientName.depluralize(value)
  }

  static func identityKey(_ item: PantryItem) -> String {
    let brand = normalize(item.brand ?? "")
    let name = normalize(item.name)
    if brand.isEmpty { return name }
    return brand + "|" + name
  }

  /// Built once. The live scanner calls `ingredientMatches` thousands of times a
  /// second through the density lexicon, and rebuilding this list per call was
  /// the bulk of that cost.
  private static let ingredientGroups: [[String]] = [
    ["oil", "olive oil", "vegetable oil", "sunflower oil", "coconut oil", "canola oil"],
    ["onion", "red onion", "white onion", "yellow onion", "spring onion", "shallot", "scallion"],
    ["tomato", "cherry tomato", "plum tomato", "roma tomato", "tomato puree", "tomato paste"],
    ["bell pepper", "capsicum", "red pepper", "green pepper", "yellow pepper"],
    ["chili", "chilli", "chilli flake", "red chilli", "green chilli", "chili powder"],
    [
      "flour", "plain flour", "all-purpose flour", "self-raising flour", "bread flour",
      "wheat flour",
    ],
    ["butter", "unsalted butter", "salted butter"],
    ["milk", "whole milk", "skimmed milk", "semi-skimmed milk"],
    ["egg", "large egg", "medium egg", "free-range egg"],
    ["garlic", "garlic clove", "garlic powder", "minced garlic"],
    ["ginger", "fresh ginger", "ground ginger", "ginger root"],
    ["lemon", "lemon juice", "lemon zest"],
    ["lime", "lime juice", "lime zest"],
    ["stock", "chicken stock", "beef stock", "vegetable stock", "broth", "chicken broth"],
    ["cream", "heavy cream", "double cream", "single cream", "sour cream"],
    ["cheese", "cheddar", "parmesan", "mozzarella", "feta", "gouda"],
    ["rice", "basmati rice", "white rice", "brown rice", "long grain rice"],
    ["pasta", "spaghetti", "penne", "fettuccine", "linguine", "rigatoni"],
    ["sugar", "white sugar", "caster sugar", "brown sugar", "granulated sugar"],
    ["salt", "sea salt", "kosher salt", "table salt"],
    ["black pepper", "white pepper", "peppercorn"],
    ["vinegar", "white vinegar", "red wine vinegar", "apple cider vinegar", "balsamic vinegar"],
    ["bean", "black bean", "kidney bean", "chickpea", "cannellini bean", "pinto bean"],
    ["mushroom", "button mushroom", "cremini", "portobello", "shiitake"],
  ]

  /// Things nearly every kitchen has, and which therefore say nothing about
  /// whether a recipe is cookable tonight.
  ///
  /// Ranking used to weigh salt exactly as heavily as the lamb shoulder: a
  /// twelve-ingredient braise where the only missing item was the meat scored
  /// 11/12 and sat at the top of "Almost", above a four-ingredient omelette the
  /// user could actually make. Staples are still counted in the *displayed*
  /// "9 of 12" — hiding them would read as wrong — but `essentialScore` is what
  /// decides the order.
  ///
  /// Kept small on purpose. Anything genuinely worth a trip to the shop must
  /// not be on this list, because being wrong here promotes a recipe the user
  /// cannot cook.
  private static let commonStaples: Set<String> = [
    "salt", "sea salt", "kosher salt", "table salt",
    "pepper", "black pepper", "white pepper", "peppercorn", "ground pepper",
    "water", "cold water", "warm water", "boiling water", "ice", "ice water",
    "oil", "olive oil", "vegetable oil", "sunflower oil", "cooking oil", "canola oil",
    "sugar", "white sugar", "granulated sugar", "caster sugar",
    "flour", "plain flour", "all purpose flour", "all-purpose flour",
  ]

  /// Whether a normalized ingredient name is a kitchen staple.
  static func isCommonStaple(_ normalized: String) -> Bool {
    guard !normalized.isEmpty else { return false }
    if commonStaples.contains(normalized) { return true }
    // "freshly ground black pepper" normalizes with its qualifiers intact, so a
    // whole-word containment test catches the long forms the set cannot list.
    return commonStaples.contains { staple in
      staple.contains(" ") ? false : tokensContain(normalized, word: staple)
    }
  }

  private static func tokensContain(_ haystack: String, word: String) -> Bool {
    haystack.split(separator: " ").contains { $0 == Substring(word) }
  }

  /// Coverage counting only the ingredients that decide whether tonight works.
  ///
  /// Returns the same shape as `matchScore` but over non-staple ingredients. A
  /// recipe made entirely of staples has none, and reports its full count so it
  /// is not mistaken for a recipe with nothing in it.
  func essentialScore(for ingredients: [RecipeIngredient], pantry: [String]) -> (
    have: Int, total: Int
  ) {
    let valid = ingredients
      .map { Self.normalize($0.name) }
      .filter { !$0.isEmpty }
    let essential = valid.filter { !Self.isCommonStaple($0) }
    // Salt, pepper and water only. Score it on everything rather than on
    // nothing, or it lands in the same bucket as a recipe with no ingredients.
    let considered = essential.isEmpty ? valid : essential
    guard !pantry.isEmpty, !considered.isEmpty else { return (0, considered.count) }
    let have = considered.count { name in
      pantry.contains { Self.ingredientMatches(pantryItem: $0, recipeItem: name) }
    }
    return (have, considered.count)
  }

  static func ingredientMatches(pantryItem: String, recipeItem: String) -> Bool {
    guard !pantryItem.isEmpty, !recipeItem.isEmpty else { return false }
    if pantryItem == recipeItem { return true }
    if tokensMatch(pantryItem, recipeItem) { return true }
    for group in ingredientGroups {
      let pIn = group.contains { $0 == pantryItem || tokensMatch($0, pantryItem) }
      let rIn = group.contains { $0 == recipeItem || tokensMatch($0, recipeItem) }
      if pIn && rIn { return true }
    }
    return false
  }

  private static func tokensMatch(_ a: String, _ b: String) -> Bool {
    // Plain arrays, not Sets. Ingredient names run one to four words, and
    // this is called from inside ranking loops — hundreds of thousands of
    // times across a render of a long list. Two Set allocations per call
    // was most of that bill; a linear `contains` over three tokens is
    // cheaper than hashing them.
    let ta = a.split(separator: " ")
    let tb = b.split(separator: " ")
    guard !ta.isEmpty, !tb.isEmpty else { return false }
    return ta.allSatisfy(tb.contains) || tb.allSatisfy(ta.contains)
  }

  /// The family a unit belongs to, for deciding whether two amounts add.
  ///
  /// Weight and volume units each keep their own family and convert between
  /// families through grams. Of the rest, only the nouns that name *one whole
  /// thing you buy* share the count family: "items", "cans", "loaves",
  /// "cartons". "3 cans" and "3 items" of the same tuna are the same fact, and
  /// every automated add path in the app writes "items" for all of them.
  ///
  /// A clove is not a bulb and a slice is not a loaf. Those nouns count *parts
  /// of* one stocked thing, and folding them into the count family is how "3
  /// cloves of garlic" — most recipes — emptied a row holding one bulb, which
  /// took it out of `normalizedNames()` and put garlic straight back on the
  /// shared grocery list. So a noun that is neither a measurement nor a known
  /// whole-unit word gets a family of its own: it adds to and subtracts from
  /// its own kind and nothing else, and against a counted row it falls to
  /// `deduction`'s fraction-of-what-remains rule instead.
  ///
  /// Unrecognised words land in that same bucket on purpose. Under-deducting
  /// on a noun we do not know costs the user a stock figure that is a little
  /// high; guessing costs them a pantry row that reads "None left".
  static func unitFamily(_ unit: String?) -> String {
    let u = unit?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
    guard !u.isEmpty else { return countFamily }
    if gramsPerUnit(u, name: "") != nil { return u }
    let singular = singularCountNoun(u)
    return wholeUnitNouns.contains(singular) ? countFamily : singular
  }

  static let countFamily = "items"

  /// Nouns that name one whole thing off a shelf, in the singular. Kept as a
  /// list because the alternative — treating every unknown noun as a whole
  /// unit — is exactly the bug above; this way the unknown case is the safe
  /// one.
  /// `stick` is deliberately absent, and it is the member most likely to be
  /// put back by mistake. A stick of butter is a quarter of the box you buy,
  /// exactly as a clove is part of a bulb — and "1 stick" is the standard US
  /// butter measure, so listing it here empties a butter row on the commonest
  /// recipe line there is.
  static let wholeUnitNouns: Set<String> = [
    "item", "can", "tin", "bottle", "jar", "bag", "box", "pack", "packet",
    "carton", "loaf", "bunch", "head", "container", "tub", "punnet",
    "sachet", "block", "bar", "tray", "roll", "unit", "bulb",
  ]

  /// Singular form of a count noun, so "cloves" and "clove" are one family.
  /// `IngredientName.depluralize` handles the regular cases; the switch covers
  /// the irregulars that actually turn up in recipe measures and unit fields.
  private static func singularCountNoun(_ unit: String) -> String {
    switch unit {
    case "leaves": return "leaf"
    case "halves": return "half"
    case "loaves": return "loaf"
    case "boxes": return "box"
    default: return IngredientName.depluralize(unit)
    }
  }

  /// What one `unit` of `name` weighs, or nil when the unit is a count.
  /// The name matters: a cup of flour and a cup of milk are not the same mass.
  private static func gramsPerUnit(_ unit: String?, name: String) -> Double? {
    let u = unit?.trimmingCharacters(in: .whitespaces) ?? ""
    guard !u.isEmpty else { return nil }
    return IngredientMeasure.toGrams(name: name, measure: "1 \(u)")
  }

  /// `amount` of `unit` expressed in `target`, for the same food. nil when the
  /// two do not describe the same kind of quantity — a count against a weight.
  ///
  /// Both sides convert using the *same* name, so for units in one family the
  /// density cancels exactly rather than nearly and "1/2 cup" off a row stored
  /// in "cups" is 0.5, not 0.4999999.
  static func converted(amount: Double, unit: String?, to target: String?, name: String) -> Double? {
    if unitFamily(unit) == unitFamily(target) { return amount }
    guard let from = gramsPerUnit(unit, name: name), let to = gramsPerUnit(target, name: name),
      to > 0
    else { return nil }
    return amount * from / to
  }

  /// Stored amounts keep two decimals, the same precision the use slider
  /// writes, so a converted deduction does not leave 372.79999999999995 in
  /// a field the pantry row renders.
  static func rounded(_ value: Double) -> Double {
    (value * 100).rounded() / 100
  }

  /// The expiry to keep when stock is topped up.
  ///
  /// The "only moves later" rule applies to an incoming item that knows when it
  /// was bought — a receipt line — and to nothing else. Every add in the app
  /// funnels through `addOrTopUp`, and most of them carry no purchase date at
  /// all: ticking something off the grocery list, a barcode lookup, a shelf
  /// scan. Those arrive with `PantryShelfLife`'s *category guess* for an expiry,
  /// and letting a guess win a `max` against a date the user typed off the pack
  /// silently moves their own use-by later — the one direction that matters for
  /// food safety, since the app then stops warning about food that has actually
  /// turned. So without provenance the old rule stands: fill in a missing
  /// expiry, never overwrite one that is already there.
  static func toppedUpExpiry(
    existing: Date?, incoming: PantryItem, existingWasUserSet: Bool = false
  ) -> Date? {
    // A date the user read off the pack outranks anything this app computes,
    // and the purchase stamp below does not distinguish the two: no producer
    // in the tree pairs `purchasedAt` with an *observed* expiry, because
    // `PantryItem.stocked` always derives one from `PantryShelfLife`. So the
    // branch below is a fresher guess winning over an older guess, which is
    // right, unless the older one was never a guess at all.
    if existingWasUserSet, let existing { return existing }
    guard incoming.purchasedAt != nil else { return existing ?? incoming.expiryDate }
    return extended(existing, with: incoming.expiryDate)
  }

  /// The top-up rule for dates that carry provenance: they only ever move
  /// later, never earlier.
  ///
  /// Both directions happen with receipts. Buying more milk today is fresher
  /// stock and should push the expiry out — the carton already in the fridge
  /// will be gone before the new one turns. But a receipt from last Saturday,
  /// scanned on Tuesday, carries an *older* purchase date, and letting it win
  /// would shorten the expiry of stock the user already has and start nagging
  /// them to eat food that is perfectly fine. So we are conservative in the
  /// direction that matters: possibly a few days optimistic about the oldest
  /// carton, which the user can edit, and never inventing spoilage that would
  /// push them to throw away good food.
  static func extended(_ existing: Date?, with incoming: Date?) -> Date? {
    guard let incoming else { return existing }
    guard let existing else { return incoming }
    return max(existing, incoming)
  }

  private static func withStockBaseline(_ item: PantryItem) -> PantryItem {
    var inserted = item
    if inserted.initialQuantity == nil { inserted.initialQuantity = inserted.quantity }
    return inserted
  }

  // MARK: - Which expiries the user typed themselves

  /// Rows whose best-before the user set by hand in the edit sheet.
  ///
  /// `toppedUpExpiry`'s rule — a guess must never push a typed date later —
  /// needs to know which of the two dates is a guess, and nothing on
  /// `PantryItem` records that. Kept in its own file rather than as a new
  /// stored property because every persisted field on `PantryItem` has to
  /// survive tolerant decoding on installs that predate it; losing this file
  /// costs nothing but the old behaviour.
  private var userSetExpiries: Set<UUID> = []
  private let userSetExpiryKey = "cookery_user_expiry_v1"
  private var userSetExpiriesLoaded = false

  /// Called with the lock held, from `update`.
  private func noteExpiryEdit(from old: PantryItem, to new: PantryItem) {
    guard old.expiryDate != new.expiryDate else { return }
    ensureUserSetExpiriesLoaded()
    // Turning expiry tracking off is not a date the user stands behind, so it
    // clears the mark instead of setting it.
    if new.expiryDate == nil || Self.isShelfLifeGuess(new.expiryDate, for: new.name) {
      guard userSetExpiries.remove(new.id) != nil else { return }
    } else {
      userSetExpiries.insert(new.id)
    }
    persistUserSetExpiries()
  }

  /// True when a date is the one this app's own shelf-life table would guess
  /// for that food today.
  ///
  /// "The expiry changed inside `update()`" is not the same question as "the
  /// user chose this date", and the edit sheet's **Track expiry** toggle is
  /// the gap between them: switching it on writes
  /// `PantryShelfLife.defaultExpiry(for:)` into the field, so saving the sheet
  /// marks a row user-set on the strength of a guess the user never read off
  /// a pack. That row then refuses a receipt's better-informed date forever —
  /// the false-spoilage direction, which is the one that makes people throw
  /// away good food.
  ///
  /// Same *day* rather than equal, because the toggle computes the guess at
  /// tap time and the save lands seconds later. A user who deliberately picks
  /// the exact day the table would have guessed loses the protection; that is
  /// the harmless half of the trade, since the worst it costs them is a date
  /// a receipt moved and they can edit back.
  static func isShelfLifeGuess(_ expiry: Date?, for name: String, now: Date = .now) -> Bool {
    guard let expiry, let guess = PantryShelfLife.defaultExpiry(for: name, from: now)
    else { return false }
    return Calendar.current.isDate(expiry, inSameDayAs: guess)
  }

  private func ensureUserSetExpiriesLoaded() {
    guard !userSetExpiriesLoaded else { return }
    userSetExpiriesLoaded = true
    guard let data = FileStore.read(key: userSetExpiryKey),
      let disk = try? JSONDecoder().decode([UUID].self, from: data)
    else { return }
    userSetExpiries.formUnion(disk)
  }

  private func persistUserSetExpiries() {
    guard let data = try? JSONEncoder().encode(Array(userSetExpiries)) else { return }
    let key = userSetExpiryKey
    FileStore.writeAsync(data, key: key)
  }

  private func _load() -> [PantryItem] {
    guard let data = FileStore.read(key: key) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode([PantryItem].self, from: data)) ?? []
  }

  private func _save(_ items: [PantryItem]) {
    // Collect expired tombstones on the way out so the file cannot grow
    // without bound. Same grace period the merge uses, for the same reason.
    let now = Date.now
    let kept = items.filter { item in
      guard let deletedAt = item.deletedAt else { return true }
      return now.timeIntervalSince(deletedAt) <= HouseholdMerge.tombstoneGrace
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(kept) {
      FileStore.write(data, key: key)
    }
  }
}
