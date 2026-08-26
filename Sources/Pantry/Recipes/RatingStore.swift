import Foundation

/// One aspect a person can praise or complain about.
struct RatingAspect: Codable, Identifiable, Hashable, Sendable {
  var slug: String
  var title: String
  /// "either", "liked" or "disliked" — which side of a rating it belongs on.
  var polarity: String

  var id: String { slug }

  var canLike: Bool { polarity != "disliked" }
  var canDislike: Bool { polarity != "liked" }
}

/// Somebody else's rating, as the public list shows it.
struct PublicRating: Codable, Identifiable, Hashable, Sendable {
  var userId: String
  var name: String
  var score: Int
  var liked: [String]
  var disliked: [String]
  var note: String
  var wouldCookAgain: Bool?
  var updatedAt: Int

  var id: String { userId }
}

/// Rating recipes, and reading what everybody else thought.
///
/// A rating is a score out of five plus two lists of aspect slugs: what the
/// person liked and what they didn't. The aspects are a fixed vocabulary
/// rather than free text, which is what lets a recipe say "34 people called
/// this quick, 6 called it bland" — and what gives the taste groups
/// something to cluster on. A free-text note sits alongside for everything
/// the vocabulary cannot hold.
///
/// Rating needs a confirmed email address. It is public, attributed by
/// name, and it moves a recipe's rank for everybody.
@MainActor
@Observable
final class RatingStore {
  static let shared = RatingStore()
  private init() {}

  private(set) var aspects: [RatingAspect] = []
  private(set) var lastError: String?

  private struct AspectsResponse: Decodable { var aspects: [RatingAspect] }
  private struct RatingsResponse: Decodable {
    var ratings: [PublicRating]
    var nextBefore: Int?
  }
  private struct PutResponse: Decodable {
    struct RecipeSummaryPart: Decodable {
      var id: String
      var rating: Double?
      var ratingCount: Int
    }
    var rating: MyRating
    var recipe: RecipeSummaryPart
  }

  private struct RatingBody: Encodable {
    var score: Int
    var liked: [String]
    var disliked: [String]
    var note: String
    var wouldCookAgain: Bool?
  }

  /// The aspect vocabulary. Fetched once; it is a constant on the server.
  func loadAspects() async {
    guard aspects.isEmpty else { return }
    if let response = try? await PantryAPI.send("GET", "/v2/ratings/aspects", as: AspectsResponse.self) {
      aspects = response.aspects
    }
  }

  func title(of slug: String) -> String {
    aspects.first { $0.slug == slug }?.title ?? slug.replacingOccurrences(of: "-", with: " ").capitalized
  }

  /// Write or replace this person's rating of a recipe.
  ///
  /// Returns the recipe's new average and count so the screen that called it
  /// can update without a refetch. Throws rather than swallowing: rating is
  /// a deliberate act and a silent failure would leave somebody believing
  /// they had said something they hadn't.
  @discardableResult
  func rate(
    _ recipeId: String, score: Int, liked: [String], disliked: [String],
    note: String = "", wouldCookAgain: Bool? = nil
  ) async throws -> (rating: MyRating, average: Double?, count: Int) {
    guard let token = AccountStore.shared.sessionToken else { throw PantryAPI.APIError.signedOut }
    lastError = nil
    do {
      let response: PutResponse = try await PantryAPI.send(
        "PUT", "/v2/recipes/\(recipeId)/rating",
        body: RatingBody(
          score: score, liked: liked, disliked: disliked, note: note,
          wouldCookAgain: wouldCookAgain),
        token: token, as: PutResponse.self)
      // A rating changes what every "best rated" listing should say.
      RecipeCatalog.shared.invalidate()
      return (response.rating, response.recipe.rating, response.recipe.ratingCount)
    } catch {
      lastError = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      throw error
    }
  }

  func removeRating(_ recipeId: String) async throws {
    guard let token = AccountStore.shared.sessionToken else { throw PantryAPI.APIError.signedOut }
    _ = try await PantryAPI.raw("DELETE", "/v2/recipes/\(recipeId)/rating", token: token)
    RecipeCatalog.shared.invalidate()
  }

  func ratings(for recipeId: String, before: Int? = nil, limit: Int = 20) async -> [PublicRating] {
    var query = [URLQueryItem(name: "limit", value: String(limit))]
    if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
    let response: RatingsResponse? = try? await PantryAPI.send(
      "GET", "/v2/recipes/\(recipeId)/ratings", query: query, as: RatingsResponse.self)
    return response?.ratings ?? []
  }
}
