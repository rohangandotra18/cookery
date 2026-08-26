import SwiftUI

/// A cluster of people whose ratings look alike.
struct TasteGroup: Codable, Identifiable, Hashable, Sendable {
  var id: Int
  var label: String
  var summary: String
  var memberCount: Int
  var affinity: Double
}

/// One axis of a taste vector, in words.
struct TasteAxis: Codable, Hashable, Sendable {
  var axis: String
  var weight: Double

  /// "course:vegan" -> ("Vegan", positive). "disliked:fussy" -> ("Fussy", negative).
  var readable: (title: String, positive: Bool) {
    let parts = axis.split(separator: ":", maxSplits: 1).map(String.init)
    let slug = parts.count > 1 ? parts[1] : axis
    let title = slug.replacingOccurrences(of: "-", with: " ").capitalized
    // A "disliked:" axis is a complaint however its weight leans, and a
    // positive weight on it means "this person complains about this a lot".
    if parts.first == "disliked" { return (title, false) }
    return (title, weight > 0)
  }
}

struct TasteProfile: Codable, Sendable {
  struct Description: Codable, Sendable {
    var label: String
    var summary: String
  }
  var ratingCount: Int
  /// How many more ratings before this person can be grouped.
  var needsMore: Int
  var profile: Description
  var strongest: [TasteAxis]
  var groups: [TasteGroup]
}

/// A recipe recommended because people with similar taste rated it well.
struct RecommendedRecipe: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var name: String
  var thumbUrl: String?
  var course: String
  var cuisine: String
  var minutes: Int?
  var rating: Double?
  var ratingCount: Int
  var groupScore: Double?
  var groupRatings: Int?
}

/// Taste groups: people grouped by what they are likely to like.
///
/// The server builds one vector per person out of what they rated — the
/// recipe's course, cuisine, diet, method and time, plus the aspects they
/// picked, each weighted by how many stars they gave — and clusters those.
/// A five-star rating pushes those axes up, a one-star pushes them down,
/// and three stars is treated as no evidence at all.
///
/// Nothing here is a black box. A person's group has a name made of the
/// things it actually rates highly, and the profile screen shows the axes
/// that made it, so "you are in the quick vegetarian crowd" is a claim the
/// data supports rather than a number.
@MainActor
@Observable
final class TasteStore {
  static let shared = TasteStore()
  private init() {}

  private(set) var profile: TasteProfile?
  private(set) var recommendations: [RecommendedRecipe] = []
  private(set) var basis: String = ""
  private(set) var isLoading = false

  private struct RecommendationsResponse: Decodable {
    var basis: String
    var recipes: [RecommendedRecipe]
  }

  func load(force: Bool = false) async {
    guard let token = AccountStore.shared.sessionToken else { return }
    guard force || profile == nil, !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    profile = try? await PantryAPI.send("GET", "/v2/me/taste", token: token, as: TasteProfile.self)
    if let response = try? await PantryAPI.send(
      "GET", "/v2/me/recommendations", token: token, as: RecommendationsResponse.self)
    {
      recommendations = response.recipes
      basis = response.basis
    }
  }
}

struct TasteProfileView: View {
  @State private var taste = TasteStore.shared
  @State private var account = AccountStore.shared
  var onOpenRecipe: ((String) -> Void)?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        if !account.isSignedIn {
          signedOutCard
        } else if let profile = taste.profile {
          summary(profile)
          if !profile.groups.isEmpty { groupsSection(profile.groups) }
          if !profile.strongest.isEmpty { axesSection(profile.strongest) }
        }
        if !taste.recommendations.isEmpty { recommendationsSection }
      }
      .padding(20)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Your taste")
    .navigationBarTitleDisplayMode(.inline)
    .task { await taste.load() }
    .refreshable { await taste.load(force: true) }
  }

  private var signedOutCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Sign in to build a taste profile").font(.headline)
      Text("Rate a few recipes and Cookery groups you with people who rate the same way, then shows you what they liked that you haven't tried.")
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.6))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
  }

  private func summary(_ profile: TasteProfile) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(profile.profile.label).font(.title3.weight(.semibold))
      Text(profile.profile.summary).font(.subheadline).foregroundStyle(Theme.ink.opacity(0.7))
      if profile.needsMore > 0 {
        // Two ratings is not a taste. Saying so is better than putting
        // somebody in a group on that evidence and recommending badly.
        Text("Rate \(profile.needsMore) more recipe\(profile.needsMore == 1 ? "" : "s") and Cookery can group you with people who cook like you.")
          .font(.caption)
          .foregroundStyle(Theme.terracotta)
      } else {
        Text("Built from \(profile.ratingCount) rating\(profile.ratingCount == 1 ? "" : "s").")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
  }

  private func groupsSection(_ groups: [TasteGroup]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("You cook like")
      ForEach(groups) { group in
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            Text(group.label).font(.subheadline.weight(.medium))
            Text(group.summary).font(.caption).foregroundStyle(Theme.ink.opacity(0.6))
            Text("\(group.memberCount) people").font(.caption2).foregroundStyle(Theme.ink.opacity(0.4))
          }
          Spacer()
          // The match number is how close this person sits to the cluster's
          // centre, and it is shown because a group they only half belong to
          // should read that way.
          Text("\(Int((group.affinity * 100).rounded()))%")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.sage)
        }
        .padding(.vertical, 6)
        Divider().opacity(0.4)
      }
    }
  }

  private func axesSection(_ axes: [TasteAxis]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("What that's built from")
      FlowRow(spacing: 6) {
        ForEach(axes, id: \.axis) { axis in
          let readable = axis.readable
          HStack(spacing: 4) {
            Image(systemName: readable.positive ? "arrow.up" : "arrow.down")
              .font(.system(size: 9, weight: .bold))
            Text(readable.title).font(.caption)
          }
          .padding(.horizontal, 9)
          .padding(.vertical, 5)
          .background((readable.positive ? Theme.sage : Theme.terracotta).opacity(0.12), in: Capsule())
          .foregroundStyle(readable.positive ? Theme.sage : Theme.terracotta)
        }
      }
    }
  }

  private var recommendationsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel(taste.basis == "taste-group" ? "People like you rated these" : "Rated highly by everyone")
      ForEach(taste.recommendations) { recipe in
        Button {
          // With no closure wired (Settings pushes this view bare), fall
          // back to the app-wide route: RootView flips to the Recipes tab
          // and opens the id. Before this, every recommendation row was a
          // button that did nothing at all.
          if let onOpenRecipe {
            onOpenRecipe(recipe.id)
          } else {
            NotificationCenter.default.post(
              name: .cookeryOpenRecipe, object: nil, userInfo: ["id": recipe.id])
          }
        } label: {
          HStack(spacing: 12) {
            ProductThumbnail(url: recipe.thumbUrl)
            VStack(alignment: .leading, spacing: 3) {
              Text(recipe.name).font(.subheadline.weight(.medium)).lineLimit(2)
              HStack(spacing: 8) {
                RatingBadge(rating: recipe.rating, count: recipe.ratingCount, compact: true)
                if let minutes = recipe.minutes {
                  Text("\(minutes) min").font(.caption).foregroundStyle(Theme.ink.opacity(0.45))
                }
                if let count = recipe.groupRatings, taste.basis == "taste-group" {
                  Text("\(count) in your group").font(.caption).foregroundStyle(Theme.sage)
                }
              }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.ink.opacity(0.25))
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
      }
    }
  }
}

/// A small square thumbnail with a placeholder that is not a grey box.
struct ProductThumbnail: View {
  let url: String?
  var side: CGFloat = 46

  var body: some View {
    AsyncImage(url: url.flatMap(URL.init(string:))) { phase in
      switch phase {
      case .success(let image):
        image.resizable().scaledToFill()
      default:
        ZStack {
          Theme.parchment
          Image(systemName: "fork.knife")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.25))
        }
      }
    }
    .frame(width: side, height: side)
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
  }
}
