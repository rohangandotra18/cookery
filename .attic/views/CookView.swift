import SwiftUI

struct CookView: View {
  var model: PantryModel
  @State private var ranked: [RankedRecipe] = []
  @State private var suggestion: String?
  @State private var isLoading = false
  @State private var selected: RankedRecipe?
  /// Per-recipe time labels, filled in after ranking. Keyed by recipe id.
  @State private var timeLabels: [String: String] = [:]
  @Bindable private var saved = SavedRecipeStore.shared

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          PageHeader("Cook", subtitle: "Ranked by what’s on hand. Expiring food first.")
          if let suggestion, hasFood {
            Text(suggestion)
              .font(Theme.serif(20, weight: .regular, relativeTo: .title3))
              .foregroundStyle(Theme.ink)
              .frame(maxWidth: .infinity, alignment: .leading)
              .pantryCard()
          }
          savedSection

          if isLoading && ranked.isEmpty {
            HStack(spacing: 10) {
              ProgressView().tint(Theme.terracotta)
              Text("Matching recipes…")
                .font(.subheadline)
                .foregroundStyle(Theme.ink.opacity(0.6))
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
          } else if !hasFood {
            EmptyStateCard(
              systemImage: "frying.pan",
              title: "Nothing to cook yet",
              message: "Add food to the pantry and recipes will rank themselves."
            )
          } else if ranked.isEmpty {
            // Food on the shelves but zero ranked rows means the library never
            // answered: ranking falls back to the whole corpus before giving
            // up, so a reachable Worker always yields something to show.
            EmptyStateCard(
              systemImage: "wifi.slash",
              title: "Recipes are out of reach",
              message: "The recipe library didn’t answer. Check your connection and pull down to retry."
            )
          } else {
            ForEach(sections, id: \.title) { section in
              if !section.rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                  SectionLabel(section.title, color: section.color)
                  ForEach(section.rows) { row in
                    Button {
                      selected = row
                    } label: {
                      CookRow(recipe: row, timeLabel: timeLabels[row.id])
                    }
                    .buttonStyle(.plain)
                  }
                }
              }
            }
          }
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      .navigationDestination(item: $selected) { recipe in
        RecipeDetailView(recipe: recipe, model: model)
      }
      .task { await refresh() }
      .refreshable { await refresh() }
    }
  }

  private var hasFood: Bool {
    model.items.contains { !$0.isOut }
  }

  /// Recipes the user starred, drawn straight off the disk.
  ///
  /// Above the ranked list on purpose, and it renders before anything has been
  /// fetched — these are the only rows on this screen that need no network at
  /// all, so they are what the user sees while the rest is still arriving, and
  /// all they see on a phone with no signal.
  @ViewBuilder
  private var savedSection: some View {
    let favourites = saved.favourites()
    if !favourites.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          SectionLabel("Saved", color: Theme.terracotta)
          Image(systemName: "arrow.down.circle.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.terracotta.opacity(0.6))
            .accessibilityLabel("Kept on this device")
        }
        ForEach(favourites) { row in
          Button {
            selected = savedRanked(row.detail)
          } label: {
            CookRow(recipe: savedRanked(row.detail), timeLabel: timeLabels[row.detail.id])
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  /// Scores a saved recipe against the pantry so its row reads the same as a
  /// ranked one. Cheap — the detail is already in hand, so there is no fetch.
  private func savedRanked(_ detail: RecipeDetail) -> RankedRecipe {
    if let existing = ranked.first(where: { $0.id == detail.id }) { return existing }
    let pantry = model.items.filter { !$0.isOut }.map { PantryStore.normalize($0.name) }
    let score = PantryStore.shared.matchScore(for: detail.ingredients, pantry: pantry)
    let essential = PantryStore.shared.essentialScore(for: detail.ingredients, pantry: pantry)
    return RankedRecipe(
      id: detail.id,
      summary: RecipeSummary(
        id: detail.id, name: detail.name, thumbnailURL: detail.thumbnailURL),
      haveCount: score.have,
      totalCount: score.total,
      essentialHave: essential.have,
      essentialTotal: essential.total,
      dietConflicts: DietaryScreen.dietConflicts(detail, diets: HouseholdProfile.shared.diets))
  }

  private var sections: [(title: String, color: Color, rows: [RankedRecipe])] {
    // Starred recipes already have their own section at the top. Listing them
    // again under "Ready now" makes the screen look like it is repeating
    // itself, and the duplicate row is the one the user is least likely to
    // want to tap.
    let rows = ranked.filter { !saved.isFavourite($0.id) }
    return [
      ("Ready now", Theme.sage, rows.filter(\.canMake)),
      ("Almost", Theme.terracotta, rows.filter { $0.tier == 1 }),
      ("Need more", Theme.ink.opacity(0.45), rows.filter { $0.tier == 2 }),
    ]
  }

  private func refresh() async {
    isLoading = true
    defer { isLoading = false }
    model.reload()
    let pantry = model.items
    let names = pantry.filter { !$0.isOut }.map(\.name)
    let fresh = await RecipeService.shared.rankedForPantry(pantry)
    guard !Task.isCancelled else { return }
    ranked = fresh
    // Recomputed every time rather than only when the pantry's *names* change.
    // The old key was the item names alone, so a headline naming a dish stayed
    // on screen after the ranking that produced it had moved on — an expiry
    // date passing, an allergy added in Settings, or a recipe dropping out
    // changes the right answer without changing a single item name, and the
    // card went on recommending yesterday's dinner. It costs one pass over a
    // list already in memory.
    suggestion = localSuggestion(names: names, recipes: ranked)
    await refreshTimes(ranked + saved.favourites().map { savedRanked($0.detail) })
  }

  /// Fills in "45 min" / "55 min for you" for each row.
  ///
  /// Only for rows that finished ranking: ranking already fetched and cached
  /// every one of those details, so this is a walk over memory rather than a
  /// second burst of requests. Rows still loading are skipped precisely because
  /// their detail is the thing that failed.
  ///
  /// A rough estimate with no personal evidence behind it is left off the row
  /// entirely. "About 12 min" on a braise, parsed out of a recipe that never
  /// gave a time, is worse than no number at all.
  private func refreshTimes(_ recipes: [RankedRecipe]) async {
    // One batched resolve rather than an `await` per row. Ranking has already
    // banked every one of these, so this is a walk over memory — but going
    // through `details(ids:)` means a saved recipe that ranking never saw is
    // resolved here too, in one request rather than one per row.
    let details = await RecipeService.shared.details(
      ids: recipes.filter { !$0.isLoading }.map(\.id))
    guard !Task.isCancelled else { return }
    var labels: [String: String] = [:]
    for detail in details {
      let nominal = RecipeTimeEstimator.nominalMinutes(for: detail)
      guard nominal.totalMinutes > 0 else { continue }
      let adjusted = CookTimingMemory.shared.adjustedMinutes(
        nominal: nominal.totalMinutes, recipeID: detail.id, category: detail.category)
      guard adjusted.isMeaningful || !nominal.isRough else { continue }
      labels[detail.id] = adjusted.shortLabel
    }
    timeLabels = labels
  }

  private func localSuggestion(names: [String], recipes: [RankedRecipe]) -> String? {
    if let ready = recipes.first(where: \.canMake) {
      if ready.prefersExpiring {
        return "Cook \(ready.summary.name) tonight. It uses food that should go first."
      }
      return "Cook \(ready.summary.name) tonight. You already have everything."
    }
    if let almost = recipes.first(where: { $0.tier == 1 }) {
      return "You’re close on \(almost.summary.name) — \(almost.haveCount) of \(almost.totalCount) ingredients are in the pantry."
    }
    if names.isEmpty || recipes.isEmpty { return nil }
    return "Stock a few more staples and Cook will rank dinners from what’s on the shelf."
  }
}

struct CookRow: View {
  let recipe: RankedRecipe
  /// "45 min", or "55 min for you" once the coach has learned this user's pace.
  var timeLabel: String? = nil

  var body: some View {
    HStack(spacing: 12) {
      AsyncImage(url: recipe.summary.thumbnailURL) { phase in
        switch phase {
        case .success(let image):
          image.resizable().scaledToFill()
        default:
          Theme.rule
        }
      }
      .frame(width: 64, height: 64)
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      VStack(alignment: .leading, spacing: 4) {
        Text(recipe.summary.name)
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.ink)
          .multilineTextAlignment(.leading)
        if recipe.isLoading {
          Text("Checking ingredients…")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.5))
        } else {
          Text(
            recipe.prefersExpiring
              ? "\(recipe.haveCount) of \(recipe.totalCount) · uses food that expires soon"
              : "\(recipe.haveCount) of \(recipe.totalCount) ingredients"
          )
          .font(.caption)
          .foregroundStyle(recipe.badgeColor)
        }
        HStack(spacing: 6) {
          if let timeLabel {
            HStack(spacing: 4) {
              Image(systemName: "clock")
                .font(.system(size: 9, weight: .semibold))
              Text(timeLabel)
                .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(Theme.sage)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.sage.opacity(0.12), in: Capsule())
          }
          if let warning = recipe.dietWarning {
            DietBadge(text: warning)
          }
        }
      }
      Spacer()
    }
    .pantryCard()
  }
}

/// Amber pill marking a recipe that clashes with a household diet. Advisory
/// only — allergen recipes are filtered out rather than badged.
struct DietBadge: View {
  let text: String

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 9, weight: .semibold))
      Text(text)
        .font(.caption2.weight(.semibold))
    }
    .foregroundStyle(Theme.terracotta)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(Theme.terracotta.opacity(0.12), in: Capsule())
  }
}
