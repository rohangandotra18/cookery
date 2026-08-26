import SwiftUI
import UIKit

struct RecipeDetailView: View {
  let recipe: RankedRecipe
  var model: PantryModel
  @State private var detail: RecipeDetail?
  /// Observed so the star redraws when the store changes underneath it.
  @Bindable private var saved = SavedRecipeStore.shared
  /// Names this cook to `PantryModel`, so the button below and the one at the
  /// end of the guided cook are one deduction rather than two.
  @State private var cookSession = UUID()
  @State private var cookedFeedback = 0
  @State private var people: Int
  /// Bound, not copied. Settings has the same "Lead with metric" toggle, saying
  /// the same thing and writing to the same persisted value; a view-local copy
  /// here made the two controls disagree and threw away every flip on pop.
  @State private var settings = HouseholdSettings.shared
  @State private var loadFailed = false
  /// The pantry's normalized names, read once per appearance for the
  /// have/haven't ticks — not once per body pass, which hit the disk.
  @State private var pantryNames: [String] = []
  /// The video thumbnail once it has been fetched and measured — nil when the
  /// video is gone. `videoThumbnailLoaded` separates "still fetching", which
  /// gets a placeholder, from "there is none", which gets nothing.
  /// See `YouTubeLink.image(for:)`.
  @State private var videoThumbnail: UIImage?
  @State private var videoThumbnailLoaded = false
  @Environment(\.openURL) private var openURL

  /// What the database says about this recipe beyond its text: the public
  /// score, what people liked and didn't, and this person's own rating.
  ///
  /// Loaded separately from `detail` and allowed to fail: the recipe is
  /// readable and cookable without it, and a kitchen with no signal should
  /// not lose the method because the rating endpoint timed out.
  @State private var catalogDetail: CatalogRecipeDetail?
  @State private var showingRating = false
  @State private var showingSignIn = false
  @State private var showingRatings = false
  @State private var account = AccountStore.shared

  /// `servings` is the figure the plan shopped for, when the screen was
  /// reached from a planned meal. A meal explicitly set to "Serves 6" opened
  /// a recipe scaled for the household size and shopped for six.
  init(recipe: RankedRecipe, model: PantryModel, servings: Int? = nil) {
    self.recipe = recipe
    self.model = model
    _people = State(
      initialValue: PantryModel.cookServings(
        planned: servings, householdSize: HouseholdSettings.shared.householdSize))
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        AsyncImage(url: recipe.summary.thumbnailURL) { phase in
          switch phase {
          case .success(let image):
            image.resizable().scaledToFill()
          default:
            Theme.rule
          }
        }
        .frame(height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Text(recipe.summary.name)
            .font(Theme.serif(30))
            .foregroundStyle(Theme.ink)
          Spacer(minLength: 0)
          if let detail { saveButton(detail) }
        }

        ratingRow

        if let detail { provenanceLine(detail) }

        if let detail { dietaryWarnings(detail) }

        portionControls(detail)

        if let detail {
          cookWithMe(detail)
          videoRow(detail)
          ingredientBlock(detail)
          methodBlock(detail)
          cookedButton(detail)
        } else if loadFailed {
          // The fetch can genuinely fail here — a planned meal whose
          // cached save never landed, opened in a kitchen with no
          // signal — and `.task` will not re-run for the same view identity,
          // so without this branch a failure is a spinner forever.
          VStack(spacing: 12) {
            Text("Couldn't load this recipe. Check your connection.")
              .font(.subheadline)
              .foregroundStyle(Theme.ink.opacity(0.7))
              .multilineTextAlignment(.center)
            Button("Try again") {
              Task { await load() }
            }
            .buttonStyle(.pantryPill)
          }
          .frame(maxWidth: .infinity)
          .padding(.top, 40)
        } else {
          ProgressView()
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .sensoryFeedback(.success, trigger: cookedFeedback)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .task {
      pantryNames = PantryStore.shared.normalizedNames()
      await load()
    }
  }

  private func load() async {
    loadFailed = false
    do {
      detail = try await RecipeService.shared.detail(id: recipe.id)
    } catch {
      loadFailed = true
    }
  }

  /// Keeps the whole recipe on the phone.
  ///
  /// Worth being precise about what the star does, because "favourite" usually
  /// means a bookmark: this writes the ingredients and the method to disk. A
  /// starred recipe opens with no spinner and reads the same in a kitchen with
  /// no signal, which is where recipes are actually read.
  private func saveButton(_ detail: RecipeDetail) -> some View {
    let isSaved = saved.isFavourite(detail.id)
    return Button {
      saved.toggleFavourite(detail)
    } label: {
      Image(systemName: isSaved ? "star.fill" : "star")
        .font(.body.weight(.semibold))
        .foregroundStyle(isSaved ? Theme.cream : Theme.terracotta)
        .frame(width: 44, height: 44)
        .background(isSaved ? Theme.terracotta : Theme.terracotta.opacity(0.12), in: Circle())
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(isSaved ? "Remove from saved recipes" : "Save this recipe to the device")
  }

  /// How far the recipe is being stretched or shrunk.
  ///
  /// It divides by what the recipe was written for, not by a fixed four:
  /// `baseServings` is the recipe's own yield when it states one, and only
  /// falls back to four when it does not. Doubling a recipe written for two
  /// used to halve it. Every amount on this screen — the measures, the
  /// numbers inside the method prose, the pantry deduction — comes off this
  /// one figure, so they can never disagree.
  private func scale(for detail: RecipeDetail) -> Double {
    Double(people) / detail.baseServings
  }

  /// Deducts what this screen actually displayed: the measures are rendered
  /// scaled to `people`, so the pantry must come down by the scaled amount.
  private func cookedButton(_ detail: RecipeDetail) -> some View {
    let button = model.cookButton(recipeID: detail.id, session: cookSession)
    return Button(button.title) {
      if model.cooked(detail, servings: people, session: cookSession) {
        cookedFeedback += 1
      }
    }
    .buttonStyle(PrimaryButtonStyle(tint: button.isDone ? Theme.sage : Theme.terracotta))
    .disabled(button.isDone)
  }

  /// Entry point to the guided cook, with the personalised time next to the
  /// nominal one.
  ///
  /// The corpus has no cook-time field, so the nominal figure is parsed out of
  /// the instruction prose by `RecipeTimeEstimator` — rough by construction.
  /// The second figure is what this user has actually taken on this dish (or on
  /// dishes like it), which is the number worth acting on once it exists.
  private func cookWithMe(_ detail: RecipeDetail) -> some View {
    let nominal = RecipeTimeEstimator.nominalMinutes(for: detail)
    let adjusted = CookTimingMemory.shared.adjustedMinutes(
      nominal: nominal.totalMinutes, recipeID: detail.id, category: detail.category)
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        IconBadge(systemImage: "clock.fill", tint: Theme.sage)
        VStack(alignment: .leading, spacing: 2) {
          Text(adjusted.copy)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.ink)
            .fixedSize(horizontal: false, vertical: true)
          if nominal.unattendedMinutes > 0 {
            Text("\(CookPlan.minutesText(nominal.activeMinutes)) of that is hands-on.")
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.5))
          } else if nominal.isRough {
            Text("The recipe does not give many times, so that is a guess.")
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.5))
          }
        }
        Spacer(minLength: 0)
      }
      NavigationLink {
        GuidedCookView(
          detail: detail, model: model, servings: people, cookSession: $cookSession)
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "text.book.closed.fill")
          Text("Cook with me")
        }
        .font(.headline)
        .foregroundStyle(Theme.cream)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(Theme.terracotta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      }
      .buttonStyle(.plain)
    }
    .pantryCard()
  }

  /// Cuisine and course, when the recipe carries them. Book-sourced recipes
  /// (Gutenberg, Wikibooks) fill `area` with a cuisine so the same dish from
  /// different traditions is tellable apart.
  private func provenanceLine(_ detail: RecipeDetail) -> some View {
    let parts = [detail.area, detail.category].filter { !$0.isEmpty }
    return Group {
      if !parts.isEmpty {
        Text(parts.joined(separator: " · "))
          .font(.subheadline)
          .foregroundStyle(Theme.sage)
      }
    }
  }

  /// Dietary warnings for this dish.
  ///
  /// An allergen line should be rare here — allergen recipes are filtered out
  /// of Cook and the planner — but a recipe reached directly (a saved plan,
  /// a deep link, or an allergy added after planning) still gets checked, and
  /// names who is affected.
  private func dietaryWarnings(_ detail: RecipeDetail) -> some View {
    let profile = HouseholdProfile.shared
    let allergenHits = DietaryScreen.allergenHits(detail.ingredients, profile: profile, title: detail.name)
    let conflicts = DietaryScreen.dietConflicts(detail.ingredients, profile: profile, title: detail.name)
    return Group {
      if !allergenHits.isEmpty || !conflicts.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(allergenHits, id: \.allergen) { hit in
            Label {
              Text(warningText(for: hit.allergen, people: hit.people))
                .font(.subheadline.weight(.medium))
            } icon: {
              Image(systemName: "exclamationmark.octagon.fill")
            }
            .foregroundStyle(.red)
          }
          if let label = DietaryScreen.conflictLabel(conflicts) {
            Label {
              Text("This dish is \(label).")
                .font(.subheadline)
            } icon: {
              Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(Theme.terracotta)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pantryCard()
      }
    }
  }

  private func warningText(for allergen: Allergen, people: [String]) -> String {
    let profile = HouseholdProfile.shared
    if let who = profile.affectedPhrase(for: allergen) {
      return "Contains \(allergen.title.lowercased()) — \(who) is allergic."
    }
    return "Contains \(allergen.title.lowercased())."
  }

  /// The stepper, what the recipe was written for, and which system of
  /// measures leads.
  ///
  /// `detail` is optional because this card is drawn while the recipe is still
  /// loading — the stepper is usable straight away — and only the yield line
  /// under it needs the recipe.
  private func portionControls(_ detail: RecipeDetail?) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        IconBadge(systemImage: "person.2.fill")
        Text("People")
        Spacer()
        Text("\(people)")
          .font(.body.weight(.semibold).monospacedDigit())
        Stepper("People", value: $people, in: 1...24)
          .labelsHidden()
      }
      if let detail {
        Text(yieldNote(detail))
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .fixedSize(horizontal: false, vertical: true)
      }
      Divider().overlay(Theme.rule)
      HStack(spacing: 12) {
        IconBadge(systemImage: "scalemass.fill")
        VStack(alignment: .leading, spacing: 2) {
          Text("Lead with metric")
          Text("Puts grams and millilitres first.")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.5))
        }
        Spacer(minLength: 12)
        Toggle("Lead with metric", isOn: $settings.convertToGrams)
          .labelsHidden()
          .tint(Theme.sage)
      }
    }
    .foregroundStyle(Theme.ink)
    .pantryCard()
  }

  /// Says what the amounts below are scaled from.
  ///
  /// A cook who can see the base trusts the arithmetic. When the recipe never
  /// stated a yield there is nothing to be precise about, so the line says
  /// that instead of implying a figure the source never gave.
  private func yieldNote(_ detail: RecipeDetail) -> String {
    guard let written = detail.servings else {
      return "This recipe does not say how many it feeds. The amounts are scaled from four, so treat them as a starting point."
    }
    if written == people {
      return "Written for \(written) — these are the recipe's own amounts."
    }
    return "Written for \(written). You are cooking for \(people)."
  }

  /// One ingredient line, ready to draw.
  ///
  /// Built once per body pass so the have/haven't test and the scaling
  /// arithmetic each run once per ingredient, not once per `Text`.
  private struct MeasureLine: Identifiable {
    let id: UUID
    /// The scaled name, not the recipe's own: a corpus row that puts its count
    /// in the name ("2 eggs", empty measure column) has to move with the
    /// stepper, or the name says two while the weight beside it says four.
    let name: String
    let have: Bool
    let measure: ScaledMeasure
  }

  private func ingredientBlock(_ detail: RecipeDetail) -> some View {
    // From `@State`, not the store: `normalizedNames()` reads and decodes
    // the whole pantry file, and this function runs on every body pass —
    // which every stepper tick and toggle causes. One disk read per
    // appearance is the most this screen should cost.
    let pantry = pantryNames
    let factor = scale(for: detail)
    let lines = detail.ingredients.map { ing in
      let scaled = IngredientMeasure.scaledMeasure(
        name: ing.name, measure: ing.measure, by: factor)
      return MeasureLine(
        id: ing.id,
        name: scaled.name,
        // Matched on the recipe's own name, never the scaled one. Whether you
        // have eggs cannot depend on how many the stepper is asking for.
        have: pantry.contains {
          PantryStore.ingredientMatches(pantryItem: $0, recipeItem: PantryStore.normalize(ing.name))
        },
        measure: scaled)
    }
    // Tests exactly what gets drawn. `metricText` also drops a metric figure
    // that is present but empty, so asking `isApproximate` directly printed
    // the footnote for rows whose column ended up saying nothing at all.
    let anyApproximate = lines.contains { metricText($0.measure)?.hasPrefix("about") == true }
    return VStack(alignment: .leading, spacing: 8) {
      Text("Ingredients")
        .font(.headline)
        .foregroundStyle(Theme.ink)
      ForEach(lines) { line in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Image(systemName: line.have ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(line.have ? Theme.sage : Theme.ink.opacity(0.3))
          Text(line.name)
          Spacer(minLength: 12)
          measureColumn(line.measure)
        }
        .font(.subheadline)
      }
      if anyApproximate {
        Text("An \"about\" figure is worked out from a typical weight, not from the recipe.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 2)
      }
    }
    .pantryCard()
  }

  /// The amount as the recipe writes it and the same amount in metric, one
  /// under the other.
  ///
  /// Both are shown by default because the cook with cups and the cook with
  /// scales are the same person on different days, and the old "Show in grams"
  /// toggle made you pick one and lose the other. `convertToGrams` now only
  /// decides which of the two is the big one. When the metric figure cannot be
  /// worked out at all — "to taste", "a pinch", "1 sprig" — there is just the
  /// one line, never an empty second one.
  @ViewBuilder
  private func measureColumn(_ measure: ScaledMeasure) -> some View {
    let metric = metricText(measure)
    let display = measure.display.trimmingCharacters(in: .whitespaces)
    // An ingredient the corpus gave no amount for still gets a line, so the
    // metric figure leads when there is nothing else to lead with rather than
    // leaving the column blank with a weight sitting under it.
    let leadMetric = metric != nil && (settings.convertToGrams || display.isEmpty)
    let primary = leadMetric ? (metric ?? display) : display
    let secondary: String? = leadMetric ? (display.isEmpty ? nil : display) : metric
    VStack(alignment: .trailing, spacing: 1) {
      Text(primary)
        .foregroundStyle(Theme.ink.opacity(0.65))
      if let secondary, !secondary.isEmpty, secondary != primary {
        Text(secondary)
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.4))
      }
    }
    .multilineTextAlignment(.trailing)
  }

  /// Marks the metric figures that were guessed rather than converted.
  ///
  /// "360 ml" from "1½ cups" is arithmetic. "300 g" from "2 onions" is the
  /// weight of a typical onion, and a cook weighing out a cake needs to know
  /// which of the two they are reading. The measures lane already writes
  /// "about" into some of them, so this only adds the word when it is missing.
  private func metricText(_ measure: ScaledMeasure) -> String? {
    guard let metric = measure.metric, !metric.isEmpty else { return nil }
    guard measure.isApproximate, !metric.lowercased().hasPrefix("about") else { return metric }
    return "about \(metric)"
  }

  /// The method, with the amounts written into the prose moved to match the
  /// stepper.
  ///
  /// Scaling the ingredient column alone was a trap: a recipe set to eight
  /// people listed 4 cups of flour at the top and still said "stir in 2 cups
  /// of flour" in step four, and the step is the one a cook follows.
  private func methodBlock(_ detail: RecipeDetail) -> some View {
    let factor = scale(for: detail)
    let steps = StepTextScaler.scaled(steps: detail.steps, by: factor)
    return VStack(alignment: .leading, spacing: 8) {
      Text("Method")
        .font(.headline)
        .foregroundStyle(Theme.ink)
      if factor != 1 {
        Text("The amounts in these steps are scaled for \(people) too.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
          .fixedSize(horizontal: false, vertical: true)
      }
      ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
        Text("\(index + 1). \(step)")
          .font(.body)
          .foregroundStyle(Theme.ink.opacity(0.85))
      }
    }
    .pantryCard()
  }

  /// The video, when the recipe has one.
  ///
  /// The link has been decoded since the first import and nothing in the app
  /// ever drew it. It sits under "Cook with me" and above the method because
  /// a cook who wants to watch wants to watch before they start reading.
  ///
  /// The picture is allowed to be missing. A good share of corpus rows point at
  /// a video that has since been taken down, and `img.youtube.com` does not
  /// 404 those: it answers 200 with a small grey placeholder, which any image
  /// loader treats as a perfectly good picture and stretches across 170pt —
  /// the broken-looking grey tile this is trying to avoid. So the thumbnail is
  /// fetched and measured rather than trusted, and a picture that fails the
  /// check collapses to the plain row underneath it.
  @ViewBuilder
  private func videoRow(_ detail: RecipeDetail) -> some View {
    if let url = detail.youtubeURL {
      Button {
        openURL(url)
      } label: {
        VStack(alignment: .leading, spacing: 12) {
          if let videoThumbnail {
            Image(uiImage: videoThumbnail)
              .resizable()
              .scaledToFill()
              .frame(maxWidth: .infinity)
              .frame(height: 170)
              .clipped()
              .overlay { playGlyph }
              .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
          } else if !videoThumbnailLoaded {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .fill(Theme.rule)
              .frame(height: 170)
          }
          HStack(spacing: 12) {
            IconBadge(systemImage: "play.rectangle.fill")
            VStack(alignment: .leading, spacing: 2) {
              Text("Watch \(detail.name)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.leading)
              Text("Opens in YouTube")
                .font(.caption)
                .foregroundStyle(Theme.ink.opacity(0.5))
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.forward")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(Theme.ink.opacity(0.35))
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pantryCard()
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Watch \(detail.name) on YouTube")
      .task(id: url) {
        videoThumbnail = await YouTubeLink.image(for: url)
        videoThumbnailLoaded = true
      }
    }
  }

  private var playGlyph: some View {
    ZStack {
      Circle()
        .fill(Theme.ink.opacity(0.55))
        .frame(width: 58, height: 58)
      Image(systemName: "play.fill")
        .font(.title2)
        .foregroundStyle(Theme.cream)
    }
  }
}

/// Reads the video id out of a YouTube link.
///
/// `RecipeDetail` used to carry a `youtubeThumbnail` that only understood
/// `?v=`, and the corpus is full of `youtu.be/ID` short links and a few
/// `/embed/ID` ones, which showed no picture at all. This replaced it, and
/// lives next to the only screen that draws a thumbnail.
private enum YouTubeLink {
  /// A live `hqdefault.jpg`. Anything smaller than this is the placeholder
  /// YouTube serves for a video that no longer exists.
  private static let liveThumbnailSize = CGSize(width: 480, height: 360)

  /// The thumbnail, fetched and checked for the dead-video placeholder.
  ///
  /// Returns nil when the video is gone, which a status code will not tell
  /// you: `img.youtube.com` answers a removed video's `hqdefault.jpg` with a
  /// 200 and a 120×90 grey square, and an image loader draws that stretched
  /// over the whole tile. The size is the tell, so measure it. Half of the
  /// live size is the cutoff — well clear of both 120×90 and 480×360, so it
  /// does not matter which of the two YouTube changes first.
  @MainActor
  static func image(for url: URL) async -> UIImage? {
    guard let source = thumbnail(for: url) else { return nil }
    guard let fetched = try? await URLSession.shared.data(from: source),
      let http = fetched.1 as? HTTPURLResponse, http.statusCode == 200,
      let image = UIImage(data: fetched.0)
    else { return nil }
    // A JPEG decodes at scale 1, so `size` here is the pixel size.
    guard image.size.width >= liveThumbnailSize.width / 2,
      image.size.height >= liveThumbnailSize.height / 2
    else { return nil }
    return image
  }

  static func thumbnail(for url: URL) -> URL? {
    guard let id = videoId(url) else { return nil }
    return URL(string: "https://img.youtube.com/vi/\(id)/hqdefault.jpg")
  }

  static func videoId(_ url: URL) -> String? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return nil
    }
    if let value = components.queryItems?.first(where: { $0.name == "v" })?.value,
      !value.isEmpty
    {
      return value
    }
    let parts = components.path.split(separator: "/").map(String.init)
    if let host = components.host, host.contains("youtu.be"), let first = parts.first,
      !first.isEmpty
    {
      return first
    }
    if let marker = parts.firstIndex(where: { $0 == "embed" || $0 == "shorts" || $0 == "v" }),
      parts.indices.contains(marker + 1)
    {
      return parts[marker + 1]
    }
    return nil
  }
}

// MARK: - Ratings

extension RecipeDetailView {
  /// The public score, what people said about it, and the button to add
  /// your own.
  ///
  /// Shown whether or not there are ratings yet: "nobody has rated this" is
  /// information, and it is also where the invitation to be the first one
  /// belongs.
  @ViewBuilder
  var ratingRow: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        RatingBadge(rating: catalogDetail?.rating, count: catalogDetail?.ratingCount ?? 0)
        if let count = catalogDetail?.ratingCount, count > 0 {
          Button("See what people said") { showingRatings = true }
            .font(.caption)
            .tint(Theme.sage)
        }
        Spacer(minLength: 0)
        Button {
          guard account.isSignedIn else {
            showingSignIn = true
            return
          }
          showingRating = true
        } label: {
          HStack(spacing: 5) {
            Image(systemName: catalogDetail?.myRating == nil ? "star" : "star.fill")
            Text(catalogDetail?.myRating == nil ? "Rate it" : "Your rating")
          }
          .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.bordered)
        .tint(Theme.terracotta)
      }
      if let aspects = catalogDetail?.aspects, !aspects.isEmpty {
        AspectTallyRow(aspects: aspects)
      }
      if account.needsVerification {
        Text("Confirm your email address to rate recipes.")
          .font(.caption)
          .foregroundStyle(Theme.terracotta)
      }
    }
    .task(id: recipe.id) {
      catalogDetail = try? await RecipeCatalog.shared.detail(recipe.id)
    }
    .sheet(isPresented: $showingRating) {
      RatingSheet(
        recipeId: recipe.id,
        recipeName: recipe.summary.name,
        existing: catalogDetail?.myRating
      ) { average, count in
        // Patch the header in place rather than refetching the whole body:
        // the only two things that changed are on the row above.
        catalogDetail?.rating = average
        catalogDetail?.ratingCount = count
        Task { catalogDetail = try? await RecipeCatalog.shared.detail(recipe.id) }
      }
    }
    .sheet(isPresented: $showingSignIn) { SignInView() }
    .sheet(isPresented: $showingRatings) {
      RatingListView(recipeId: recipe.id, recipeName: recipe.summary.name)
    }
  }
}

/// Everyone else's ratings of one recipe.
struct RatingListView: View {
  let recipeId: String
  let recipeName: String

  @Environment(\.dismiss) private var dismiss
  @State private var ratings = RatingStore.shared
  @State private var rows: [PublicRating] = []
  @State private var loading = true

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          if loading {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
          } else if rows.isEmpty {
            Text("Nobody has rated this yet.")
              .font(.subheadline)
              .foregroundStyle(Theme.ink.opacity(0.45))
              .frame(maxWidth: .infinity)
              .padding(.top, 40)
          }
          ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 8) {
              HStack(spacing: 8) {
                Text(row.name).font(.subheadline.weight(.medium))
                HStack(spacing: 1) {
                  ForEach(1...5, id: \.self) { value in
                    Image(systemName: value <= row.score ? "star.fill" : "star")
                      .font(.system(size: 10))
                      .foregroundStyle(Theme.terracotta)
                  }
                }
                Spacer()
                if let again = row.wouldCookAgain {
                  Image(systemName: again ? "arrow.clockwise.circle.fill" : "xmark.circle")
                    .foregroundStyle(again ? Theme.sage : Theme.ink.opacity(0.3))
                    .accessibilityLabel(again ? "Would cook again" : "Would not cook again")
                }
              }
              if !row.liked.isEmpty || !row.disliked.isEmpty {
                FlowRow(spacing: 5) {
                  ForEach(row.liked, id: \.self) { slug in
                    tag(ratings.title(of: slug), tint: Theme.sage, up: true)
                  }
                  ForEach(row.disliked, id: \.self) { slug in
                    tag(ratings.title(of: slug), tint: Theme.terracotta, up: false)
                  }
                }
              }
              if !row.note.isEmpty {
                Text(row.note).font(.footnote).foregroundStyle(Theme.ink.opacity(0.75))
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.cream, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
          }
        }
        .padding(20)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle(recipeName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .task {
        await ratings.loadAspects()
        rows = await ratings.ratings(for: recipeId)
        loading = false
      }
    }
  }

  private func tag(_ title: String, tint: Color, up: Bool) -> some View {
    HStack(spacing: 3) {
      Image(systemName: up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
        .font(.system(size: 8))
      Text(title).font(.caption2)
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 4)
    .background(tint.opacity(0.12), in: Capsule())
    .foregroundStyle(tint)
  }
}
