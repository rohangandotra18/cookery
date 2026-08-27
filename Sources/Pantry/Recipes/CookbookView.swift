import SwiftUI

/// The user's own cookbook: every recipe this phone is holding on to.
///
/// It used to be a section called "Saved" sitting in the middle of the Recipes
/// tab, between the week's plan and the library. That put a personal shortlist
/// — which is small, and which you go looking for on purpose — in the way of
/// the two things people open the tab for. It is a page of its own now,
/// reached from the cookbook button in the tab's header.
///
/// **It works with no signal, and that is the point.** Everything on this
/// screen is read from `SavedRecipeStore`, which keeps the whole
/// `RecipeDetail` on disk rather than a bookmark holding an id. Opening a
/// recipe from here fetches nothing.
///
/// No `NavigationStack` of its own — it is pushed from `RecipesView`, and
/// nesting stacks breaks the back button.
struct CookbookView: View {
  var model: PantryModel

  @Bindable private var saved = SavedRecipeStore.shared
  /// This screen's own destination rather than the tab's. `RecipesView` has a
  /// `navigationDestination(item:)` at the root of the same stack; driving
  /// that one from here would pop back to the tab and push the recipe from
  /// there, so Back would land on the tab rather than on the cookbook.
  @State private var selected: RankedRecipe?

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 24) {
        PageHeader("Cookbook", subtitle: subtitle)

        let starred = saved.favourites()
        let planned = saved.all().filter { !$0.isFavourite }
        // Once per body pass, not once per card. `ranked` needs it and runs
        // for every row, so a sixty-item pantry and thirty saved recipes was
        // eighteen hundred normalizations on every redraw — which every star
        // toggle causes.
        let pantry = model.items.filter { !$0.isOut }.map { PantryStore.normalize($0.name) }

        if starred.isEmpty && planned.isEmpty {
          EmptyStateCard(
            systemImage: "star",
            title: "Nothing saved",
            message: "Tap the star on any recipe and it is kept on this phone, signal or not."
          )
        }

        if !starred.isEmpty {
          section("Starred", color: Theme.amber, rows: starred, pantry: pantry)
        }
        if !planned.isEmpty {
          // Labelled apart from the starred ones because they behave
          // differently: a scheduled copy is kept only while the dish is on
          // the plan, and `SavedRecipeStore.prune` drops it when it comes off.
          // Somebody who thinks they starred it would lose it without warning.
          section("Kept for the plan", color: Theme.olive, rows: planned, pantry: pantry)
        }
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
    // The Recipes tab hides its own navigation bar. A screen pushed from it
    // has to ask for the bar back or it arrives with no way out.
    .toolbar(.visible, for: .navigationBar)
    .navigationDestination(item: $selected) { recipe in
      RecipeDetailView(recipe: recipe, model: model)
    }
  }

  private var subtitle: String {
    let count = saved.all().count
    guard count > 0 else { return "Recipes you star are kept here." }
    return "\(count) recipe\(count == 1 ? "" : "s"), kept on this phone."
  }

  private func section(
    _ title: String, color: Color, rows: [SavedRecipe], pantry: [String]
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .center, spacing: 8) {
        SectionLabel(title, color: color)
        Spacer(minLength: 8)
        Text("\(rows.count)")
          .font(.caption.weight(.bold).monospacedDigit())
          .foregroundStyle(color)
      }
      .frame(minHeight: 32)

      LazyVGrid(columns: RecipeGrid.columns, spacing: RecipeGrid.spacing) {
        ForEach(rows) { row in
          // Once per row. `ranked` walks the whole pantry, and calling it
          // again for the button's action doubled that bill on every redraw —
          // the same mistake the Saved section on the tab used to make.
          let recipe = ranked(row.detail, pantry: pantry)
          Button { selected = recipe } label: {
            RecipeGridCard(recipe: recipe, hasVideo: row.detail.youtubeURL != nil)
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  /// Scores a saved recipe against the pantry so its card reads like a browsed
  /// one. Cheap — the detail is already in hand, so there is no fetch.
  ///
  /// This came off `RecipesView`, which used to draw the saved list itself.
  /// The version there could short-circuit on a recipe already in the browse
  /// results; here there are none, so it always scores.
  ///
  /// The pantry is handed in rather than read here: `body` draws one of these
  /// per card, and working it out inside would be the whole pantry per row.
  private func ranked(_ detail: RecipeDetail, pantry: [String]) -> RankedRecipe {
    let score = PantryStore.shared.matchScore(for: detail.ingredients, pantry: pantry)
    let essential = PantryStore.shared.essentialScore(for: detail.ingredients, pantry: pantry)
    return RankedRecipe(
      id: detail.id,
      summary: RecipeSummary(id: detail.id, name: detail.name, thumbnailURL: detail.thumbnailURL),
      haveCount: score.have,
      totalCount: score.total,
      essentialHave: essential.have,
      essentialTotal: essential.total,
      dietConflicts: DietaryScreen.dietConflicts(detail, diets: HouseholdProfile.shared.activeDiets),
      // A field read off the copy already on disk — no fetch, and nothing
      // added to a body that redraws on every star toggle.
      minutes: detail.minutes)
  }
}
