import SwiftUI

/// Sheet for choosing a recipe to plan. Searches the corpus and browses by
/// course — the catalogue's own vocabulary, the same one the Recipes tab
/// filters by, so there is one taxonomy in the app rather than a second
/// hardcoded list here. Both paths go through `RecipeService`'s screened
/// helpers, so a recipe containing a household allergen never appears here
/// at all.
struct RecipePickerView: View {
  /// Shown in the title: "Add to Wednesday" vs plain "Add a meal".
  var day: String?
  var onPick: (RankedRecipe) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var catalog = RecipeCatalog.shared
  @State private var query = ""
  /// The selected course's slug. Nil until the facet list has arrived, at
  /// which point the first course is selected.
  @State private var course: String?
  @State private var results: [RankedRecipe] = []
  @State private var loading = false
  /// True when the last load could not reach the recipe library. Kept apart
  /// from an empty `results`: "nothing fits the allergies" and "no signal"
  /// need different sentences, and the first one is alarming when untrue.
  @State private var unreachable = false
  /// The one in-flight load. Every search and category fetch runs inside this
  /// task so that starting a new load cancels the old one — otherwise
  /// `results` is last-writer-wins on completion order, and a slow category
  /// fetch can land after a fast one and show the wrong rows.
  @State private var loadTask: Task<Void, Never>?

  private var title: String {
    if let day, let long = Self.longDayNames[day] { return "Add to \(long)" }
    return "Add a meal"
  }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        searchField
        categoryStrip
        Divider().overlay(Theme.rule)
        content
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
      .task {
        loadTask?.cancel()
        loadTask = Task { await loadBrowse() }
      }
      .onDisappear { loadTask?.cancel() }
    }
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(Theme.ink.opacity(0.4))
      TextField("Search 14,000 recipes", text: $query)
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .submitLabel(.search)
        .onSubmit { runSearch() }
        .onChange(of: query) { _, _ in debounceSearch() }
      if !query.isEmpty {
        Button {
          // Clearing the query fires `onChange`, whose empty-text branch
          // reloads the category through `loadTask`. Starting a second load
          // here would only race it.
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(Theme.ink.opacity(0.3))
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        .stroke(Theme.rule, lineWidth: 1)
    )
    .padding(.horizontal, Theme.margin)
    .padding(.top, 12)
  }

  /// The course categories, straight from the catalogue's facet list — the
  /// strip is empty (and hidden) until `loadBrowse` has fetched them, or
  /// forever if they are unreachable, which the content area explains.
  @ViewBuilder
  private var categoryStrip: some View {
    let courses = catalog.categories(in: "course")
    if !courses.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(courses) { entry in
            // Before the first load has picked a course, the first chip is
            // shown selected — it is the one `loadBrowse` is about to pick.
            let selected = (course ?? courses.first?.slug) == entry.slug && query.isEmpty
            Button {
              course = entry.slug
              query = ""
              loadTask?.cancel()
              loadTask = Task { await loadBrowse() }
            } label: {
              Text(entry.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(selected ? Theme.cream : Theme.ink.opacity(0.7))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(selected ? Theme.olive : Theme.cream, in: Capsule())
                .overlay(Capsule().stroke(Theme.rule, lineWidth: selected ? 0 : 1))
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 12)
      }
    }
  }

  @ViewBuilder
  private var content: some View {
    if loading && results.isEmpty {
      VStack(spacing: 10) {
        ProgressView().tint(Theme.olive)
        Text("Finding recipes…")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if unreachable && results.isEmpty {
      VStack(spacing: 8) {
        EmptyStateCard(
          systemImage: "wifi.slash",
          title: "Recipes are out of reach",
          message: "The recipe library didn’t answer. Check your connection and try again."
        ) {
          Button("Try again") { retry() }
            .buttonStyle(.pantryPill)
        }
        .padding(.horizontal, Theme.margin)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .padding(.top, 24)
    } else if results.isEmpty {
      VStack(spacing: 8) {
        EmptyStateCard(
          systemImage: "magnifyingglass",
          title: "Nothing found",
          message: query.isEmpty
            ? "No recipes in this category fit the household's allergies."
            : "No recipes match “\(query)” that fit the household's allergies."
        )
        .padding(.horizontal, Theme.margin)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .padding(.top, 24)
    } else {
      ScrollView {
        LazyVStack(spacing: 10) {
          ForEach(results) { recipe in
            Button {
              onPick(recipe)
              dismiss()
            } label: {
              PickerRow(recipe: recipe)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.vertical, 14)
      }
    }
  }

  // MARK: - Loading

  private func debounceSearch() {
    loadTask?.cancel()
    let text = query.trimmingCharacters(in: .whitespaces)
    guard text.count >= 2 else {
      // An emptied query means the category strip is what's selected again.
      // This branch also runs after the clear button and the pill taps set
      // `query = ""`, and — because `onChange` fires after their action
      // closures — it must reload here rather than merely cancel, or it
      // would kill the load those actions just started and put nothing in
      // its place.
      if text.isEmpty {
        loadTask = Task { await loadBrowse() }
      }
      return
    }
    loadTask = Task {
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled else { return }
      await performSearch(text)
    }
  }

  private func runSearch() {
    loadTask?.cancel()
    let text = query.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return }
    loadTask = Task { await performSearch(text) }
  }

  private func performSearch(_ text: String) async {
    loading = true
    defer { loading = false }
    let found = await RecipeService.shared.screenedSearch(query: text)
    // A cancelled load drops its result: something newer owns `results` now.
    guard !Task.isCancelled else { return }
    unreachable = found == nil
    results = found ?? []
  }

  /// Loads the selected course, fetching the course vocabulary first if
  /// this is the first browse of the session. Facets answer from memory
  /// after that, and from disk when the network cannot be reached, so the
  /// await is only ever slow once.
  private func loadBrowse() async {
    guard query.isEmpty else { return }
    loading = true
    defer { loading = false }
    await catalog.loadFacets()
    guard !Task.isCancelled else { return }
    guard let slug = course ?? catalog.categories(in: "course").first?.slug else {
      // No vocabulary at all: the facet list itself was unreachable, and
      // there is nothing to browse until it isn't. Retry re-asks.
      unreachable = true
      results = []
      return
    }
    course = slug
    let found = await RecipeService.shared.screenedCourse(slug)
    guard !Task.isCancelled else { return }
    unreachable = found == nil
    results = found ?? []
  }

  private func retry() {
    loadTask?.cancel()
    let text = query.trimmingCharacters(in: .whitespaces)
    loadTask = Task {
      if text.isEmpty {
        await loadBrowse()
      } else {
        await performSearch(text)
      }
    }
  }

  private static let longDayNames = [
    "Mon": "Monday", "Tue": "Tuesday", "Wed": "Wednesday", "Thu": "Thursday",
    "Fri": "Friday", "Sat": "Saturday", "Sun": "Sunday",
  ]
}

/// Compact recipe row for the picker: thumbnail, name, pantry coverage,
/// and a diet badge when the dish clashes with a household preference.
struct PickerRow: View {
  let recipe: RankedRecipe

  var body: some View {
    HStack(spacing: 12) {
      AsyncImage(url: recipe.summary.thumbnailURL) { phase in
        switch phase {
        case .success(let image): image.resizable().scaledToFill()
        default: Theme.rule
        }
      }
      .frame(width: 52, height: 52)
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

      VStack(alignment: .leading, spacing: 3) {
        Text(recipe.summary.name)
          .font(.body.weight(.medium))
          .foregroundStyle(Theme.ink)
          .multilineTextAlignment(.leading)
          .lineLimit(2)
        // The time joins the ingredient count on one caption line rather than
        // becoming a second badge row: the picker is a compact list read top
        // to bottom, and a pill under every row makes each one taller.
        if recipe.totalCount > 0 || recipe.timeLabel != nil {
          HStack(spacing: 5) {
            if recipe.totalCount > 0 {
              Text("\(recipe.haveCount) of \(recipe.totalCount) ingredients on hand")
                .foregroundStyle(recipe.badgeColor)
            }
            if let time = recipe.timeLabel {
              if recipe.totalCount > 0 {
                Text("·").foregroundStyle(Theme.ink.opacity(0.3))
              }
              Text(time).foregroundStyle(Theme.ink.opacity(0.55))
            }
          }
          .font(.caption)
        }
        if let warning = recipe.dietWarning {
          DietBadge(text: warning)
        }
      }
      Spacer(minLength: 4)
      Image(systemName: "plus.circle.fill")
        .font(.title3)
        .foregroundStyle(Theme.olive)
    }
    .pantryCard()
  }
}
