import Foundation

enum OpenFoodFacts: Sendable {
  struct Hit: Equatable, Sendable {
    var name: String
    var brand: String?
    var imageURL: String?
    var code: String?
  }

  actor Store {
    var cache: [String: Hit] = [:]
    var misses: Set<String> = []

    func hit(for key: String) -> Hit? { cache[key] }
    func hasMiss(_ key: String) -> Bool { misses.contains(key) }
    func remember(_ key: String, _ hit: Hit) { cache[key] = hit }
    func rememberMiss(_ key: String) { misses.insert(key) }
  }

  private static let store = Store()

  static func search(
    query: String,
    store householdStore: String,
    knownBrand: String = "",
    timeout: TimeInterval = 8
  ) async -> Hit? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= 3 else { return nil }
    let terms = searchTerms(query: trimmed, store: householdStore, knownBrand: knownBrand)
    let cacheKey = PantryStore.normalize(terms)
    if let cached = await store.hit(for: cacheKey) { return cached }
    if await store.hasMiss(cacheKey) { return nil }
    var components = URLComponents(string: "https://world.openfoodfacts.org/cgi/search.pl")
    components?.queryItems = [
      URLQueryItem(name: "search_terms", value: terms),
      URLQueryItem(name: "search_simple", value: "1"),
      URLQueryItem(name: "action", value: "process"),
      URLQueryItem(name: "json", value: "1"),
      URLQueryItem(name: "page_size", value: "5"),
      URLQueryItem(name: "fields", value: "product_name,brands,image_front_small_url,code"),
    ]
    guard let url = components?.url else { return nil }
    var request = URLRequest(url: url)
    request.setValue("Pantry/1.0 (on-device pantry scanner)", forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = timeout
    do {
      let (data, _) = try await URLSession.shared.data(for: request)
      guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let products = json["products"] as? [[String: Any]]
      else { return nil }
      let ranked = products.compactMap(hit(from:)).sorted {
        score($0, query: trimmed, store: householdStore) > score($1, query: trimmed, store: householdStore)
      }
      guard let best = ranked.first, score(best, query: trimmed, store: householdStore) >= 2 else {
        await store.rememberMiss(cacheKey)
        return nil
      }
      await store.remember(cacheKey, best)
      return best
    } catch {
      return nil
    }
  }

  private static func hit(from row: [String: Any]) -> Hit? {
    guard let name = (row["product_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.isEmpty
    else { return nil }
    let brand = (row["brands"] as? String)?
      .split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) }
    return Hit(
      name: name,
      brand: brand?.nilIfEmpty,
      imageURL: (row["image_front_small_url"] as? String)?.nilIfEmpty,
      code: (row["code"] as? String)?.nilIfEmpty
    )
  }

  /// Private-label bias only for generic staples, not named brands OFF already knows.
  static func searchTerms(query: String, store: String, knownBrand: String) -> String {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard knownBrand.isEmpty, OnDeviceIdentity.looksLikeKnownFood(trimmed) else { return trimmed }
    let labels = OnDeviceLexicon.privateLabels(for: store)
    if let label = labels.first, !trimmed.lowercased().contains(label) {
      return "\(label) \(trimmed)"
    }
    return trimmed
  }

  static func score(_ hit: Hit, query: String, store: String) -> Int {
    let q = PantryStore.normalize(query)
    let name = PantryStore.normalize(hit.name)
    let brand = PantryStore.normalize(hit.brand ?? "")
    let haystack = [brand, name].filter { !$0.isEmpty }.joined(separator: " ")
    let tokens = q.split(separator: " ").map(String.init).filter { $0.count >= 3 }
    let productTokens = tokens.filter { $0 != brand && !brand.contains($0) }
    if !productTokens.isEmpty,
      !productTokens.contains(where: { hasToken(haystack, $0) || FuzzyMatch.haystackContains(haystack, $0) })
    {
      return 0
    }
    var value = 0
    if name == q || haystack == q { value += 4 }
    if !tokens.isEmpty,
      tokens.allSatisfy({ hasToken(haystack, $0) || FuzzyMatch.haystackContains(haystack, $0) })
    {
      value += 3
    }
    if !brand.isEmpty, hasToken(q, brand) || q.contains(brand) || FuzzyMatch.haystackContains(q, brand) {
      value += 2
    }
    let labels = OnDeviceLexicon.privateLabels(for: store)
    if labels.contains(where: { hasToken(haystack, $0) || FuzzyMatch.haystackContains(haystack, $0) }) {
      value += 1
    }
    return value
  }

  /// Word match so "oil" does not hit "foil".
  static func hasToken(_ haystack: String, _ needle: String) -> Bool {
    let key = PantryStore.normalize(needle)
    guard key.count >= 2 else { return false }
    return DensityTable.keyMatches(name: haystack, key: key)
  }
}
