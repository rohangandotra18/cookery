import Foundation

/// Builds and persists the shopping list.
///
/// The list is *derived*: planned meals' ingredients, minus whatever the
/// pantry already covers, merged across meals. Manual lines the user typed
/// are kept alongside and survive every recompute, as does the checked state
/// of derived lines (matched by normalized name, since derived rows get fresh
/// identifiers each time).
///
/// Since household sharing landed the file also holds **tombstones**: deleted
/// rows kept around long enough for the deletion to reach the other phones.
/// `load()` never returns them, so callers see exactly what they saw before.
///
/// Not every deletion is the household's business, though, and that asymmetry
/// runs through the recompute. "The plan stopped asking for this" and "the
/// cupboard already holds it" are true on every phone, because the plan and
/// the pantry both sync; "someone here is allergic to the only dish that wants
/// it" is true on one, because the household profile does not; "the recipes
/// would not load" is not true of anything. `FallOut` is where the four are
/// told apart, and `shareableRaw()` is what keeps the last local one from
/// reaching anyone else.
@MainActor
final class GroceryListStore {
  static let shared = GroceryListStore()

  private let key = "grocery_list_v1"

  private init() {}

  // MARK: - Persistence

  /// The list as the user sees it: tombstones filtered out.
  func load() -> [GroceryLine] {
    HouseholdMerge.alive(loadRaw())
  }

  /// What this phone is entitled to tell the household: everything on disk
  /// except deletions that are only true here.
  ///
  /// Exactly one kind of deletion is now in that category. Allergies and diets
  /// never leave the device that entered them, so a row buried because the one
  /// dish wanting it is a dish somebody here reacts to is not a fact anyone
  /// else has to obey — pushing it as an ordinary delete takes the line off
  /// the list of the person standing in the shop, who has no such allergy,
  /// re-derives it, re-stamps it, and hands it back for this phone to delete
  /// again. See `GroceryLine.localOnly`.
  func shareableRaw() -> [GroceryLine] {
    loadRaw().filter { !$0.isLocalDeletion }
  }

  /// Everything on disk, tombstones included. Only sync and the store's own
  /// mutations need this.
  func loadRaw() -> [GroceryLine] {
    guard let data = FileStore.read(key: key),
      let lines = try? JSONDecoder().decode([GroceryLine].self, from: data)
    else { return [] }
    return lines
  }

  /// Writes `lines`, carrying forward any tombstone on disk that `lines` does
  /// not mention. Callers hand us the visible list; forgetting a tombstone
  /// here would let the other phones re-add the row on their next push.
  ///
  /// Note what this does *not* do: an **alive** row on disk that `lines` omits
  /// is discarded, not tombstoned. That is only safe because the omission is
  /// deliberate and the caller has already written the tombstone itself — see
  /// the `dropped` rows in `commit(_:)`. Handing this a bare visible list that
  /// silently lost a row would tell the household nothing, and the household
  /// would hand the row straight back.
  func save(_ lines: [GroceryLine]) {
    let present = Set(lines.map(\.id))
    let carried = HouseholdMerge.tombstones(loadRaw()).filter { !present.contains($0.id) }
    write(lines + carried)
  }

  private func write(_ lines: [GroceryLine]) {
    // Collect expired tombstones on the way out so the file cannot grow
    // without bound. Same grace period the merge uses, for the same reason.
    let now = Date.now
    let kept = lines.filter { line in
      guard let deletedAt = line.deletedAt else { return true }
      return now.timeIntervalSince(deletedAt) <= HouseholdMerge.tombstoneGrace
    }
    if let data = try? JSONEncoder().encode(kept) {
      FileStore.write(data, key: key)
    }
  }

  func clear() {
    FileStore.clear(key: key)
  }

  // MARK: - Mutation

  func setChecked(_ checked: Bool, id: UUID) {
    var lines = loadRaw()
    guard let idx = lines.firstIndex(where: { $0.id == id && $0.deletedAt == nil }) else { return }
    lines[idx].checked = checked
    // Ticking is an edit, not a creation: an authorless row stays authorless.
    lines[idx] = HouseholdMerge.stamped(lines[idx], author: nil)
    write(lines)
  }

  func addManual(name: String, measure: String? = nil) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    var lines = loadRaw()
    let key = PantryStore.normalize(trimmed)
    // Typing something already on the list just un-checks it rather than
    // creating a duplicate row. A tombstone with the same key is revived
    // rather than shadowed: the user is plainly asking for the row back, and
    // reusing the id keeps the other phones from ending up with two.
    if let idx = lines.firstIndex(where: { $0.matchKey == key }) {
      // A tombstoned *derived* row carries the measure and attribution of the
      // plan that buried it — "2 cups, for Chicken Curry" about a meal that is
      // gone. The revived row is manual, and manual rows are exempt from the
      // recompute, so nothing would ever correct those fields: shed them here.
      // A row that is alive, or was manual already, keeps what it has — its
      // fields are the user's or still true.
      if lines[idx].deletedAt != nil, !lines[idx].isManual {
        lines[idx].measure = measure
        lines[idx].fromRecipes = []
      }
      lines[idx].checked = false
      lines[idx].deletedAt = nil
      lines[idx].droppedByRecompute = false
      lines[idx].localOnly = false
      lines[idx].isManual = true
      if lines[idx].addedBy == nil { lines[idx].addedBy = HouseholdIdentity.currentMemberID }
      lines[idx] = HouseholdMerge.stamped(lines[idx])
      write(lines)
      return
    }
    let line = GroceryLine(
      name: trimmed, measure: measure, isManual: true,
      addedBy: HouseholdIdentity.currentMemberID)
    lines.append(HouseholdMerge.stamped(line))
    write(lines)
  }

  /// Deletes by tombstone rather than by removing the row. A hard delete is
  /// invisible to the rest of the household, so the next phone to push simply
  /// puts the row back — forever.
  func remove(id: UUID) {
    var lines = loadRaw()
    guard let idx = lines.firstIndex(where: { $0.id == id }) else { return }
    lines[idx] = HouseholdMerge.tombstone(lines[idx])
    write(lines)
  }

  func removeChecked() {
    var lines = loadRaw()
    for i in lines.indices where lines[i].checked && lines[i].deletedAt == nil {
      lines[i] = HouseholdMerge.tombstone(lines[i])
    }
    write(lines)
  }

  // MARK: - Sharing

  /// Folds a household snapshot into the local list. Returns the visible list
  /// after the merge so the caller can refresh its UI in one step.
  @discardableResult
  func applyRemote(_ remote: [GroceryLine], now: Date = .now) -> [GroceryLine] {
    let merged = HouseholdMerge.merge(local: loadRaw(), remote: remote, now: now)
    write(merged)
    return HouseholdMerge.alive(merged)
  }

  // MARK: - Derivation

  /// Names that were ticked off, for carrying checked state across a
  /// recompute. Derived rows are rebuilt from the plan each time, so the
  /// normalized name is the only identity that survives.
  nonisolated static func checkedKeys(_ lines: [GroceryLine]) -> Set<String> {
    Set(lines.filter { $0.checked && $0.deletedAt == nil }.map(\.matchKey))
  }

  /// How long a deleted derived line stays deleted through a recompute.
  ///
  /// Not the full tombstone grace: the shopping list is *derived*, so a line
  /// swiped away today should stay away for this shop, but next week's plan
  /// asking for milk again must be allowed to put milk back. Thirty days of
  /// suppression would look like the recompute was broken.
  nonisolated static let derivedDeleteWindow: TimeInterval = 12 * 60 * 60

  /// Names a recompute must not re-derive yet, because somebody deleted them
  /// by hand a moment ago and re-deriving would undo their swipe — on their
  /// phone and on everyone else's.
  ///
  /// Only *user* deletions suppress. A tombstone the recompute itself wrote
  /// (`GroceryLine.droppedByRecompute`) says nothing about what the user
  /// wants; treating it as a swipe would mean putting a meal back on the plan
  /// failed to put its ingredients back on the list for the next twelve hours.
  ///
  /// Pure and static, so the rule is testable without a plan, a pantry or a
  /// network — which is the half of the recompute that actually decides what
  /// the user sees.
  nonisolated static func suppressedKeys(_ rows: [GroceryLine], now: Date = .now) -> Set<String> {
    Set(
      HouseholdMerge.tombstones(rows)
        .filter { !$0.droppedByRecompute }
        .filter { now.timeIntervalSince($0.deletedAt ?? .distantPast) <= derivedDeleteWindow }
        .map(\.matchKey)
    )
  }

  /// One ingredient the plan asks for, before it has been given an identity.
  /// Kept separate from `GroceryLine` on purpose: identity, stamps and checked
  /// state all depend on the stored list, which must not be read until the
  /// network work is over — see `refresh()`.
  private struct DerivedIngredient {
    var key: String
    var name: String
    var measure: String?
    var fromRecipes: [String]
  }

  /// One recompute's reading of the plan — and, just as important, what it
  /// failed to read.
  ///
  /// A bare `[DerivedIngredient]` is the same value for four situations that
  /// mean opposite things: the plan genuinely asks for nothing; the pantry
  /// covers everything it asks for; the only dish that wanted it is one
  /// somebody here is allergic to; and the recipes would not load. The first
  /// is a household-wide fact that must delete rows on every phone. The second
  /// and third are true only here — neither the pantry nor the household
  /// profile is shared. The fourth is not a fact at all. `commit` cannot tell
  /// them apart from the ingredients alone, and the consequence of guessing
  /// wrong is a household's shopping list deleted mid-shop by one phone with
  /// no signal. So the derivation says which it is.
  private struct Derivation {
    /// What the plan asks for and the pantry does not already cover.
    var ingredients: [DerivedIngredient] = []
    /// Normalized names the plan *does* ask for, left out because this
    /// phone's pantry holds them. Local, and never a household deletion.
    var pantryCovered: Set<String> = []
    /// Normalized names the plan asks for only through a dish somebody in
    /// *this* house reacts to. Local for the same reason the pantry is: the
    /// household profile is not in `HouseholdSnapshot`, so the other phone's
    /// allergies may be different or absent.
    var allergenBlocked: Set<String> = []
    /// False as soon as one planned meal's recipe could not be fetched. A
    /// derivation with a hole in it is in no position to say what the plan
    /// stopped asking for.
    var readWholePlan = true
    /// The plan exactly as it stood before the fetches, so `commit` can tell
    /// whether a household sync landed in one of the suspension points and
    /// left it deriving from a plan that is no longer current.
    var plan: [PlannedMeal] = []
    /// The pantry as this derivation read it, kept for the same reason as
    /// `plan`: `pantryCovered` was decided against this snapshot, and a sync
    /// landing in the awaits writes the merged pantry alongside the merged
    /// grocery rows — so `commit` must not author a `coveredByPantry` delete
    /// from shelves that have since moved.
    var pantryNames: [String] = []
  }

  /// Where the recompute gets a planned meal's ingredients from.
  ///
  /// Injectable, with the real thing as the default, for two reasons that both
  /// matter: the derivation is the half of this file that decides what the
  /// user actually sees, and it was previously reachable only through the
  /// network — so nothing about it could be tested. It is also the only way to
  /// hold a recompute open at a suspension point and prove that an edit
  /// landing there survives.
  typealias RecipeSource = @MainActor (String) async -> RecipeDetail?

  static let networkRecipes: RecipeSource = { id in
    try? await RecipeService.shared.detail(id: id)
  }

  /// Recomputes derived lines from the current plan and pantry, preserving
  /// manual lines and checked state. Returns the merged list, aisle-sorted.
  ///
  /// `allergens` is injectable for the same reason `recipes` is — the screen it
  /// drives is a safety claim and has to be testable without reaching into a
  /// shared singleton — and defaults to this device's own profile.
  @discardableResult
  func refresh(
    recipes: RecipeSource = GroceryListStore.networkRecipes,
    allergens: Set<Allergen>? = nil
  ) async -> [GroceryLine] {
    // One read of the plan, kept whole: `commit` compares it with the plan on
    // disk afterwards to find out whether a sync landed in the awaits below.
    let plan = MealPlanStore.shared.loadRaw()
    let meals = MealPlanStore.sort(HouseholdMerge.alive(plan))
    let pantry = PantryStore.shared.normalizedNames()
    // Deliberately the *local* profile: `HouseholdSnapshot` carries groceries,
    // meals and the roster, so who is allergic to what is not part of the
    // phone. The screening below is therefore per-device, which is why what it
    // buries is a local deletion and not the household's.
    let allergens = allergens ?? HouseholdProfile.shared.allAllergens

    // Phase 1 — derive, from the plan and the pantry only.
    //
    // This half deliberately reads *nothing* from the stored list. Every
    // `await` below is a suspension point on the main actor, and the two
    // things most likely to run in one of those gaps are a household sync
    // (`applyRemote`) and a tap on a row (`setChecked`) — precisely the two
    // writes a snapshot taken before the awaits and written after them would
    // silently revert. A ticked box that un-ticks itself has no other cause.
    var derived: [String: DerivedIngredient] = [:]
    var order: [String] = []
    var pantryCovered: Set<String> = []
    var allergenBlocked: Set<String> = []
    var readWholePlan = true

    for meal in meals {
      guard let detail = await recipes(meal.recipeID) else {
        // This meal's recipe would not load — a cold launch with no signal, a
        // 500 from the recipe host, one id that 404s. `RecipeService`'s cache
        // is in-memory only and `PlannedMeal` persists no ingredients, so
        // there is no local copy to fall back to and the meal contributes
        // nothing to the derivation. Skipping it silently is fine; letting
        // `commit` read the resulting gap as "the plan no longer asks for
        // these" is not, so record that the plan was not fully read.
        readWholePlan = false
        continue
      }
      // A dish nobody in the house can eat is not shopped for.
      //
      // The pickers already screen what *this* phone plans, but a meal reaches
      // the plan by other routes too: merged in from another phone by
      // `HouseholdShareStore.apply`, or planned before the allergy was entered
      // in Settings. Without this, Settings' promise that an allergen dish is
      // kept off the list was simply untrue for both of those. Screening is
      // `DietaryScreen`'s, not a second copy — its matching is word-boundary
      // aware because "butternut squash" is not butter and "eggplant" is not
      // egg, and a second implementation would get that wrong on its own
      // schedule.
      if DietaryScreen.isBlocked(detail, allergens: allergens) {
        // Rows already on the list that came from this dish have to be told
        // apart from rows the plan stopped asking for — see `FallOut`.
        for ingredient in detail.ingredients {
          let key = PantryStore.normalize(
            ingredient.name.trimmingCharacters(in: .whitespacesAndNewlines))
          if !key.isEmpty { allergenBlocked.insert(key) }
        }
        continue
      }
      // Scale to the plan, off the recipe's own yield. The four here was a
      // constant, so a recipe that serves two was shopped for as though it
      // served four and the list was short by half.
      let scale = Double(meal.servings) / detail.baseServings

      for ingredient in detail.ingredients {
        let name = ingredient.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { continue }
        let key = PantryStore.normalize(name)
        guard !key.isEmpty else { continue }

        // Already in the pantry? Then it isn't shopping. Uses the same matcher
        // Cook uses to decide whether an ingredient is covered.
        let covered = pantry.contains {
          PantryStore.ingredientMatches(pantryItem: $0, recipeItem: key)
        }
        // Noted rather than merely skipped: the plan *does* ask for this, and
        // only this phone's cupboard says otherwise.
        if covered {
          pantryCovered.insert(key)
          continue
        }

        // The whole `ScaledMeasure`, not just its display: a corpus row that
        // writes the count into the name — "2 eggs" with an empty measure —
        // has an empty display, and taking only that shopped for the amount
        // the recipe was written for however many people were eating.
        let scaled = IngredientMeasure.scaledMeasure(
          name: ingredient.name, measure: ingredient.measure, by: scale)
        let amount = scaled.display
        let shownName = scaled.name.isEmpty ? name : scaled.name
        if var line = derived[key] {
          line.measure = Self.combine(line.measure, amount)
          if !line.fromRecipes.contains(meal.recipeName) {
            line.fromRecipes.append(meal.recipeName)
          }
          derived[key] = line
        } else {
          derived[key] = DerivedIngredient(
            key: key, name: shownName.lowercased(),
            measure: amount.isEmpty ? nil : amount, fromRecipes: [meal.recipeName])
          order.append(key)
        }
      }
    }

    // Phase 2 — read, merge, write, with no suspension point in between, so
    // the whole read-modify-write is atomic against the rest of the actor.
    return commit(
      Derivation(
        ingredients: order.compactMap { derived[$0] },
        pantryCovered: pantryCovered,
        allergenBlocked: allergenBlocked,
        readWholePlan: readWholePlan,
        plan: plan,
        pantryNames: pantry))
  }

  /// What a live row's absence from the derivation actually means, and so what
  /// this device is entitled to say about it.
  ///
  /// The four used to be one code path, which is how a phone with no signal
  /// came to delete a household's shopping list: `commit` saw an empty
  /// derivation and read it as the plan asking for nothing.
  private enum FallOut {
    /// The plan stopped asking for it. True for everyone — tombstone it and
    /// push the tombstone, or the household's copy comes straight back.
    case leftThePlan
    /// The plan still asks for it; the pantry covers it. True for everyone
    /// now that the pantry is shared — tombstone it and push the tombstone,
    /// exactly like `leftThePlan`. Kept as its own case because `fallOut`
    /// answers it *before* the guards below and the other two after, which is
    /// load-bearing and would be lost by folding the two together.
    case coveredByPantry
    /// The only dish asking for it is one somebody in this house reacts to.
    /// The profile does not sync, so this is local too: pushing it as an
    /// ordinary delete would strip the ingredient from a household whose other
    /// members may have no such allergy, and they would re-derive it anyway.
    case blockedByAllergen
    /// This recompute cannot account for the row: a recipe would not load, or
    /// the plan moved while we were fetching. Says nothing, so do nothing.
    case unaccountedFor
  }

  /// Folds freshly derived ingredients into the stored list. Synchronous, and
  /// that is the point: see phase 2 of `refresh()`.
  private func commit(_ derivation: Derivation, now: Date = .now) -> [GroceryLine] {
    let derived = derivation.ingredients
    let stored = loadRaw()
    let existing = HouseholdMerge.alive(stored)
    let checkedKeys = Self.checkedKeys(existing)
    let manual = existing.filter(\.isManual)
    let manualKeys = Set(manual.map(\.matchKey))
    let suppressed = Self.suppressedKeys(stored, now: now)

    // Identity of the rows already on the list, so a recompute reuses the same
    // row rather than minting a new id every time. Stable ids matter now that
    // the list syncs: a fresh id per refresh would look like a brand new row
    // to every other phone in the household, several times a day. Tombstones
    // are consulted after live rows for the same reason — an ingredient the
    // plan asks for again should come back as itself, not as a second item.
    var previous: [String: GroceryLine] = [:]
    for row in existing where previous[row.matchKey] == nil { previous[row.matchKey] = row }
    for row in HouseholdMerge.tombstones(stored) where previous[row.matchKey] == nil {
      previous[row.matchKey] = row
    }

    // Manual lines win over a derived line of the same name, so a user note
    // ("2 bags of rice") is not overwritten by the computed amount.
    let derivedLines =
      derived
      .filter { !suppressed.contains($0.key) && !manualKeys.contains($0.key) }
      .map { item -> GroceryLine in
        let carried = previous[item.key]
        return GroceryLine(
          id: carried?.id ?? UUID(),
          name: item.name,
          measure: item.measure,
          checked: checkedKeys.contains(item.key),
          isManual: false,
          fromRecipes: item.fromRecipes,
          stamp: carried?.stamp,
          addedBy: carried?.addedBy ?? HouseholdIdentity.currentMemberID
        )
      }
      // Only re-stamp a derived row whose content actually moved. Stamping
      // every row on every refresh would make this device the last writer for
      // the whole list each time it opened the tab, and quietly overwrite
      // edits made on the other phones.
      .map { line -> GroceryLine in
        guard let carried = previous[line.matchKey] else { return HouseholdMerge.stamped(line, at: now) }
        return line == carried ? line : HouseholdMerge.stamped(line, at: now)
      }

    // A row that fell out of the derivation may have been *deleted*, and then
    // has to be written down as one. Simply omitting it leaves the household
    // record holding the only surviving copy, and the very next push merges it
    // straight back in: the row reappears after every refresh, on every phone,
    // and no amount of recomputing can ever remove it. That is the exact
    // failure tombstones exist to prevent, and the derived path is not exempt.
    //
    // But "fell out of the derivation" is not by itself a deletion, and that
    // is the distinction the four cases of `FallOut` draw. `leftThePlan` and
    // `coveredByPantry` author something the rest of the household has to
    // obey; `blockedByAllergen` does not, because the profile behind it stays
    // on this phone.
    //
    // The plan and pantry are re-read once here rather than per row: `commit`
    // has no suspension point, so nothing can change them inside the loop.
    // Compared as sets because only the contents matter — a reordering is not
    // a household edit.
    let planIsCurrent = MealPlanStore.shared.loadRaw() == derivation.plan
    let pantryIsCurrent =
      Set(PantryStore.shared.normalizedNames()) == Set(derivation.pantryNames)
    let accounted = Set((derivedLines + manual).map(\.id))
    var carried: [GroceryLine] = []
    var dropped: [GroceryLine] = []
    for row in existing where !accounted.contains(row.id) {
      switch fallOut(
        of: row, derivation: derivation,
        planIsCurrent: planIsCurrent, pantryIsCurrent: pantryIsCurrent)
      {
      case .leftThePlan, .coveredByPantry:
        // Both are household facts: the plan and the pantry each reach every
        // phone, and they travel in the same snapshot, so a tombstone arrives
        // alongside the very rows that justify it.
        dropped.append(recomputeTombstone(row, at: now, localOnly: false))
      case .blockedByAllergen:
        dropped.append(recomputeTombstone(row, at: now, localOnly: true))
      case .unaccountedFor:
        // Left exactly as it is: not deleted, not even re-stamped. Re-stamping
        // would make this device the last writer for a row it knows nothing
        // about, and overwrite whatever the phone that does know wrote.
        carried.append(row)
      }
    }

    let sorted = Self.sortByAisle(derivedLines + manual + carried)
    save(sorted + dropped)
    return sorted
  }

  /// Why `row` is not in the derivation. See `FallOut`.
  private func fallOut(
    of row: GroceryLine, derivation: Derivation, planIsCurrent: Bool, pantryIsCurrent: Bool
  ) -> FallOut {
    // The plan asks for it and the cupboard already holds it. A household fact
    // since the pantry started syncing: everyone shops from the same shelves —
    // provided they are the shelves this derivation actually looked at. The
    // pantry snapshot was taken before the awaits, and a sync landing in one
    // of them can zero the very row that made this "covered": another phone
    // cooked, its pantry ran out, and its freshly derived line arrived in the
    // same merge. Authoring the delete from the old shelves would strip that
    // line from the whole household, so when the pantry moved the row is
    // deferred instead; the next recompute reads the merged pantry and does
    // whatever deleting is still warranted.
    if derivation.pantryCovered.contains(row.matchKey) {
      return pantryIsCurrent ? .coveredByPantry : .unaccountedFor
    }
    // A recipe that would not load leaves a hole exactly the shape of a meal
    // that left the plan. Refuse to tell them apart rather than guess: the
    // deletion this recompute may be owed keeps until one reads the plan
    // cleanly, and a deferred delete is repairable where a wrong one is not.
    guard derivation.readWholePlan else { return .unaccountedFor }
    // A household sync writes the merged plan and the merged grocery rows
    // together, and lands whole inside one of `refresh`'s suspension points.
    // Rows that arrived with a plan this derivation never saw cannot be
    // judged against it; the next recompute sees both and does the deleting.
    guard planIsCurrent else { return .unaccountedFor }
    // Both of the above come FIRST, and that ordering is the whole point.
    //
    // `allergenBlocked` is filled from the dishes this derivation managed to
    // read, so on an incomplete read it is a statement about some of the plan,
    // not all of it. An ingredient two dishes want — one blocked, one whose
    // recipe never loaded — would otherwise be buried on the strength of the
    // half we saw, and disappear from the list mid-shop while a dish that is
    // still on the plan still needs it. Answering `.unaccountedFor` while the
    // read is partial costs one cycle; the next clean recompute buries it.
    //
    // (`coveredByPantry` sits above the guards on purpose: the pantry is read
    // whole, so it is never the half-answer this is. It can be *stale*, though
    // — the snapshot predates the awaits — which is what its own
    // `pantryIsCurrent` check above answers.)
    if derivation.allergenBlocked.contains(row.matchKey) { return .blockedByAllergen }
    return .leftThePlan
  }

  private func recomputeTombstone(
    _ row: GroceryLine, at now: Date, localOnly: Bool
  ) -> GroceryLine {
    var stone = HouseholdMerge.tombstone(row, at: now)
    // Not a swipe: the next recompute must be free to derive it again.
    stone.droppedByRecompute = true
    stone.localOnly = localOnly
    return stone
  }

  /// Adds two measures when they share a unit, otherwise lists both.
  /// "2 cups" + "1 cup" -> "3 cups"; "2 cups" + "a pinch" -> "2 cups + a pinch".
  ///
  /// Units are compared depluralized, because recipes mix "1 cup" and "2 cups"
  /// freely and a shopping list that says "2 cups + 1 cup" helps nobody.
  static func combine(_ lhs: String?, _ rhs: String) -> String? {
    let left = (lhs ?? "").trimmingCharacters(in: .whitespaces)
    let right = rhs.trimmingCharacters(in: .whitespaces)
    if left.isEmpty { return right.isEmpty ? nil : right }
    if right.isEmpty { return left }

    let a = IngredientMeasure.parse(left)
    let b = IngredientMeasure.parse(right)
    if let av = a.amount, let bv = b.amount {
      let aUnit = (a.unit ?? "").lowercased()
      let bUnit = (b.unit ?? "").lowercased()
      if IngredientName.depluralize(aUnit) == IngredientName.depluralize(bUnit) {
        let total = av + bv
        // Pretty fractions, because the two measures being added came from
        // the same renderer: "½ cup" + "½ cup" reading back as "1 cup" and
        // "⅓ cup" + "⅓ cup" as "0.7 cup" is one shopping list in two hands.
        let shown = NumberText.pretty(total)
        guard !aUnit.isEmpty || !bUnit.isEmpty else { return shown }
        return "\(shown) \(displayUnit(aUnit, bUnit, total: total))"
      }
    }
    return "\(left) + \(right)"
  }

  /// Picks the spelling that agrees with the summed amount, preferring a
  /// plural the caller actually wrote rather than inventing one — so "oz"
  /// never becomes "ozs".
  private static func displayUnit(_ a: String, _ b: String, total: Double) -> String {
    let singular = IngredientName.depluralize(a.isEmpty ? b : a)
    let candidates = [a, b].filter { !$0.isEmpty }
    if total == 1 { return singular }
    if let plural = candidates.first(where: { $0 != IngredientName.depluralize($0) }) {
      return plural
    }
    return singular
  }

  /// Aisle walk order, then alphabetical inside each aisle. Checked items sink
  /// to the bottom of their aisle so the remaining shop stays readable.
  static func sortByAisle(_ lines: [GroceryLine]) -> [GroceryLine] {
    let order = Dictionary(
      uniqueKeysWithValues: GroceryAisle.allCases.enumerated().map { ($0.element, $0.offset) })
    return lines.sorted { a, b in
      if a.checked != b.checked { return !a.checked }
      let ai = order[a.aisle] ?? Int.max
      let bi = order[b.aisle] ?? Int.max
      if ai != bi { return ai < bi }
      return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
  }

  /// Lines grouped into aisle sections for display, empty aisles omitted.
  static func grouped(_ lines: [GroceryLine]) -> [(aisle: GroceryAisle, lines: [GroceryLine])] {
    let buckets = Dictionary(grouping: sortByAisle(lines)) { $0.aisle }
    return GroceryAisle.allCases.compactMap { aisle in
      guard let rows = buckets[aisle], !rows.isEmpty else { return nil }
      return (aisle, rows)
    }
  }
}
