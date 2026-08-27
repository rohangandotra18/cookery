import SwiftUI

/// The Recipes tab: what to start now, then the whole library, then the week.
///
/// Cook and Plan used to be separate tabs, which split one job across two
/// screens — you picked a dish in Plan and read it in Cook, and neither could
/// show you the other. They are one tab now.
///
/// The order they sit in has changed once since. It used to run plan, saved,
/// library, which put the two lists that are a handful of rows each above the
/// hundred and forty thousand recipes people actually open the tab to browse.
/// Now:
///
///  1. **Coming up** — the planned dishes that need acting on today, and only
///     when there are any. Tonight's dinner, and tomorrow's if it has to be
///     started tonight. See `surfaced`.
///  2. **All recipes** — the library, two cards to a row, with the search
///     field, the filters and the paging exactly where they were. Never gated
///     on the pantry: an empty pantry used to produce an empty Cook tab, which
///     meant a brand-new install showed nothing to cook at the exact moment it
///     most needed to.
///  3. **This week** — the plan itself, and the grocery list it feeds.
///
/// Saved recipes left the tab altogether. They are a page of their own now
/// (`CookbookView`), behind the cookbook button in the header: a personal
/// shortlist is something you go looking for, not something to put in the way
/// of the library.
///
/// Pantry-ranking is a *filter over* the library rather than a section of its
/// own, for the same reason: it has nothing to say until there is food on the
/// shelves, and it should not be what stands between a new user and 140,000
/// recipes.
struct RecipesView: View {
  var model: PantryModel

  // Plan
  @State private var meals: [PlannedMeal] = []
  @State private var pickerDay: String?
  @State private var showPicker = false
  @State private var building = false
  @State private var showRebuildConfirm = false
  @State private var showClearConfirm = false
  @State private var allergens: [String: [Allergen]] = [:]
  @State private var nudging: PlannedMeal?

  /// Lead time for each planned recipe, keyed by recipe id. Empty until
  /// `measureLeadTimes` has read the bodies.
  @State private var leads: [String: PrepLead.Wait] = [:]

  // All recipes
  @State private var scope: Scope = .browse
  @State private var query = ""
  @State private var results: [RankedRecipe] = []
  @State private var loading = false
  @State private var unreachable = false
  @State private var loadTask: Task<Void, Never>?

  // The categorical database. Six facets that compose, a sort, and keyset
  // paging — see `RecipeCatalog`. `filter` replaced a single `category`
  // string: one axis could not express "vegan, Thai, under 30 minutes",
  // which is what people actually want from a library this size.
  @State private var catalog = RecipeCatalog.shared
  @State private var filter = RecipeFilter()
  @State private var nextCursor: String?
  @State private var loadingMore = false
  @State private var showingFilters = false
  @State private var showingShareSheet = false

  /// The catalogue rows behind the browse results, kept so a card can show a
  /// cook time and a video glyph.
  ///
  /// `RankedRecipe` carries neither — it is the pantry-scoring type and it is
  /// owned elsewhere — while the listing row has both. So the rows are kept
  /// here as they arrive and looked up by id when a card is drawn. It grows
  /// only with what has actually been browsed this session, and a row is a
  /// dozen short fields. Search hits and pantry rankings do not come through
  /// the catalogue, so their cards simply go without the two extras rather
  /// than guessing at them.
  @State private var catalogInfo: [String: CatalogRecipe] = [:]

  /// A recipe id handed over from a share link or a recommendation, opened on
  /// the next appearance. Static because the sender is `RootView`, which owns
  /// the tab selection and has no reference to this view's state.
  nonisolated(unsafe) static var pendingRecipeID: String?

  // Navigation
  @State private var selected: RankedRecipe?
  @State private var openServings: Int?
  @State private var opening: String?
  @State private var share = HouseholdShareStore.shared

  private var profile: HouseholdProfile { HouseholdProfile.shared }
  private var settings: HouseholdSettings { HouseholdSettings.shared }

  /// What "All recipes" is showing. `pantry` is only offered once there is a
  /// pantry to rank against.
  enum Scope: String, CaseIterable, Identifiable {
    case browse = "Browse"
    case pantry = "From your pantry"
    var id: String { rawValue }
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 26, pinnedViews: []) {
          header
          surfacedSection
          allRecipesSection
          weekSection
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      .navigationDestination(item: $selected) { recipe in
        RecipeDetailView(recipe: recipe, model: model, servings: openServings)
      }
      .sheet(isPresented: $showPicker) {
        RecipePickerView(day: pickerDay) { recipe in
          add(recipe, day: pickerDay)
        }
      }
      .sheet(item: $nudging) { meal in
        NudgeSheet(meal: meal)
      }
      .sheet(isPresented: $showingFilters) {
        RecipeFilterSheet(filter: $filter) { startLoad() }
      }
      .sheet(isPresented: $showingShareSheet) {
        ShareRecipeView { recipeId in
          Self.pendingRecipeID = recipeId
          openPendingRecipe()
        }
      }
      .confirmationDialog(
        "Rebuild from pantry?", isPresented: $showRebuildConfirm, titleVisibility: .visible
      ) {
        Button("Replace \(plannedCountPhrase)", role: .destructive) {
          Task { await buildWeek() }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This swaps every planned meal — hand-picked ones included — for pantry suggestions, for the whole household.")
      }
      .confirmationDialog(
        "Clear plan?", isPresented: $showClearConfirm, titleVisibility: .visible
      ) {
        Button("Clear \(plannedCountPhrase)", role: .destructive) {
          MealPlanStore.shared.removeAll()
          reload()
          share.noteLocalChange()
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes every planned meal for the whole household.")
      }
      .overlay {
        if opening != nil {
          ZStack {
            Theme.ink.opacity(0.2).ignoresSafeArea()
            ProgressView().tint(Theme.olive)
          }
        }
      }
      .task {
        reload()
        // The facet list is small, changes only on a reseed, and every
        // filter control needs it. Loaded once per session by the catalogue.
        await catalog.loadFacets()
        openPendingRecipe()
        await share.sync()
        reload()
        await screenPlannedMeals()
        // After `startLoad`, which only spawns a task: the library is what
        // fills the screen, and the lead-time pass reads recipe bodies one at
        // a time.
        startLoad()
        await measureLeadTimes()
      }
      .refreshable {
        model.reload()
        await share.sync()
        reload()
        await screenPlannedMeals()
        await load()
        await measureLeadTimes()
      }
      .onChange(of: share.revision) {
        reload()
        Task {
          await screenPlannedMeals()
          await measureLeadTimes()
        }
      }
      .onDisappear { loadTask?.cancel() }
    }
  }

  // MARK: - Header

  private var header: some View {
    PageHeader("Recipes", subtitle: headerSubtitle) {
      HStack(spacing: 8) {
        cookbookButton
        RoundIconButton(systemImage: "link.badge.plus", label: "Share a recipe in from a link") {
          showingShareSheet = true
        }
        RoundIconButton(systemImage: "plus", label: "Add a meal to the plan") {
          pickerDay = nil
          showPicker = true
        }
      }
    }
  }

  /// The way into the cookbook, which used to be a section halfway down this
  /// tab.
  ///
  /// A `NavigationLink` wearing `RoundIconButton`'s clothes rather than the
  /// component itself: `RoundIconButton` takes an action closure, and pushing
  /// a screen by setting state from a closure would be a third navigation
  /// mechanism on a tab that already has two. The 44pt frame and the
  /// `contentShape` are the same fix as the one in `RoundIconButton` — without
  /// them the tap target is the glyph, not the circle.
  private var cookbookButton: some View {
    NavigationLink {
      CookbookView(model: model)
    } label: {
      Image(systemName: "books.vertical.fill")
        .font(.body.weight(.semibold))
        .foregroundStyle(Theme.cream)
        .frame(width: 44, height: 44)
        .background(Theme.olive, in: Circle())
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Cookbook")
  }

  private var headerSubtitle: String {
    if meals.isEmpty { return "Browse the library, plan the week, keep what you like." }
    let count = meals.count
    return "\(count) meal\(count == 1 ? "" : "s") planned for \(settings.householdSize)."
  }

  /// "Vegan · Thai" — what the empty state should name.
  ///
  /// Built from the chips rather than a stored label, so it cannot go stale
  /// when a filter is removed from the sheet.
  private var filterDescription: String {
    let titles = ["course", "cuisine", "diet", "method", "time", "occasion"]
      .flatMap { facet in filter[facet].sorted().map { catalog.title(of: facet, slug: $0) } }
    return titles.isEmpty ? "those filters" : titles.joined(separator: " · ")
  }

  private var plannedCountPhrase: String {
    "\(meals.count) planned meal\(meals.count == 1 ? "" : "s")"
  }

  // MARK: - 1. Coming up

  /// A planned dish floated to the top of the tab because today is the day to
  /// do something about it.
  private struct Surfaced: Identifiable {
    var meal: PlannedMeal
    /// "Tonight", "Start tonight for tomorrow".
    var kicker: String
    var note: String?

    var id: UUID { meal.id }
  }

  /// The planned dishes that need acting on now.
  ///
  /// Two rules, and they are the same worry from opposite ends:
  ///
  ///  1. A meal planned for **today** sits at the top all day. It is why the
  ///     tab was opened.
  ///  2. A meal due **tomorrow** whose recipe needs more lead time than one
  ///     day holds — an overnight soak, a marinade, a prove, a brine — sits at
  ///     the top the evening before. By the morning of the day it is due it is
  ///     already too late to start, so a plan that only mentions it on the day
  ///     is a plan that fails quietly. `PrepLead` works the lead time out of
  ///     the recipe's own prose.
  ///
  /// The lead-time card goes first. Missing tonight's dinner means eating
  /// something else; missing the marinade means tomorrow's dinner cannot
  /// happen at all.
  ///
  /// Days are compared through `Calendar` rather than by matching the stored
  /// "Tue" against a formatted date: the stored day is one of
  /// `MealPlanBuilder.days`, which is fixed English, and what the phone calls
  /// today depends on its locale.
  private var surfaced: [Surfaced] {
    guard !meals.isEmpty else { return [] }
    let calendar = Calendar.current
    let today = calendar.component(.weekday, from: .now)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: .now)
      .map { calendar.component(.weekday, from: $0) }

    var out: [Surfaced] = []
    var placed: Set<UUID> = []

    for meal in meals {
      guard let weekday = Self.weekdayNumber(meal.day), weekday == tomorrow,
        let wait = leads[meal.recipeID], wait.hours >= PrepLead.sameDayLimitHours
      else { continue }
      out.append(Surfaced(meal: meal, kicker: "Start tonight for tomorrow", note: wait.sentence))
      placed.insert(meal.id)
    }

    // Undated meals — the flat-list planning style, and anything added with
    // the header's + button — carry no day at all, so the lead-time rule is
    // the only one that can apply. One card, for the longest wait: with no
    // date there is nothing useful to say about the others.
    let waiting = meals.compactMap { meal -> (PlannedMeal, PrepLead.Wait)? in
      guard Self.weekdayNumber(meal.day) == nil, let wait = leads[meal.recipeID],
        wait.hours >= PrepLead.sameDayLimitHours
      else { return nil }
      return (meal, wait)
    }
    if let pick = waiting.max(by: { $0.1.hours < $1.1.hours }) {
      out.append(
        Surfaced(meal: pick.0, kicker: "Needs a head start", note: PrepLead.advice(for: pick.1)))
      placed.insert(pick.0.id)
    }

    for meal in meals where !placed.contains(meal.id) {
      guard Self.weekdayNumber(meal.day) == today else { continue }
      out.append(Surfaced(meal: meal, kicker: "Tonight", note: leads[meal.recipeID]?.sentence))
    }
    return out
  }

  /// `MealPlanBuilder.days` as calendar weekday numbers. Sunday is 1 in every
  /// calendar `Calendar` supports, not only the Gregorian one, so this holds
  /// wherever the phone is set.
  private static let weekdayNumbers: [String: Int] = [
    "Sun": 1, "Mon": 2, "Tue": 3, "Wed": 4, "Thu": 5, "Fri": 6, "Sat": 7,
  ]

  private static func weekdayNumber(_ day: String?) -> Int? {
    guard let day, !day.isEmpty else { return nil }
    return weekdayNumbers[day]
  }

  @ViewBuilder
  private var surfacedSection: some View {
    let items = surfaced
    if !items.isEmpty {
      VStack(alignment: .leading, spacing: 10) {
        sectionHeader("Coming up", color: Theme.amber) { EmptyView() }
        VStack(spacing: 10) {
          ForEach(items) { item in surfacedCard(item) }
        }
      }
    }
  }

  private func surfacedCard(_ item: Surfaced) -> some View {
    Button { Task { await open(item.meal) } } label: {
      HStack(alignment: .top, spacing: 12) {
        RecipeThumb(url: item.meal.thumbnail, size: 56)
        VStack(alignment: .leading, spacing: 3) {
          Text(item.kicker.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(0.8)
            .foregroundStyle(Theme.amber)
          Text(item.meal.recipeName)
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .multilineTextAlignment(.leading)
            .lineLimit(2)
          Text(item.note ?? servingsCaption(item.meal))
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.6))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
          allergenBadge(item.meal)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.25))
      }
      .pantryCard()
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(item.kicker). \(item.meal.recipeName)")
  }

  /// Reads the lead time out of every planned recipe.
  ///
  /// It needs the recipe body, which means a fetch — but every dish that
  /// reaches the plan is written to disk by `keepCached`, and
  /// `RecipeService.detail(id:)` answers from the saved copy and then the
  /// cache before it touches the network. So in the normal case this costs
  /// nothing and works with no signal. A dish whose body cannot be had is
  /// simply left out: no lead time is the safe answer, and the card it would
  /// have drawn is one nobody can act on anyway.
  private func measureLeadTimes() async {
    var found: [String: PrepLead.Wait] = [:]
    for meal in meals where !meal.recipeID.isEmpty && found[meal.recipeID] == nil {
      guard let detail = try? await RecipeService.shared.detail(id: meal.recipeID) else { continue }
      guard let wait = PrepLead.longestWait(in: detail) else { continue }
      found[meal.recipeID] = wait
    }
    leads = found
  }

  // MARK: - 2. All recipes

  @ViewBuilder
  private var allRecipesSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      sectionHeader("All recipes", color: Theme.ink.opacity(0.5)) { EmptyView() }
      searchField
      if hasFood {
        Picker("What to show", selection: $scope) {
          ForEach(Scope.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .disabled(!query.isEmpty)
        .opacity(query.isEmpty ? 1 : 0.4)
        .onChange(of: scope) { _, _ in startLoad() }
      }
      if scope == .browse && query.isEmpty {
        filterBar
      }
      recipeResults
      if scope == .browse && query.isEmpty && nextCursor != nil {
        loadMoreRow
      }
    }
  }

  /// The one place filters live on the tab: a Filters button that opens the
  /// list of every facet, then a chip per active filter so nothing set in
  /// the sheet is ever invisible. Each chip removes itself.
  ///
  /// It used to be two rows — course chips inline, the other five facets in
  /// the sheet — and that split read as "scattered": the same kind of
  /// control in two places, with no rule you could guess for which was
  /// where.
  private var filterBar: some View {
    FlowRow(spacing: 6) {
      Button {
        showingFilters = true
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "line.3.horizontal.decrease")
          Text(filter.activeCount > 0 ? "Filters · \(filter.activeCount)" : "Filters")
            .font(.subheadline.weight(.medium))
        }
        .foregroundStyle(filter.activeCount > 0 ? Theme.cream : Theme.ink.opacity(0.7))
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
        .background(filter.activeCount > 0 ? Theme.olive : Theme.cream, in: Capsule())
        .overlay(Capsule().stroke(Theme.rule, lineWidth: filter.activeCount > 0 ? 0 : 1))
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Filters")

      if filter.sort != .best {
        Button {
          filter.sort = .best
          startLoad()
        } label: {
          removableChip(filter.sort.title, tint: Theme.ink.opacity(0.55))
        }
        .buttonStyle(.plain)
      }
      ForEach(activeFilters, id: \.slug) { entry in
        Button {
          filter = filter.toggling(entry.facet, entry.slug)
          startLoad()
        } label: {
          removableChip(catalog.title(of: entry.facet, slug: entry.slug), tint: Theme.olive)
        }
        .buttonStyle(.plain)
      }
    }
  }

  private var activeFilters: [(facet: String, slug: String)] {
    ["course", "cuisine", "diet", "method", "time", "occasion"].flatMap { facet in
      filter[facet].sorted().map { (facet, $0) }
    }
  }

  private func removableChip(_ title: String, tint: Color) -> some View {
    HStack(spacing: 4) {
      Text(title).font(.caption)
      Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 5)
    .background(tint.opacity(0.12), in: Capsule())
    .foregroundStyle(tint)
  }

  private var loadMoreRow: some View {
    Button {
      Task { await loadMore() }
    } label: {
      HStack {
        Spacer()
        if loadingMore {
          ProgressView().tint(Theme.olive)
        } else {
          Text("Show more").font(.subheadline.weight(.medium)).foregroundStyle(Theme.olive)
        }
        Spacer()
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(Theme.ink.opacity(0.4))
      TextField("Search every recipe", text: $query)
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .submitLabel(.search)
        .onSubmit { startLoad() }
        .onChange(of: query) { _, _ in debounce() }
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(Theme.ink.opacity(0.3))
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        .stroke(Theme.rule, lineWidth: 1)
    )
  }

  @ViewBuilder
  private var recipeResults: some View {
    if loading && results.isEmpty {
      HStack(spacing: 10) {
        ProgressView().tint(Theme.olive)
        Text("Finding recipes…")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 30)
    } else if unreachable && results.isEmpty {
      EmptyStateCard(
        systemImage: "wifi.slash",
        title: "Recipes are out of reach",
        message: "The library didn't answer. Pull down to try again."
      ) {
        Button("Try again") { startLoad() }
          .buttonStyle(.pantryPill)
      }
    } else if results.isEmpty {
      EmptyStateCard(
        systemImage: "magnifyingglass",
        title: query.isEmpty ? "Nothing matches \(filterDescription)" : "Nothing matches",
        message: profile.allAllergens.isEmpty
          ? "Try removing a filter or searching for something else."
          : "Recipes containing a household allergen are not listed here."
      )
    } else {
      // Still lazy, and for the same reason the stack it replaced was:
      // "Show more" appends pages, and building 120 image-bearing cards
      // eagerly is a visible hitch by the third page. `LazyVGrid` builds a
      // row of two at a time, so the saving survives the change of shape.
      LazyVGrid(columns: RecipeGrid.columns, spacing: RecipeGrid.spacing) {
        ForEach(results) { row in
          Button { selected = row } label: { gridCard(row) }
            .buttonStyle(.plain)
        }
      }
    }
  }

  /// One browse result as a grid card. The time rides on the row itself now,
  /// so search hits and pantry rankings draw the same pill browse results do;
  /// `catalogInfo` is still the only source of the play glyph.
  private func gridCard(_ row: RankedRecipe) -> some View {
    RecipeGridCard(recipe: row, hasVideo: catalogInfo[row.id]?.hasVideo ?? false)
  }

  // MARK: - 3. This week

  @ViewBuilder
  private var weekSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      sectionHeader("This week", color: Theme.olive) {
        Menu {
          // No "Add a meal" here: the + button sits thirty points away in
          // the header, always visible. The same action in two spots reads
          // as two different actions.
          Button {
            if meals.isEmpty {
              Task { await buildWeek() }
            } else {
              showRebuildConfirm = true
            }
          } label: {
            Label(
              meals.isEmpty ? "Build from pantry" : "Rebuild from pantry",
              systemImage: "wand.and.stars")
          }
          if !meals.isEmpty {
            Divider()
            Button(role: .destructive) { showClearConfirm = true } label: {
              Label("Clear plan", systemImage: "trash")
            }
          }
        } label: {
          Image(systemName: "ellipsis")
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink.opacity(0.55))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Plan options")
      }

      if profile.planningStyle == .byDay {
        VStack(spacing: 0) {
          ForEach(Array(MealPlanBuilder.days.enumerated()), id: \.element) { index, day in
            dayRow(day, isLast: index == MealPlanBuilder.days.count - 1)
          }
        }
        .pantryCard(vertical: 4)
      } else if meals.isEmpty {
        emptyPlanCard
      } else {
        VStack(spacing: 0) {
          ForEach(Array(meals.enumerated()), id: \.element.id) { index, meal in
            plannedRow(meal, isLast: index == meals.count - 1)
          }
        }
        .pantryCard(vertical: 4)
      }

      if building {
        HStack(spacing: 10) {
          ProgressView().tint(Theme.olive)
          Text("Building from the pantry…")
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
      }

      groceryLink
    }
  }

  private var emptyPlanCard: some View {
    EmptyStateCard(
      systemImage: "calendar",
      title: "Nothing planned yet",
      message: "Add meals and the grocery list builds itself."
    ) {
      HStack(spacing: 10) {
        Button("Add a meal") {
          pickerDay = nil
          showPicker = true
        }
        .buttonStyle(.pantryPill)
        Button("Build from pantry") { Task { await buildWeek() } }
          .buttonStyle(PillButtonStyle(tint: Theme.olive))
      }
    }
  }

  private func dayRow(_ day: String, isLast: Bool) -> some View {
    let meal = meals.first { $0.day == day }
    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        Text(day.uppercased())
          .font(.caption.weight(.bold))
          .tracking(0.8)
          .foregroundStyle(meal == nil ? Theme.ink.opacity(0.3) : Theme.olive)
          .frame(width: 40, alignment: .leading)

        if let meal {
          Button { Task { await open(meal) } } label: {
            plannedLabel(meal)
          }
          .buttonStyle(.plain)
          mealMenu(meal, day: day)
        } else {
          Button {
            pickerDay = day
            showPicker = true
          } label: {
            HStack(spacing: 6) {
              Image(systemName: "plus")
                .font(.caption.weight(.bold))
              Text("Add a dish")
                .font(.subheadline)
            }
            .foregroundStyle(Theme.olive)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.vertical, 6)
      if !isLast { Divider().overlay(Theme.rule) }
    }
  }

  private func plannedRow(_ meal: PlannedMeal, isLast: Bool) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Button { Task { await open(meal) } } label: { plannedLabel(meal) }
          .buttonStyle(.plain)
        mealMenu(meal, day: nil)
      }
      .padding(.vertical, 6)
      if !isLast { Divider().overlay(Theme.rule) }
    }
  }

  private func plannedLabel(_ meal: PlannedMeal) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(meal.recipeName)
        .font(.body.weight(.semibold))
        .foregroundStyle(Theme.ink)
        .multilineTextAlignment(.leading)
        .lineLimit(2)
      Text(servingsCaption(meal))
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.5))
      allergenBadge(meal)
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .contentShape(Rectangle())
  }

  private func mealMenu(_ meal: PlannedMeal, day: String?) -> some View {
    Menu {
      Stepper("Serves \(meal.servings)", value: servingsBinding(meal), in: 1...24)
      Button {
        pickerDay = day
        showPicker = true
      } label: {
        Label("Swap dish", systemImage: "arrow.triangle.2.circlepath")
      }
      Button { nudging = meal } label: {
        Label("Need something?", systemImage: "bell.badge")
      }
      Button(role: .destructive) {
        MealPlanStore.shared.remove(id: meal.id)
        reload()
        share.noteLocalChange()
      } label: {
        Label("Remove", systemImage: "trash")
      }
    } label: {
      Image(systemName: "ellipsis.circle")
        .font(.body)
        .foregroundStyle(Theme.ink.opacity(0.4))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .accessibilityLabel("Options for \(meal.recipeName)")
  }

  private var groceryLink: some View {
    NavigationLink {
      GroceryListView(model: model)
    } label: {
      HStack(spacing: 12) {
        IconBadge(systemImage: "basket.fill", tint: Theme.olive)
        Text("Grocery list")
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.ink)
        Spacer(minLength: 8)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.3))
      }
      .padding(.vertical, 4)
      .contentShape(Rectangle())
      .pantryCard()
    }
    .buttonStyle(.plain)
  }

  // MARK: - Section chrome

  private func sectionHeader<Trailing: View>(
    _ title: String, color: Color, @ViewBuilder trailing: () -> Trailing
  ) -> some View {
    HStack(alignment: .center, spacing: 8) {
      SectionLabel(title, color: color)
      Spacer(minLength: 8)
      trailing()
    }
    .frame(minHeight: 32)
  }

  // MARK: - Loading

  private var hasFood: Bool { model.items.contains { !$0.isOut } }

  private func startLoad() {
    loadTask?.cancel()
    loadTask = Task { await load() }
  }

  /// One in-flight load at a time.
  ///
  /// Every search and category fetch runs inside `loadTask` so a new one
  /// cancels the old; otherwise `results` is last-writer-wins on completion
  /// order and a slow category can land after a fast search and show the wrong
  /// rows under the wrong heading.
  private func load() async {
    loading = true
    unreachable = false
    nextCursor = nil
    defer { loading = false }

    let trimmed = query.trimmingCharacters(in: .whitespaces)
    if !trimmed.isEmpty {
      // Search still goes through `RecipeService`, because its result is
      // screened against the household's allergens and diets before it is
      // shown. The catalogue's own search has no idea who is eating.
      let fetched = await RecipeService.shared.screenedSearch(query: trimmed)
      guard !Task.isCancelled else { return }
      guard let fetched else {
        unreachable = true
        results = []
        return
      }
      results = fetched
      return
    }

    if scope == .pantry && hasFood {
      let fetched = await RecipeService.shared.rankedForPantry(model.items)
      guard !Task.isCancelled else { return }
      // Non-optional: an empty result here means "nothing in the pantry
      // matches", which is a real answer, not a failed request.
      results = fetched
      return
    }

    // Browsing: the categorical database. One request carries every facet,
    // the sort and the page size, and comes back with a cursor for the next
    // page rather than an offset.
    do {
      let page = try await catalog.browse(filter)
      guard !Task.isCancelled else { return }
      nextCursor = page.nextCursor
      results = screened(page.recipes)
    } catch {
      guard !Task.isCancelled else { return }
      // Yesterday's first page beats an empty Explore. `unreachable` is only
      // set when there is nothing on disk either, because that is the one
      // case where the empty list needs explaining.
      let cached = catalog.cachedFirstPage(filter)
      results = screened(cached)
      nextCursor = nil
      unreachable = cached.isEmpty
    }
  }

  private func loadMore() async {
    guard let cursor = nextCursor, !loadingMore else { return }
    loadingMore = true
    defer { loadingMore = false }
    guard let page = try? await catalog.browse(filter, cursor: cursor) else { return }
    nextCursor = page.nextCursor
    // Appended, not replaced, and deduped: a page boundary that shifts under
    // a concurrent reseed can repeat a row, and a duplicate id in a
    // ForEach is a runtime warning and a visual stutter.
    let seen = Set(results.map(\.id))
    results += screened(page.recipes).filter { !seen.contains($0.id) }
  }

  /// Catalogue rows as the list's own type, with the household's allergens
  /// applied.
  ///
  /// The listing endpoint knows nothing about who is eating — it is a public
  /// cache — so the allergen filter happens here, on the ingredient counts
  /// the detail fetch fills in later. Diet *conflicts* are shown rather than
  /// hidden; an allergen is not a preference and its recipes never appear.
  private func screened(_ recipes: [CatalogRecipe]) -> [RankedRecipe] {
    // A listing row carries a name and no ingredient list, so this screens
    // what it has: the title. "Peanut satay" never reaches a peanut-allergic
    // household's screen; a quieter offender is caught at the detail fetch,
    // where the full ingredient screen runs. Before this, the function
    // claimed to screen and didn't — every browse row sailed through.
    // Kept before the screen, not after: `catalogInfo` is only a lookup for
    // what a card should draw, and a row that never reaches the screen is
    // never drawn from it.
    for recipe in recipes { catalogInfo[recipe.id] = recipe }
    let allergens = profile.allAllergens
    return recipes.compactMap { recipe in
      if !allergens.isEmpty,
        DietaryScreen.isBlocked([], allergens: allergens, title: recipe.name)
      {
        return nil
      }
      return RankedRecipe(
        id: recipe.id,
        summary: RecipeSummary(
          id: recipe.id, name: recipe.name,
          thumbnailURL: recipe.thumbUrl.flatMap(URL.init(string:))),
        // -1 means "detail not fetched yet", which is exactly true here: a
        // listing row carries no ingredient list, and claiming a match score
        // from one would be inventing it.
        haveCount: -1,
        totalCount: recipe.ingredientCount,
        minutes: recipe.minutes)
    }
  }

  private func debounce() {
    loadTask?.cancel()
    loadTask = Task {
      try? await Task.sleep(for: .milliseconds(280))
      guard !Task.isCancelled else { return }
      await load()
    }
  }

  // MARK: - Plan actions

  private func reload() {
    meals = MealPlanStore.shared.sorted()
  }

  /// Re-reads the recipe bodies behind the plan after the plan itself has
  /// changed — for the allergen badges and the lead-time cards.
  ///
  /// `reload()` alone only refreshes the names on screen. Both passes need the
  /// bodies, so they are async and cannot ride along inside it.
  ///
  /// `share.revision` used to be the only thing that drove them, and
  /// `noteLocalChange()` returns without moving the revision when household
  /// sharing is off — which is the default. So "Build from pantry" replaced
  /// the whole plan and "Coming up" stayed empty, and a dish added for
  /// tomorrow showed neither its "start tonight" card nor its allergen badge,
  /// until a pull-to-refresh. `.task` does not re-run on a tab switch, so
  /// nothing else picked it up.
  private func rescanPlan() {
    Task {
      await screenPlannedMeals()
      await measureLeadTimes()
    }
  }

  private func servingsBinding(_ meal: PlannedMeal) -> Binding<Int> {
    Binding(
      get: { meals.first { $0.id == meal.id }?.servings ?? meal.servings },
      set: { newValue in
        MealPlanStore.shared.setServings(newValue, for: meal.id)
        reload()
        share.noteLocalChange()
      }
    )
  }

  private func servingsCaption(_ meal: PlannedMeal) -> String {
    var parts = ["Serves \(meal.servings)"]
    if let time = plannedTime(meal) { parts.append(time) }
    if let author = share.attribution(for: meal.addedBy) {
      parts.append("added by \(author)")
    }
    return parts.joined(separator: " · ")
  }

  /// The cook time for a planned dish, read off the copy already on disk.
  ///
  /// `PlannedMeal` deliberately does not carry a time. It is a CloudKit-synced
  /// row, and a new field on one is a sync concern for a number that is
  /// already sitting in `SavedRecipeStore` — every planned dish is written
  /// there by `keepScheduled`. A dish merged in from another phone may have no
  /// local copy until the next launch, and then its row simply reads without
  /// a time rather than waiting for one.
  private func plannedTime(_ meal: PlannedMeal) -> String? {
    guard !meal.recipeID.isEmpty,
      let detail = SavedRecipeStore.shared.detail(id: meal.recipeID)
    else { return nil }
    return RecipeTime.label(detail.minutes)
  }

  /// Re-screens the planned dishes against the *local* allergy profile.
  ///
  /// The pickers screen what this phone plans, but a meal can reach the plan
  /// without passing them — merged in from another phone, or planned before
  /// someone's allergy was added in Settings.
  private func screenPlannedMeals() async {
    let allergies = profile.allAllergens
    guard !allergies.isEmpty else {
      allergens = [:]
      return
    }
    var found: [String: [Allergen]] = [:]
    for meal in meals where found[meal.recipeID] == nil {
      guard let detail = try? await RecipeService.shared.detail(id: meal.recipeID) else { continue }
      let hits = DietaryScreen.allergenHits(
        detail.ingredients, allergens: allergies, title: detail.name)
      if !hits.isEmpty { found[meal.recipeID] = hits }
    }
    allergens = found
  }

  @ViewBuilder
  private func allergenBadge(_ meal: PlannedMeal) -> some View {
    if let hits = allergens[meal.recipeID], !hits.isEmpty {
      Label {
        Text(allergenText(hits))
          .font(.caption.weight(.medium))
          .multilineTextAlignment(.leading)
      } icon: {
        Image(systemName: "exclamationmark.octagon.fill")
      }
      .foregroundStyle(.red)
      .padding(.top, 2)
    }
  }

  private func allergenText(_ hits: [Allergen]) -> String {
    let names = hits.map { $0.title.lowercased() }
    let list = names.count == 1 ? names[0] : names.joined(separator: " and ")
    guard hits.count == 1, let who = profile.affectedPhrase(for: hits[0]) else {
      return "Contains \(list)."
    }
    return "Contains \(list) — \(who) is allergic."
  }

  private func add(_ recipe: RankedRecipe, day: String?) {
    MealPlanStore.shared.add(
      PlannedMeal(from: recipe, day: day, servings: settings.householdSize))
    reload()
    share.noteLocalChange()
    keepCached([recipe.id])
    rescanPlan()
  }

  /// Fire-and-forget: whether it succeeds changes nothing about the plan, and
  /// `RecipeService.warmSavedRecipes()` retries at the next launch.
  private func keepCached(_ ids: [String]) {
    let wanted = ids.filter { !$0.isEmpty }
    guard !wanted.isEmpty else { return }
    Task {
      for detail in await RecipeService.shared.details(ids: wanted) {
        SavedRecipeStore.shared.keepScheduled(detail)
      }
    }
  }

  /// The servings figure handed to `RecipeDetailView`, and from there into the
  /// guided cook.
  ///
  /// Never nil for a planned meal, and that is the whole point: nil means "no
  /// opinion", which `PantryModel.cookServings` answers with the household
  /// size — which is how a meal explicitly set to "Serves 6" got shopped for
  /// six and cooked for two.
  static func openServings(for meal: PlannedMeal) -> Int? { meal.servings }

  private func open(_ meal: PlannedMeal) async {
    opening = meal.recipeID
    defer { opening = nil }
    // Set before `selected`: assigning `selected` builds the destination, and
    // the destination seeds its stepper once, on first appearance.
    openServings = Self.openServings(for: meal)
    let summary = RecipeSummary(
      id: meal.recipeID, name: meal.recipeName, thumbnailURL: meal.thumbnail)
    guard let detail = try? await RecipeService.shared.detail(id: meal.recipeID) else {
      selected = RankedRecipe(id: meal.recipeID, summary: summary, haveCount: -1, totalCount: 0)
      return
    }
    let score = PantryStore.shared.matchScore(for: detail.ingredients)
    selected = RankedRecipe(
      id: meal.recipeID,
      summary: summary,
      haveCount: score.have,
      totalCount: score.total,
      dietConflicts: DietaryScreen.dietConflicts(
        detail.ingredients, profile: profile, title: detail.name)
    )
  }

  private func buildWeek() async {
    building = true
    defer { building = false }
    model.reload()
    let ranked = await RecipeService.shared.rankedForPantry(model.items)
    guard !ranked.isEmpty else { return }
    let servings = settings.householdSize
    if profile.planningStyle == .byDay {
      let slots = MealPlanBuilder.week(from: ranked, people: servings)
      MealPlanStore.shared.replaceAll(
        slots.map { PlannedMeal(from: $0.recipe, day: $0.day, servings: $0.people) })
    } else {
      let picks = Array(ranked.prefix(MealPlanBuilder.days.count))
      MealPlanStore.shared.replaceAll(
        picks.map { PlannedMeal(from: $0, day: nil, servings: servings) })
    }
    reload()
    share.noteLocalChange()
    keepCached(MealPlanStore.shared.loadAll().map(\.recipeID))
    rescanPlan()
  }
}

extension RecipesView {
  /// Open a recipe another screen asked for — a shared link, a
  /// recommendation — once this tab is on screen.
  ///
  /// The detail screen takes a `RankedRecipe`, and a hand-off carries only an
  /// id, so the row is built with `haveCount: -1`: "the ingredients are not
  /// known yet", which is the truth and is what the detail screen resolves on
  /// appearance anyway.
  func openPendingRecipe() {
    guard let id = Self.pendingRecipeID else { return }
    Self.pendingRecipeID = nil
    Task { @MainActor in
      let name = (try? await RecipeCatalog.shared.detail(id).name) ?? ""
      selected = RankedRecipe(
        id: id,
        summary: RecipeSummary(id: id, name: name, thumbnailURL: nil),
        haveCount: -1, totalCount: 0)
    }
  }
}

/// Every filter, as one list.
///
/// One scrolling list, one section per axis — sort first, then all six
/// facets, course included. Chips scattered some axes on the tab and some
/// in a grid here; a list puts every choice in the same place, in the same
/// shape, in a known order. Changes apply as they are tapped; "Show
/// recipes" just closes the sheet.
struct RecipeFilterSheet: View {
  @Binding var filter: RecipeFilter
  var onChange: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var catalog = RecipeCatalog.shared

  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(RecipeFilter.Sort.allCases, id: \.self) { sort in
            row(sort.title, isOn: filter.sort == sort, single: true) {
              filter.sort = sort
              onChange()
            }
          }
        } header: {
          Text("Order by")
        } footer: {
          if filter.sort == .best {
            // Worth stating: people read "best rated" as "highest average",
            // and the difference matters when a recipe has one rating.
            Text("\"Best rated\" weighs how many people rated it, so one five-star rating doesn't outrank two hundred four-star ones.")
          }
        }

        ForEach(catalog.facets) { facet in
          Section(facet.title) {
            ForEach(facet.categories) { entry in
              row(
                entry.title,
                isOn: filter[facet.facet].contains(entry.slug),
                count: entry.count
              ) {
                filter = filter.toggling(facet.facet, entry.slug)
                onChange()
              }
            }
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle("Filters")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Clear all") {
            filter = RecipeFilter()
            onChange()
          }
          .disabled(filter.isEmpty && filter.sort == .best)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Show recipes") { dismiss() }.fontWeight(.semibold)
        }
      }
      .task { await catalog.loadFacets() }
    }
  }

  /// One list row: title, how many recipes carry it, and a check.
  /// `single` renders the radio look for the sort rows, where exactly one
  /// is ever on.
  private func row(
    _ title: String, isOn: Bool, count: Int? = nil, single: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Text(title)
          .foregroundStyle(Theme.ink)
        Spacer(minLength: 8)
        if let count {
          Text(count.formatted())
            .font(.caption.monospacedDigit())
            .foregroundStyle(Theme.ink.opacity(0.35))
        }
        Image(systemName: isOn
          ? (single ? "largecircle.fill.circle" : "checkmark.circle.fill")
          : "circle")
          .font(.body)
          .foregroundStyle(isOn ? Theme.olive : Theme.ink.opacity(0.25))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .listRowBackground(Theme.cream)
  }
}
