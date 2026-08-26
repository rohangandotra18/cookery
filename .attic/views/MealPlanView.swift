import SwiftUI

/// The Plan tab. Renders one of two screens depending on the planning style
/// the user chose during setup:
///
/// - `.byDay` — seven day rows; tap an empty day to pick a dish, tap a filled
///   one to swap or clear it.
/// - `.simpleList` — a flat list of meals to cook, no dates attached.
///
/// Both write to `MealPlanStore`, so the plan survives relaunch. "Build this
/// week" still auto-fills from pantry-ranked recipes, but now as a starting
/// point the user can edit rather than something regenerated on every visit.
struct MealPlanView: View {
  var model: PantryModel

  @State private var meals: [PlannedMeal] = []
  @State private var selected: RankedRecipe?
  @State private var pickerDay: String?
  @State private var showPicker = false
  @State private var building = false
  @State private var opening: String?
  @State private var share = HouseholdShareStore.shared
  /// The dish somebody is asking about. Nil when the sheet is closed.
  @State private var nudging: PlannedMeal?
  /// The servings the plan shopped for, handed to the recipe screen when a
  /// planned meal is opened.
  @State private var openServings: Int?
  /// Household allergens found in each planned dish, keyed by recipe id.
  /// See `screenPlannedMeals()`.
  @State private var allergens: [String: [Allergen]] = [:]
  /// Both rebuild and clear destroy every meal on the plan — hand-picked
  /// dishes and other members' additions included — and sync that to the
  /// whole household, so neither runs off a bare menu tap once the plan has
  /// anything on it.
  @State private var showRebuildConfirm = false
  @State private var showClearConfirm = false

  private var profile: HouseholdProfile { HouseholdProfile.shared }
  private var settings: HouseholdSettings { HouseholdSettings.shared }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          header
          groceryLink
          if profile.planningStyle == .byDay {
            weekSection
          } else {
            listSection
          }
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
      .confirmationDialog(
        "Rebuild from pantry?",
        isPresented: $showRebuildConfirm,
        titleVisibility: .visible
      ) {
        Button("Replace \(plannedCountPhrase)", role: .destructive) {
          Task { await buildWeek() }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This swaps every planned meal — hand-picked ones included — for pantry suggestions, for the whole household.")
      }
      .confirmationDialog(
        "Clear plan?",
        isPresented: $showClearConfirm,
        titleVisibility: .visible
      ) {
        Button("Clear \(plannedCountPhrase)", role: .destructive) {
          // Tombstones rather than a file wipe, so clearing the week
          // reaches the rest of the household instead of being undone by
          // their next push.
          MealPlanStore.shared.removeAll()
          reload()
          share.noteLocalChange()
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes every planned meal for the whole household.")
      }
      .task {
        reload()
        // No-op unless the user opted in to sharing.
        await share.sync()
        reload()
        await screenPlannedMeals()
      }
      .refreshable {
        await share.sync()
        reload()
        await screenPlannedMeals()
      }
      // Same reason as on the List tab: a merge that only reaches the file
      // reaches nobody. Switching tabs does not re-fire `.task`.
      .onChange(of: share.revision) {
        reload()
        Task { await screenPlannedMeals() }
      }
      .overlay {
        if opening != nil {
          ZStack {
            Theme.ink.opacity(0.2).ignoresSafeArea()
            ProgressView().tint(Theme.terracotta)
          }
        }
      }
    }
  }

  // MARK: - Header

  private var header: some View {
    PageHeader("Plan", subtitle: subtitle) {
      Menu {
        Button {
          pickerDay = nil
          showPicker = true
        } label: {
          Label("Add a meal", systemImage: "plus")
        }
        Button {
          if meals.isEmpty {
            Task { await buildWeek() }
          } else {
            showRebuildConfirm = true
          }
        } label: {
          Label(meals.isEmpty ? "Build this week" : "Rebuild from pantry", systemImage: "wand.and.stars")
        }
        if !meals.isEmpty {
          Divider()
          Button(role: .destructive) {
            showClearConfirm = true
          } label: {
            Label("Clear plan", systemImage: "trash")
          }
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.cream)
          .frame(width: 40, height: 40)
          .background(Theme.terracotta, in: Circle())
      }
      .accessibilityLabel("Plan options")
    }
  }

  /// "5 planned meals", for the destructive buttons in the confirmation
  /// dialogs — the tap that follows should say exactly how much it destroys.
  private var plannedCountPhrase: String {
    "\(meals.count) planned meal\(meals.count == 1 ? "" : "s")"
  }

  private var subtitle: String {
    if meals.isEmpty {
      return profile.planningStyle == .byDay
        ? "Give each night a dish."
        : "Line up the meals you want to cook."
    }
    let count = meals.count
    return "\(count) meal\(count == 1 ? "" : "s") planned for \(settings.householdSize)."
  }

  // MARK: - Grocery link

  private var groceryLink: some View {
    NavigationLink {
      GroceryListView(model: model)
    } label: {
      HStack(spacing: 12) {
        IconBadge(systemImage: "basket.fill", tint: Theme.sage)
        VStack(alignment: .leading, spacing: 2) {
          Text("Grocery list")
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
          Text(
            meals.isEmpty
              ? "Plan a meal and the list fills itself."
              : "What you still need for these meals."
          )
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
        }
        Spacer()
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.3))
      }
      .pantryCard()
    }
    .buttonStyle(.plain)
  }

  // MARK: - By-day mode

  private var weekSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("This week", color: Theme.sage)
      VStack(spacing: 0) {
        ForEach(Array(MealPlanBuilder.days.enumerated()), id: \.element) { index, day in
          dayRow(day, isLast: index == MealPlanBuilder.days.count - 1)
        }
      }
      .pantryCard(vertical: 6)
      if building { buildingRow }
    }
  }

  private func dayRow(_ day: String, isLast: Bool) -> some View {
    let meal = meals.first { $0.day == day }
    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        Text(day.uppercased())
          .font(.caption.weight(.bold))
          .tracking(0.8)
          .foregroundStyle(meal == nil ? Theme.ink.opacity(0.35) : Theme.sage)
          .frame(width: 40, alignment: .leading)

        if let meal {
          Button {
            Task { await open(meal) }
          } label: {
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)

          Menu {
            Stepper("Serves \(meal.servings)", value: servingsBinding(meal), in: 1...24)
            Button {
              pickerDay = day
              showPicker = true
            } label: {
              Label("Swap dish", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
              nudging = meal
            } label: {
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
          }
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
            .foregroundStyle(Theme.terracotta)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.vertical, 12)
      if !isLast { Divider().overlay(Theme.rule) }
    }
  }

  // MARK: - List mode

  private var listSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Planned meals", color: Theme.sage)
      if meals.isEmpty {
        EmptyStateCard(
          systemImage: "list.bullet",
          title: "Nothing planned yet",
          message: "Add the meals you want to cook and the grocery list builds itself."
        ) {
          Button("Add a meal") {
            pickerDay = nil
            showPicker = true
          }
          .buttonStyle(.pantryPill)
        }
      } else {
        VStack(spacing: 0) {
          ForEach(Array(meals.enumerated()), id: \.element.id) { index, meal in
            VStack(spacing: 0) {
              HStack(spacing: 12) {
                Button {
                  Task { await open(meal) }
                } label: {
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
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Menu {
                  Stepper("Serves \(meal.servings)", value: servingsBinding(meal), in: 1...24)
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
                }
              }
              .padding(.vertical, 12)
              if index != meals.count - 1 { Divider().overlay(Theme.rule) }
            }
          }
        }
        .pantryCard(vertical: 6)

        Button {
          pickerDay = nil
          showPicker = true
        } label: {
          Label("Add a meal", systemImage: "plus")
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.pantryPill)
        .padding(.top, 4)
      }
      if building { buildingRow }
    }
  }

  private var buildingRow: some View {
    HStack(spacing: 10) {
      ProgressView().tint(Theme.terracotta)
      Text("Building from the pantry…")
        .font(.subheadline)
        .foregroundStyle(Theme.ink.opacity(0.6))
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 8)
  }

  // MARK: - Actions

  private func servingsBinding(_ meal: PlannedMeal) -> Binding<Int> {
    Binding(
      get: {
        // Read back through `meals` rather than answering with the copy the
        // row was built from: an open Menu can keep its original Stepper, and
        // a getter stuck on the captured value would hand every '+' tap the
        // same base — three taps on "Serves 2" landing on 3, not 5.
        meals.first { $0.id == meal.id }?.servings ?? meal.servings
      },
      set: { newValue in
        MealPlanStore.shared.setServings(newValue, for: meal.id)
        reload()
        share.noteLocalChange()
      }
    )
  }

  private func reload() {
    meals = MealPlanStore.shared.sorted()
  }

  /// Re-screens the planned dishes against the *local* allergy profile.
  ///
  /// The pickers screen what this phone plans, but a meal can reach the plan
  /// without passing them: merged in from another phone by
  /// `MealPlanStore.applyRemote`, or planned before someone's allergy was
  /// added in Settings. Those rows rendered a name and a servings caption and
  /// nothing else, while Settings promises allergen dishes are kept out of
  /// Plan — so the one place the dish is chosen from said nothing.
  ///
  /// Screening needs the ingredient list, which `PlannedMeal` does not store,
  /// so it happens here rather than in the row builder: `RecipeService.detail`
  /// is cached, so this is one fetch per new dish and none thereafter.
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

  /// "Contains peanuts — Sam is allergic", on the row itself.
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

  /// "Serves 4", plus who put the dish there once more than one person is in
  /// the household. One short caption, not a badge on every row: meals added
  /// on this phone and meals from before sharing existed say nothing extra.
  private func servingsCaption(_ meal: PlannedMeal) -> String {
    let base = "Serves \(meal.servings)"
    guard let author = share.attribution(for: meal.addedBy) else { return base }
    return "\(base) · added by \(author)"
  }

  private func add(_ recipe: RankedRecipe, day: String?) {
    MealPlanStore.shared.add(
      PlannedMeal(from: recipe, day: day, servings: settings.householdSize))
    reload()
    share.noteLocalChange()
    // A dish on the plan is one the user has committed to cooking, quite
    // possibly on a phone propped against a kitchen shelf with one bar. Its
    // method goes onto the device now, while there is signal to fetch it with.
    keepOnDevice([recipe.id])
  }

  /// Writes full copies of the given recipes to `SavedRecipeStore`.
  ///
  /// Fire-and-forget: whether it succeeds changes nothing about the plan, and
  /// `RecipeService.warmSavedRecipes()` tries again at the next launch for
  /// anything that did not land.
  private func keepOnDevice(_ ids: [String]) {
    let wanted = ids.filter { !$0.isEmpty }
    guard !wanted.isEmpty else { return }
    Task {
      for detail in await RecipeService.shared.details(ids: wanted) {
        SavedRecipeStore.shared.keepScheduled(detail)
      }
    }
  }

  /// The servings figure handed to `RecipeDetailView` when a planned meal is
  /// opened, and from there on into the guided cook.
  ///
  /// Never nil for a planned meal, and that is the whole point: nil means "no
  /// opinion", which `PantryModel.cookServings` answers with the household
  /// size — which is how a meal explicitly set to "Serves 6" was shopped for
  /// six and cooked for two.
  static func openServings(for meal: PlannedMeal) -> Int? { meal.servings }

  /// Opens a planned meal's detail. The plan stores identity only, so the
  /// ranked wrapper the detail view expects is rebuilt from the cached detail.
  private func open(_ meal: PlannedMeal) async {
    opening = meal.recipeID
    defer { opening = nil }
    // Set before `selected`, because assigning `selected` is what builds the
    // destination — and the destination seeds its stepper once, on first
    // appearance. The plan shopped for `meal.servings`; cooking it at the
    // household size instead is how "Serves 6" gets cooked for two.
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
      dietConflicts: DietaryScreen.dietConflicts(detail.ingredients, profile: profile, title: detail.name)
    )
  }

  /// Auto-fills from pantry-ranked recipes. In `.byDay` mode every day gets a
  /// dish; in list mode it appends a week's worth of suggestions.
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
    keepOnDevice(MealPlanStore.shared.loadAll().map(\.recipeID))
    if DebugLaunch.openFirstRecipe, selected == nil, let first = meals.first {
      await open(first)
    }
  }
}
