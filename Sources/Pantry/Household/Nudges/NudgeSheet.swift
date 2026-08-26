import SwiftUI

/// "What's for dinner, and what are we missing?" — with a way to ask somebody
/// to pick one up.
///
/// The missing list is derived from the shared pantry, so every phone in the
/// household sees the same answer. Before the pantry synced this screen could
/// not have existed honestly: it would have shown one person's cupboard and
/// asked somebody else to act on it.
struct NudgeSheet: View {
  let meal: PlannedMeal

  @Environment(\.dismiss) private var dismiss
  @State private var missing: [RecipeIngredient] = []
  @State private var loading = true
  @State private var failed = false
  @State private var note = ""
  @State private var sent: Set<String> = []

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          VStack(alignment: .leading, spacing: 4) {
            Text(meal.recipeName)
              .font(.title2.weight(.bold))
              .foregroundStyle(Theme.ink)
            Text(subtitle)
              .font(.subheadline)
              .foregroundStyle(Theme.ink.opacity(0.55))
          }

          if loading {
            ProgressView().padding(.vertical, 24).frame(maxWidth: .infinity)
          } else if failed {
            EmptyStateCard(
              systemImage: "wifi.slash",
              title: "Couldn't load the recipe",
              message: "Cookery needs the ingredient list to work out what's missing.")
          } else if missing.isEmpty {
            EmptyStateCard(
              systemImage: "checkmark.circle",
              title: "Nothing missing",
              message: "The pantry covers everything this dish asks for.")
          } else {
            noteField
            VStack(alignment: .leading, spacing: 8) {
              SectionLabel("Missing from the pantry", color: Theme.terracotta)
              VStack(spacing: 0) {
                // Keyed by position, not name: a recipe can legitimately list
                // the same ingredient twice (salt for two steps), and duplicate
                // ForEach identities make row updates undefined. The list is
                // built once in `load()` and never reordered, so the offset is
                // stable.
                ForEach(Array(missing.enumerated()), id: \.offset) { index, ingredient in
                  row(ingredient)
                  if index < missing.count - 1 { Divider().overlay(Theme.rule) }
                }
              }
              .pantryCard()
            }
          }
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle("Need something?")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { dismiss() }
        }
      }
      .task { await load() }
    }
  }

  private var subtitle: String {
    guard let day = meal.day else { return "Serves \(meal.servings)" }
    return "\(day) · serves \(meal.servings)"
  }

  private var noteField: some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel("Add a note", color: Theme.sage)
      TextField("Optional — \"before 6pm\"", text: $note, axis: .vertical)
        .textFieldStyle(.pantry)
        .lineLimit(1...3)
    }
  }

  private func row(_ ingredient: RecipeIngredient) -> some View {
    let alreadySent = sent.contains(ingredient.name)
    return Button {
      NudgeStore.shared.raise(needing: ingredient.name, for: meal, note: note.nilIfEmpty)
      sent.insert(ingredient.name)
      // Permission is asked for here rather than at launch: this is the first
      // moment the user has shown they want notifications at all, and asking
      // before that is how an app gets a permanent "Don't Allow".
      Task { await HouseholdNudgeNotifier.requestAuthorizationIfNeeded() }
    } label: {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 1) {
          Text(ingredient.name)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.ink)
          if !ingredient.measure.isEmpty {
            Text(ingredient.measure)
              .font(.caption2)
              .foregroundStyle(Theme.ink.opacity(0.5))
          }
        }
        Spacer()
        if alreadySent {
          Label("Asked", systemImage: "checkmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.sage)
        } else {
          Label("Ask", systemImage: "bell.badge")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.terracotta)
        }
      }
      .padding(.vertical, 10)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(alreadySent)
  }

  private func load() async {
    loading = true
    defer { loading = false }
    guard let detail = try? await RecipeService.shared.detail(id: meal.recipeID) else {
      failed = true
      return
    }
    missing = Self.missing(from: detail.ingredients, pantry: PantryStore.shared.normalizedNames())
  }

  /// Which of a dish's ingredients the pantry does not cover.
  ///
  /// The same matching rule `PantryStore.matchScore` counts with, rather than
  /// a second one: a screen that disagreed with the pantry badge on the recipe
  /// row about what is missing would be worse than no screen.
  ///
  /// Pure and static so the rule is testable without a network or a file.
  nonisolated static func missing(
    from ingredients: [RecipeIngredient], pantry: [String]
  ) -> [RecipeIngredient] {
    ingredients.filter { ingredient in
      let name = ingredient.name.trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty else { return false }
      let normalized = PantryStore.normalize(name)
      return !pantry.contains {
        PantryStore.ingredientMatches(pantryItem: $0, recipeItem: normalized)
      }
    }
  }
}

/// What the household has been asked for, wherever the shopper is looking.
///
/// Lives beside the grocery list rather than on the plan: the person who can
/// act on a nudge is the one holding a basket, and the plan is where it was
/// raised, not where it lands.
struct NudgeBanner: View {
  var nudges: [UrgentRequest]
  var onAcknowledge: (UrgentRequest) -> Void
  var onResolve: (UrgentRequest) -> Void

  @State private var share = HouseholdShareStore.shared

  var body: some View {
    if !nudges.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("Needed now", color: Theme.terracotta)
        VStack(spacing: 0) {
          ForEach(Array(nudges.enumerated()), id: \.element.id) { index, nudge in
            row(nudge)
            if index < nudges.count - 1 { Divider().overlay(Theme.rule) }
          }
        }
        .pantryCard()
      }
    }
  }

  private func row(_ nudge: UrgentRequest) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "bell.badge.fill")
        .font(.caption)
        .foregroundStyle(Theme.terracotta)
      VStack(alignment: .leading, spacing: 1) {
        Text(nudge.displayName)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink)
        Text(caption(nudge))
          .font(.caption2)
          .foregroundStyle(Theme.ink.opacity(0.55))
      }
      Spacer()
      Button("I've got it") { onAcknowledge(nudge) }
        .font(.caption.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(Theme.sage)
      // A real button, because a swipe action here never appeared.
      //
      // `.swipeActions` only does anything on a row inside a `List`, and this
      // banner is a card in a `VStack` — SwiftUI ignores the modifier in
      // silence, so "Clear" was unreachable and a nudge nobody wanted to answer
      // could only be waited out until it expired.
      Button { onResolve(nudge) } label: {
        Image(systemName: "xmark.circle")
          .font(.footnote.weight(.semibold))
      }
      .buttonStyle(.plain)
      .foregroundStyle(Theme.ink.opacity(0.35))
      .accessibilityLabel("Clear this request")
    }
    .padding(.vertical, 10)
    .contentShape(Rectangle())
  }

  /// "Sam · for Tarka Dal · before 6pm". Whoever asked comes first, because
  /// the answer to "should I go out of my way for this" usually starts there.
  private func caption(_ nudge: UrgentRequest) -> String {
    var parts: [String] = []
    if let who = share.attribution(for: nudge.addedBy) { parts.append(who) }
    if !nudge.mealName.isEmpty { parts.append("for \(nudge.mealName)") }
    if let note = nudge.note, !note.isEmpty { parts.append(note) }
    return parts.isEmpty ? "Asked for" : parts.joined(separator: " · ")
  }
}
