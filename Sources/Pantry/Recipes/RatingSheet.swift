import SwiftUI

/// Rate a recipe: a score, then what you liked and what you didn't.
///
/// The two aspect rows are the point. A star average says a recipe is a
/// 3.8; it cannot say the 3.8 is "everyone loves the taste and nobody
/// finishes it in the time it claims". Tapping a chip in the top row is
/// praise, the bottom row is a complaint, and an aspect that only makes
/// sense one way ("bland", "quick") appears in only one of them.
struct RatingSheet: View {
  let recipeId: String
  let recipeName: String
  /// The existing rating, when this person has rated it before.
  var existing: MyRating?
  /// Called with the recipe's new average and count so the detail screen
  /// can update without refetching the whole body.
  var onSaved: ((Double?, Int) -> Void)?

  @Environment(\.dismiss) private var dismiss
  @State private var ratings = RatingStore.shared
  @State private var account = AccountStore.shared
  @State private var score = 4
  @State private var liked: Set<String> = []
  @State private var disliked: Set<String> = []
  @State private var note = ""
  @State private var wouldCookAgain: Bool?
  @State private var isSaving = false
  @State private var errorMessage: String?

  private let columns = [GridItem(.adaptive(minimum: 108), spacing: 8)]

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          stars
          aspectSection(
            title: "What was good?", tint: Theme.sage,
            available: ratings.aspects.filter(\.canLike), selection: $liked, opposite: $disliked)
          aspectSection(
            title: "What wasn't?", tint: Theme.terracotta,
            available: ratings.aspects.filter(\.canDislike), selection: $disliked, opposite: $liked)
          cookAgain
          noteField
          if let errorMessage {
            Text(errorMessage).font(.footnote).foregroundStyle(Theme.terracotta)
          }
        }
        .padding(20)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle(recipeName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(existing == nil ? "Post" : "Update") { save() }
            .disabled(isSaving)
            .fontWeight(.semibold)
        }
      }
      .task {
        await ratings.loadAspects()
        if let existing {
          score = existing.score
          liked = Set(existing.liked)
          disliked = Set(existing.disliked)
          note = existing.note
          wouldCookAgain = existing.wouldCookAgain
        }
      }
    }
  }

  private var stars: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("Your rating")
      HStack(spacing: 8) {
        ForEach(1...5, id: \.self) { value in
          Button {
            score = value
          } label: {
            Image(systemName: value <= score ? "star.fill" : "star")
              .font(.title)
              .foregroundStyle(value <= score ? Theme.terracotta : Theme.ink.opacity(0.25))
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(value) star\(value == 1 ? "" : "s")")
        }
        Spacer()
        Text(scoreWord).font(.subheadline).foregroundStyle(Theme.ink.opacity(0.6))
      }
      Text("Ratings are public and show your name. They change where this recipe sits for everyone.")
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.5))
    }
  }

  private var scoreWord: String {
    switch score {
    case 1: "Didn't work"
    case 2: "Not again"
    case 3: "Fine"
    case 4: "Good"
    default: "Excellent"
    }
  }

  @ViewBuilder
  private func aspectSection(
    title: String, tint: Color, available: [RatingAspect],
    selection: Binding<Set<String>>, opposite: Binding<Set<String>>
  ) -> some View {
    if !available.isEmpty {
      VStack(alignment: .leading, spacing: 10) {
        SectionLabel(title, color: tint)
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
          ForEach(available) { aspect in
            let isOn = selection.wrappedValue.contains(aspect.slug)
            Button {
              if isOn {
                selection.wrappedValue.remove(aspect.slug)
              } else {
                selection.wrappedValue.insert(aspect.slug)
                // The same aspect cannot be both. Clearing the other side
                // here means the person sees the contradiction resolve
                // rather than the server silently resolving it for them.
                opposite.wrappedValue.remove(aspect.slug)
              }
            } label: {
              Text(aspect.title)
                .font(.footnote.weight(isOn ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                  isOn ? tint.opacity(0.18) : Theme.cream,
                  in: Capsule())
                .overlay(Capsule().stroke(isOn ? tint : Theme.rule, lineWidth: 1))
                .foregroundStyle(isOn ? tint : Theme.ink.opacity(0.75))
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
  }

  private var cookAgain: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("Would you cook it again?")
      HStack(spacing: 10) {
        choice("Yes", value: true, tint: Theme.sage)
        choice("No", value: false, tint: Theme.terracotta)
        if wouldCookAgain != nil {
          Button("Clear") { wouldCookAgain = nil }
            .font(.footnote)
            .tint(Theme.ink.opacity(0.5))
        }
      }
    }
  }

  private func choice(_ title: String, value: Bool, tint: Color) -> some View {
    let isOn = wouldCookAgain == value
    return Button { wouldCookAgain = value } label: {
      Text(title)
        .font(.subheadline.weight(isOn ? .semibold : .regular))
        .padding(.horizontal, 22)
        .padding(.vertical, 9)
        .background(isOn ? tint.opacity(0.18) : Theme.cream, in: Capsule())
        .overlay(Capsule().stroke(isOn ? tint : Theme.rule, lineWidth: 1))
        .foregroundStyle(isOn ? tint : Theme.ink.opacity(0.75))
    }
    .buttonStyle(.plain)
  }

  private var noteField: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Anything else?")
      TextField("What you'd change, what you served it with…", text: $note, axis: .vertical)
        .lineLimit(3...6)
        .padding(12)
        .background(Theme.cream, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

  private func save() {
    isSaving = true
    errorMessage = nil
    Task {
      defer { isSaving = false }
      do {
        let result = try await ratings.rate(
          recipeId, score: score, liked: Array(liked).sorted(),
          disliked: Array(disliked).sorted(), note: note, wouldCookAgain: wouldCookAgain)
        onSaved?(result.average, result.count)
        dismiss()
      } catch {
        errorMessage = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      }
    }
  }
}

/// The compact summary a recipe card or detail header shows.
struct RatingBadge: View {
  let rating: Double?
  let count: Int
  var compact = false

  var body: some View {
    if let rating, count > 0 {
      HStack(spacing: 3) {
        Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.terracotta)
        Text(String(format: "%.1f", rating)).font(.caption.weight(.medium))
        if !compact {
          Text("(\(count))").font(.caption).foregroundStyle(Theme.ink.opacity(0.45))
        }
      }
    } else if !compact {
      Text("Not rated yet").font(.caption).foregroundStyle(Theme.ink.opacity(0.4))
    }
  }
}

/// "34 people called this quick, 6 called it bland."
struct AspectTallyRow: View {
  let aspects: [CatalogAspectTally]
  @State private var ratings = RatingStore.shared

  var body: some View {
    if !aspects.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("What people said")
        FlowRow(spacing: 6) {
          ForEach(aspects.sorted { ($0.liked + $0.disliked) > ($1.liked + $1.disliked) }, id: \.aspect) { tally in
            // The louder side wins the chip. Showing both counts for one
            // aspect makes a row nobody can read at a glance; the detail is
            // in the ratings list below.
            let positive = tally.liked >= tally.disliked
            let count = max(tally.liked, tally.disliked)
            if count > 0 {
              HStack(spacing: 4) {
                Image(systemName: positive ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                  .font(.system(size: 9))
                Text(ratings.title(of: tally.aspect)).font(.caption)
                Text("\(count)").font(.caption.weight(.semibold))
              }
              .padding(.horizontal, 9)
              .padding(.vertical, 5)
              .background(
                (positive ? Theme.sage : Theme.terracotta).opacity(0.12), in: Capsule())
              .foregroundStyle(positive ? Theme.sage : Theme.terracotta)
            }
          }
        }
      }
      .task { await ratings.loadAspects() }
    }
  }
}
