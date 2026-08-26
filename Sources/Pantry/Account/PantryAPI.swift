import Foundation

/// The one HTTP client for the Cookery server's `/v2` and `/auth` surfaces.
///
/// Everything the app reads or writes on the server goes through here, so
/// there is one place that knows how to attach a session token, one place
/// that turns a non-2xx response into a readable message, and one place to
/// change when the base URL moves.
///
/// The server answers a failure with `{"error": "..."}`, and that string is
/// written to be shown to a person — "confirm your email address first",
/// not "ERR_UNVERIFIED". `APIError.server` carries it through unchanged
/// rather than replacing it with a generic sentence at the last moment.
enum PantryAPI {

  /// The deployed Worker. Same host as recipes and scanning — one deploy.
  ///
  /// Spelt out rather than read from `RecipeService.workerBase`: that type
  /// is `@MainActor`, and this client is deliberately not — a background
  /// prefetch should not have to hop to the main actor to learn a constant.
  /// `RecipeService.workerBase` is defined as this value; the assertion in
  /// `PantryAPITests` is what keeps them equal.
  static let base = "https://cookery-recipes.ceo-0ee.workers.dev"

  /// Its own session, with the reasoning `RecipeService` documents: a phone
  /// on one bar should fail fast and let the user carry on, not hold a
  /// spinner over a request that is not going to arrive.
  private static let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 15
    config.timeoutIntervalForResource = 30
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  enum APIError: LocalizedError, Equatable {
    case offline
    /// A message from the server, with the status that carried it.
    case server(status: Int, message: String)
    case decoding(String)
    /// The route needs a session and there isn't one, or it expired.
    case signedOut
    /// The account exists but its address is unconfirmed.
    case needsVerification(String)

    var errorDescription: String? {
      switch self {
      case .offline: "Couldn't reach Cookery. Check your connection."
      case .server(_, let message): message
      case .decoding: "Cookery sent something this version can't read."
      case .signedOut: "Sign in to do that."
      case .needsVerification(let message): message
      }
    }
  }

  private struct ErrorBody: Decodable {
    var error: String?
    var message: String?
    var needsVerification: Bool?
  }

  private static let decoder = JSONDecoder()
  private static let encoder = JSONEncoder()

  /// One request. `token` is the caller's business: `AccountStore` holds it
  /// and passes it, rather than this reaching into shared state, so a
  /// signed-out call and a signed-in one are distinguishable at the call
  /// site instead of by accident.
  static func send<Response: Decodable>(
    _ method: String,
    _ path: String,
    query: [URLQueryItem] = [],
    body: (any Encodable)? = nil,
    token: String? = nil,
    as type: Response.Type = Response.self
  ) async throws -> Response {
    let data = try await raw(method, path, query: query, body: body, token: token)
    // An empty 200 decoded as a struct is a decoding error nobody can act
    // on, so it is named here instead.
    guard !data.isEmpty else { throw APIError.decoding("empty response from \(path)") }
    do {
      return try decoder.decode(Response.self, from: data)
    } catch {
      throw APIError.decoding("\(path): \(error.localizedDescription)")
    }
  }

  @discardableResult
  static func raw(
    _ method: String,
    _ path: String,
    query: [URLQueryItem] = [],
    body: (any Encodable)? = nil,
    token: String? = nil
  ) async throws -> Data {
    guard var components = URLComponents(string: base + path) else {
      throw APIError.decoding("bad path \(path)")
    }
    if !query.isEmpty { components.queryItems = query }
    guard let url = components.url else { throw APIError.decoding("bad query for \(path)") }

    var request = URLRequest(url: url)
    request.httpMethod = method
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try encoder.encode(AnyEncodable(body))
    }

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      throw APIError.offline
    }

    guard let http = response as? HTTPURLResponse else { throw APIError.offline }
    guard (200...299).contains(http.statusCode) else {
      let parsed = try? decoder.decode(ErrorBody.self, from: data)
      let message = parsed?.error ?? parsed?.message ?? "Cookery returned \(http.statusCode)."
      if http.statusCode == 401 { throw APIError.signedOut }
      if http.statusCode == 403, parsed?.needsVerification == true {
        throw APIError.needsVerification(message)
      }
      throw APIError.server(status: http.statusCode, message: message)
    }
    return data
  }
}

/// Type-erases an `Encodable` so `send` can take one without a generic
/// parameter the caller has to spell out.
private struct AnyEncodable: Encodable {
  private let encode: (Encoder) throws -> Void
  init(_ wrapped: any Encodable) {
    encode = { encoder in try wrapped.encode(to: encoder) }
  }
  func encode(to encoder: Encoder) throws { try encode(encoder) }
}
