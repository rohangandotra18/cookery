import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Vision

/// Recognises a product by what it looks like, from things already scanned.
///
/// The state of the art for grocery recognition is embedding similarity rather
/// than fixed-class classification: you store a vector per product and look up
/// the nearest neighbour. It beats a classifier on the two things that matter
/// in a pantry. It is *open set* — an unfamiliar jar comes back as "no match"
/// instead of being forced into the nearest trained class — and adding a
/// product costs one vector rather than a retrain, which is the only way to
/// cover a long tail nobody can enumerate in advance.
///
/// Vision ships the embedding, so nothing has to be trained or bundled:
/// `VNGenerateImageFeaturePrintRequest` turns an image into a
/// `VNFeaturePrintObservation`, and `computeDistance` measures how far apart
/// two of them are.
///
/// What is stored comes only from identities the pipeline actually resolved —
/// a barcode lookup or a catalog match. Guesses are never remembered, so the
/// memory cannot teach itself a mistake. The payoff shows up on the second
/// pass over a cupboard: the jar whose label is turned to the wall, the punnet
/// with no barcode, the import whose text Vision cannot read, all named from
/// the shelf you already scanned.
actor VisualProductMemory {
  static let shared = VisualProductMemory()

  struct Match: Sendable {
    var product: String
    var brand: String
    var barcode: String?
    /// Feature-print distance to the closest stored view of this product.
    var distance: Float
    /// How much closer this product finished than the next one back.
    var margin: Float
  }

  // MARK: Tuning

  /// The embedding revision, pinned.
  ///
  /// Revision choice is not cosmetic here. Measured over a few hundred pairs —
  /// one image against re-crops, small rotations, exposure shifts and blur of
  /// itself, versus images of other products:
  ///
  /// | revision | bytes/print | same object, re-shot | different products |
  /// |---|---|---|---|
  /// | 1 | 8192 | p50 9.07, p90 13.68 | min 9.84, p50 16.48 |
  /// | 2 | 3072 | p50 0.43, p90 0.76 | min 0.79, p50 1.02 |
  ///
  /// Revision 1's two distributions overlap — its p90 for the *same* object is
  /// worse than its closest pair of *different* ones — so no cutoff separates
  /// them. Revision 2 barely overlaps at all, in a third of the space.
  ///
  /// Pinning also matters for a second reason: prints from different revisions
  /// are not comparable, so letting the OS pick would silently invalidate
  /// everything on file the first time someone updated iOS. `storedRevision`
  /// on disk guards against that.
  static let revision = VNGenerateImageFeaturePrintRequestRevision2

  /// Distance beyond which two crops are treated as different products.
  ///
  /// Distances are a scale, not a probability. Against the numbers above this
  /// sits above where the same product lands (p90 0.54 for a second jar of the
  /// same thing) and below where different products start (0.79), with room
  /// left over because that measurement is cleaner than a real cupboard: two
  /// flavours of one brand's yogurt look far more alike than any two things in
  /// a test set. A missed match costs one confirmation tap; a false match puts
  /// the wrong food into a pantry an allergy filter later reads.
  static let maxDistance: Float = 0.68

  /// How much closer the winner has to be than the runner-up product.
  ///
  /// The scale-free half of the test. A genuine match usually wins by 0.3 or
  /// more, so this mostly guards the near-tie: two stored products that really
  /// do look alike, where naming either one would be a coin toss.
  static let minMargin: Float = 0.10

  /// How different a new view has to be from the stored ones to be worth
  /// keeping. Below this it is the same photograph twice and teaches nothing.
  static let minNovelty: Float = 0.25

  /// Views kept per product. A few is plenty — front, back, at an angle — and
  /// each extra one is another distance to compute on every match.
  static let viewsPerProduct = 3

  /// Products kept in total, oldest-seen evicted first. At 3 KB a print this
  /// caps the file near 2.7 MB.
  static let maxProducts = 300

  // MARK: State

  private struct Entry {
    var product: String
    var brand: String
    var barcode: String?
    var lastSeen: Date
    var prints: [VNFeaturePrintObservation]
  }

  /// Keyed by normalised product identity so the same jar seen twice adds a
  /// view rather than a second row.
  private var entries: [String: Entry] = [:]
  private var loaded = false

  // MARK: Recall

  /// The best remembered product for this crop, or nil when nothing is close
  /// enough or two products are equally close.
  func match(_ image: CGImage) -> Match? {
    load()
    guard !entries.isEmpty, let print = Self.featurePrint(of: image) else { return nil }

    // Best distance per product, not per stored view: a product with four
    // views would otherwise crowd out one with a single view purely by having
    // more chances to be near.
    var ranked: [(key: String, entry: Entry, distance: Float)] = []
    for (key, entry) in entries {
      var best = Float.greatestFiniteMagnitude
      for stored in entry.prints {
        var distance = Float(0)
        guard (try? print.computeDistance(&distance, to: stored)) != nil else { continue }
        best = min(best, distance)
      }
      guard best < .greatestFiniteMagnitude else { continue }
      ranked.append((key, entry, best))
    }
    ranked.sort { $0.distance < $1.distance }
    guard let verdict = Self.winner(among: ranked.map(\.distance)) else { return nil }
    let won = ranked[verdict.index]

    entries[won.key]?.lastSeen = Date()
    return Match(
      product: won.entry.product,
      brand: won.entry.brand,
      barcode: won.entry.barcode,
      distance: verdict.distance,
      margin: verdict.margin
    )
  }

  /// Which candidate wins, if any, given each product's best distance.
  ///
  /// Split out from `match` so the rule can be checked without an embedding:
  /// Vision's feature print is one of the requests the Simulator does not
  /// implement, so anything that calls it can only be exercised on a device.
  /// The rule itself is the part with the judgement in it.
  ///
  /// `distances` must be sorted ascending.
  static func winner(among distances: [Float]) -> (index: Int, distance: Float, margin: Float)? {
    guard let best = distances.first, best <= maxDistance else { return nil }
    // Nothing else to compare against: one stored product cannot be "clearly
    // closer than the alternatives", so the absolute cutoff carries it alone.
    let runnerUp = distances.dropFirst().first ?? .greatestFiniteMagnitude
    let margin = runnerUp - best
    guard margin >= minMargin else { return nil }
    return (0, best, margin)
  }

  // MARK: Learning

  /// Remember how a resolved product looks. Call only once an identity is
  /// settled — a barcode that came back from the catalog, or a name the user
  /// confirmed.
  func remember(_ image: CGImage, product: String, brand: String, barcode: String?) {
    let name = product.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    load()
    guard let print = Self.featurePrint(of: image) else { return }
    let key = PantryStore.normalize([brand, name].filter { !$0.isEmpty }.joined(separator: " "))
    guard !key.isEmpty else { return }

    var entry =
      entries[key]
      ?? Entry(product: name, brand: brand, barcode: barcode, lastSeen: Date(), prints: [])
    entry.lastSeen = Date()
    if entry.barcode == nil { entry.barcode = barcode }
    // Near-duplicate views teach nothing and cost a distance each. Only keep a
    // shot that shows the product differently from what is already on file.
    let novel = entry.prints.allSatisfy { stored in
      var distance = Float(0)
      guard (try? print.computeDistance(&distance, to: stored)) != nil else { return true }
      return distance > Self.minNovelty
    }
    guard novel else {
      entries[key] = entry
      return
    }
    entry.prints.append(print)
    if entry.prints.count > Self.viewsPerProduct { entry.prints.removeFirst() }
    entries[key] = entry
    evictIfNeeded()
    save()
  }

  /// How many products the memory holds. Read by the settings screen, so
  /// clearing it can say what it is about to remove.
  func rememberedProductCount() -> Int {
    load()
    return entries.count
  }

  /// Whether this device can produce the embedding at all. Vision is expected
  /// to have it, but a request that quietly returns nothing would leave the
  /// memory permanently empty with no sign of why.
  static func embeddingAvailable() -> Bool {
    let probe = CGContext(
      data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    guard let probe else { return false }
    probe.setFillColor(CGColor(srgbRed: 0.4, green: 0.7, blue: 0.2, alpha: 1))
    probe.fill(CGRect(x: 0, y: 0, width: 40, height: 24))
    guard let image = probe.makeImage() else { return false }
    return featurePrint(of: image) != nil
  }

  /// Drop everything. Wired to the same place a user clears their pantry.
  func forgetAll() {
    entries = [:]
    loaded = true
    try? FileManager.default.removeItem(at: Self.storeURL)
  }

  private func evictIfNeeded() {
    guard entries.count > Self.maxProducts else { return }
    let doomed = entries
      .sorted { $0.value.lastSeen < $1.value.lastSeen }
      .prefix(entries.count - Self.maxProducts)
      .map(\.key)
    for key in doomed { entries.removeValue(forKey: key) }
  }

  // MARK: Embedding

  fileprivate static func featurePrint(of image: CGImage) -> VNFeaturePrintObservation? {
    let request = VNGenerateImageFeaturePrintRequest()
    request.revision = Self.revision
    let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
    try? handler.perform([request])
    return request.results?.first
  }

  // MARK: Persistence

  private static let storeURL: URL = {
    let base =
      (try? FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return base.appendingPathComponent("VisualProductMemory.archive")
  }()

  /// One row on disk. Feature prints are archived rather than written as raw
  /// floats: `VNFeaturePrintObservation` has no public initialiser, and its
  /// own coding is the only supported way back to a comparable object.
  private struct Stored: Codable {
    /// Which embedding produced these prints. Rows from another revision are
    /// dropped on load rather than compared — the distances would be
    /// meaningless, and meaningless distances name the wrong food.
    var revision: Int?
    var key: String
    var product: String
    var brand: String
    var barcode: String?
    var lastSeen: Date
    var prints: [Data]
  }

  private func load() {
    guard !loaded else { return }
    loaded = true
    guard let data = try? Data(contentsOf: Self.storeURL),
      let rows = try? JSONDecoder().decode([Stored].self, from: data)
    else { return }
    for row in rows {
      guard row.revision == Self.revision else { continue }
      let prints = row.prints.compactMap {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: $0)
      }
      guard !prints.isEmpty else { continue }
      entries[row.key] = Entry(
        product: row.product, brand: row.brand, barcode: row.barcode,
        lastSeen: row.lastSeen, prints: prints)
    }
  }

  private func save() {
    let rows = entries.map { key, entry in
      Stored(
        revision: Self.revision,
        key: key, product: entry.product, brand: entry.brand, barcode: entry.barcode,
        lastSeen: entry.lastSeen,
        prints: entry.prints.compactMap {
          try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true)
        })
    }
    guard let data = try? JSONEncoder().encode(rows) else { return }
    try? data.write(to: Self.storeURL, options: .atomic)
  }
}
