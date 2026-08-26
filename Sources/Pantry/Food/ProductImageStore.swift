import Foundation
import Observation

/// Product photos for pantry rows, resolved once by the Worker and remembered.
///
/// The pantry used to guess: it built a TheMealDB ingredient URL from the item
/// name and handed it to `AsyncImage`, which 404'd for everything the library
/// happens not to stock — most brands, most prepared food, anything spelled
/// slightly differently. So most rows showed a grey glyph and the ones that did
/// not were an accident.
///
/// Now the Worker answers `GET /image?names=a,b,c` with a real URL per name,
/// having tried TheMealDB's ingredient library (item on white, which is the
/// look wanted) and then Open Food Facts' front-of-pack shots, and cached the
/// answer — misses included — in D1. This class is the phone's half: one
/// batched request per screenful of new names, and a local cache so a relaunch
/// costs nothing.
@MainActor
@Observable
final class ProductImageStore {
  static let shared = ProductImageStore()

  /// name (normalized) -> URL string. An empty string is a remembered miss, so
  /// a name with no photo anywhere is asked about once rather than every time
  /// the pantry scrolls past it.
  private var known: [String: String] = [:]
  /// Names currently in flight, so a scroll that rebuilds rows ten times does
  /// not send ten requests for the same batch.
  private var inFlight: Set<String> = []

  private let cacheKey = "product_images"

  private let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 12
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  /// Reads the disk cache here rather than lazily on first use.
  ///
  /// `url(for:)` is called from inside `body` — it is what a row draws with —
  /// and a lazy load there would be a mutation of observable state during a
  /// view update, which SwiftUI warns about and then drops a frame over. The
  /// file is a small string map, so paying for it once at first access is
  /// cheaper than the alternative.
  private init() {
    guard let data = FileStore.read(key: cacheKey),
      let decoded = try? JSONDecoder().decode([String: String].self, from: data)
    else { return }
    known = decoded
  }

  /// The photo for a name, if one is already known. Never blocks and never
  /// fetches — a row draws with what is in hand, and because reading `known`
  /// here registers it with Observation, redraws when an answer lands.
  func url(for name: String) -> URL? {
    let key = PantryStore.normalize(name)
    guard let raw = known[key], !raw.isEmpty else { return nil }
    return URL(string: raw)
  }

  /// Asks the Worker about every name it has not seen.
  ///
  /// Call it with a whole screen's worth of names; it batches them into one
  /// request. Silent on failure — a pantry with no photos is a pantry, and a
  /// row that falls back to its aisle glyph is not an error worth a banner.
  func warm(_ names: [String]) {
    let wanted = Set(names.map(PantryStore.normalize))
      .subtracting(known.keys)
      .subtracting(inFlight)
      .filter { !$0.isEmpty }
    guard !wanted.isEmpty else { return }
    inFlight.formUnion(wanted)
    // The Worker caps a batch at forty names; slicing here keeps a first launch
    // with a big imported pantry from silently losing the tail.
    for slice in Array(wanted).chunked(into: 40) {
      Task { await fetch(Array(slice)) }
    }
  }

  private func fetch(_ names: [String]) async {
    defer { inFlight.subtract(names) }
    guard var components = URLComponents(string: "\(RecipeService.workerBase)/image") else {
      return
    }
    components.queryItems = [URLQueryItem(name: "names", value: names.joined(separator: ","))]
    guard let url = components.url else { return }
    guard let (data, response) = try? await session.data(from: url),
      let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
      let decoded = try? JSONDecoder().decode(ImageResponse.self, from: data)
    else { return }

    for name in names {
      // Absent from the answer means the Worker found nothing, which is worth
      // remembering as firmly as a hit.
      known[name] = decoded.images[name] ?? ""
    }
    save()
  }

  private struct ImageResponse: Decodable {
    var images: [String: String]
  }

  // MARK: - Disk

  private func save() {
    // Bounded: a household that scans for a year should not carry an unbounded
    // map of every name it ever saw. Misses go first — they are the cheapest to
    // re-ask about and the least useful to keep.
    if known.count > 600 {
      let hits = known.filter { !$0.value.isEmpty }
      known = hits.count > 600 ? Dictionary(uniqueKeysWithValues: Array(hits.prefix(600))) : hits
    }
    guard let data = try? JSONEncoder().encode(known) else { return }
    FileStore.writeAsync(data, key: cacheKey)
  }
}

extension Array {
  /// Fixed-size slices. Used to keep a batch inside the Worker's per-request
  /// cap without dropping the remainder.
  func chunked(into size: Int) -> [[Element]] {
    guard size > 0 else { return [self] }
    return stride(from: 0, to: count, by: size).map {
      Array(self[$0..<Swift.min($0 + size, count)])
    }
  }
}
