import Foundation
import Observation

@MainActor
@Observable
final class PantryModel {
  var items: [PantryItem] = []

  /// The household's favourites, held here rather than read per row.
  /// `grouped` re-renders every item whenever anything changes, and hitting
  /// the file once per row per redraw is a great deal of disk for a star.
  var favourites: [Favourite] = []

  var grouped: [(aisle: GroceryAisle, items: [PantryItem])] {
    let groups = Dictionary(grouping: items) { GroceryAisle.from(icon: $0.categoryIcon) ?? GroceryAisle.classify($0.name) }
    return GroceryAisle.allCases.compactMap { aisle in
      guard let rows = groups[aisle], !rows.isEmpty else { return nil }
      return (aisle, rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
    }
  }

  /// Derived from `items`, not read back from the store: the home screen's
  /// body evaluates these on every redraw, and going through the store meant
  /// four full disk loads per render — and strips that could disagree with the
  /// row list below whenever disk and the in-memory snapshot diverged.
  var expiring: [PantryItem] {
    items.filter {
      switch $0.expiryStatus {
      case .warning, .critical, .expired: true
      default: false
      }
    }.sorted { ($0.expiryDate ?? .distantFuture) < ($1.expiryDate ?? .distantFuture) }
  }

  var lowStock: [PantryItem] { items.filter(\.isLowStock) }

  func reload() {
    items = PantryStore.shared.loadAll()
    favourites = FavouriteStore.shared.load()
    // Photos are resolved by name rather than written onto the row: the answer
    // is the same on every phone in the household, so caching it per-device
    // costs nothing and keeps a derived field out of the synced snapshot.
    ProductImageStore.shared.warm(items.map(\.name))
  }

  // MARK: - Favourites

  /// Whether *this* phone's user has favourited the item.
  ///
  /// Scoped to one person on purpose: the star means "mine". Lighting it up
  /// for somebody else's favourite would make un-starring it look like the
  /// obvious thing to do, and it would take away a row they still want.
  func isMyFavourite(_ item: PantryItem) -> Bool {
    let key = Favourite.key(for: item)
    let me = HouseholdIdentity.currentMemberID
    return favourites.contains { $0.itemKey == key && $0.addedBy == me }
  }

  /// Names of anyone *else* who has favourited this, for the row caption.
  /// Empty when sharing is off or nobody else has — `attribution(for:)`
  /// already returns nil for you and for a solo household.
  func otherFavouriteNames(_ item: PantryItem) -> [String] {
    let key = Favourite.key(for: item)
    let me = HouseholdIdentity.currentMemberID
    let share = HouseholdShareStore.shared
    return
      favourites
      .filter { $0.itemKey == key && $0.addedBy != me }
      .compactMap { share.attribution(for: $0.addedBy) }
      .sorted()
  }

  func toggleFavourite(_ item: PantryItem) {
    FavouriteStore.shared.toggle(item)
    favourites = FavouriteStore.shared.load()
  }

  @discardableResult
  func add(_ item: PantryItem) -> PantryStore.AddOutcome {
    let outcome = PantryStore.shared.addOrTopUp(item)
    reload()
    return outcome
  }

  /// Adds every item and hands back what the store made of each, in order.
  ///
  /// The outcomes used to be dropped on the floor here, and one of them is not
  /// decoration: `.unmergeableUnit` is the store saying "the shop happened but
  /// the amount did not move" — a count of flour onto a row typed in grams.
  /// Only the caller has a screen to say that on, so it has to get back out.
  @discardableResult
  func addAll(_ items: [PantryItem]) -> [PantryStore.AddOutcome] {
    // One batched store call: a receipt's worth of items lands as a single
    // read-merge-write instead of one full cycle per item.
    let outcomes = PantryStore.shared.addOrTopUpAll(items)
    reload()
    return outcomes
  }

  func update(_ item: PantryItem) {
    PantryStore.shared.update(item)
    reload()
  }

  func remove(id: UUID) {
    PantryStore.shared.remove(id: id)
    reload()
  }

  /// Puts a just-removed item back, fields intact. See `PantryStore.restore`.
  func restore(_ item: PantryItem) {
    PantryStore.shared.restore(item)
    reload()
  }

  // MARK: - Cooking

  /// One cook of one dish.
  ///
  /// The pantry is drawn down once per ticket however many screens offer the
  /// button. `RecipeDetailView` and `GuidedCookView` each have an "I cooked
  /// this", and the guided cook is only ever pushed from the recipe screen —
  /// so finishing a cook, tapping the button, going back and tapping the other
  /// one is an ordinary journey, and it used to deduct twice. View-local
  /// `@State` cannot see across that boundary; this can.
  struct CookTicket: Hashable, Sendable {
    var recipeID: String
    /// Distinguishes a genuine second cook from a second tap. "Cook it again"
    /// mints a new one, which re-arms both buttons.
    var session: UUID
  }

  /// Cooks already applied this run. Deliberately not persisted: the question
  /// it answers is "has this button already been pressed for this cook",
  /// which stops mattering when the app does.
  private(set) var appliedCooks: Set<CookTicket> = []

  func hasCooked(_ ticket: CookTicket) -> Bool { appliedCooks.contains(ticket) }

  /// The servings a cook screen opens at: what the plan shopped for when it
  /// came from one, the household size otherwise, clamped to the stepper's
  /// range. A meal set to "Serves 6" on the Plan tab used to open a brief
  /// scaled for the household size, so the list shopped for six and the coach
  /// cooked for two.
  ///
  /// The ceiling is the Plan tab's 24, not the old 12: the plan shops for up
  /// to 24, and a lower clamp here silently cooked — and deducted — half of
  /// what was bought.
  static func cookServings(planned: Int?, householdSize: Int) -> Int {
    min(24, max(1, planned ?? householdSize))
  }

  /// What an "I cooked this" button reads and whether it is spent.
  ///
  /// Both cook screens draw one — `RecipeDetailView` and the `GuidedCookView`
  /// it pushes — and the double deduction was reachable precisely because each
  /// screen answered "already cooked?" from its own `@State`. The answer lives
  /// here instead, off the one ticket the two screens share, so they cannot
  /// disagree; the views only choose a tint. Rendering is untestable without a
  /// UI test, but this is the part that was wrong.
  struct CookButton: Equatable, Sendable {
    var ticket: CookTicket
    var isDone: Bool
    var title: String { isDone ? "Drawn down from pantry" : "I cooked this" }
  }

  func cookButton(recipeID: String, session: UUID) -> CookButton {
    let ticket = CookTicket(recipeID: recipeID, session: session)
    return CookButton(ticket: ticket, isDone: hasCooked(ticket))
  }

  /// Draws the dish out of the pantry, at the servings actually cooked.
  /// Returns false when this ticket was already applied.
  @discardableResult
  func cooked(_ recipe: RecipeDetail, servings: Int, session: UUID) -> Bool {
    let ticket = CookTicket(recipeID: recipe.id, session: session)
    guard appliedCooks.insert(ticket).inserted else { return false }
    // The recipe's own yield, not a constant four: the pantry has to come
    // down by the amount the screen showed, and the screen scales off this.
    _ = PantryStore.shared.deductIngredients(
      recipe.ingredients, scale: Double(servings) / recipe.baseServings)
    reload()
    return true
  }
}
