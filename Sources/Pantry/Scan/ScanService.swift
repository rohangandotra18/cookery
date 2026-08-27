import Foundation
import UIKit

/// Scanning, as a request to the Cookery Worker.
///
/// Everything recognition used to do on the phone — Vision OCR on every frame,
/// rectangle and contour detection, a bundled CoreML classifier, a visual
/// memory of what each jar looked like — went to the Worker: one frame up, a
/// list of named products back, typically inside a second.
///
/// One piece has since come home, on evidence. A *receipt* is text, and the
/// OS's OCR engine reads a till photo the vision models cannot (100% of lines
/// against 41% — `scripts/receipt_bench.py`), so receipt mode reads the paper
/// with `ReceiptFrameOCR` and sends the rows as text for a language model to
/// expand. The shelf path is unchanged, and both stay testable without a
/// camera:
///
/// ```
/// curl -X POST -H 'Content-Type: image/jpeg' \
///      --data-binary @shelf.jpg \
///      https://cookery-recipes.ceo-0ee.workers.dev/scan?mode=shelf
/// curl -X POST -H 'Content-Type: application/json' \
///      -d '{"lines":["WALMART","GV WHL MLK GAL 3.48"]}' \
///      'https://cookery-recipes.ceo-0ee.workers.dev/scan?mode=receipt'
/// ```
///
/// See `server/worker/src/scan.js`, and `server/worker/test/` for the parser
/// tests that run without a network at all.
@MainActor
final class ScanService {
  static let shared = ScanService()
  private init() {}

  /// The same Worker that serves recipes. One host, one deploy.
  private var base: String { RecipeService.workerBase }

  /// `Identifiable` so `.fullScreenCover(item:)` can drive the camera from one
  /// optional. Two booleans — one per route — could both be true, and two
  /// covers racing each other present neither.
  enum Mode: String, Identifiable {
    case shelf
    case receipt

    var id: String { rawValue }

    /// What the camera screen tells the user to point at.
    var prompt: String {
      switch self {
      case .shelf: "Fill the frame with one shelf, then tap the shutter."
      case .receipt: "Lay the receipt flat and get the item rows in frame."
      }
    }

    var title: String {
      switch self {
      case .shelf: "Scan shelves"
      case .receipt: "Scan a receipt"
      }
    }
  }

  enum ScanError: LocalizedError {
    case unreachable
    case tooLarge
    case server(String)

    var errorDescription: String? {
      switch self {
      case .unreachable:
        "Could not reach the scanner. Check your connection and try again."
      case .tooLarge:
        "That photo was too large to send."
      case .server(let message):
        message
      }
    }
  }

  /// Its own session, with the same reasoning as `RecipeService`'s: a phone on
  /// one bar should fail fast and let the user type, not hold a spinner over a
  /// camera for a minute. Longer than the recipe timeouts because a scan is one
  /// deliberate request the user is watching, not a background listing.
  private let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 45
    config.waitsForConnectivity = false
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: config)
  }()

  // MARK: - Wire types

  private struct Response: Decodable {
    var items: [Item]
    var model: String?
    var ms: Int?
    /// The store the receipt is from, read off its printed header.
    var store: String?
  }

  private struct Item: Decodable {
    var name: String
    var brand: String?
    var quantity: Double?
    var unit: String?
    var confidence: Double?
    var imageUrl: String?
    var size: Size?
    var description: String?
    var sizeOptions: [String]?
    var needsSizeConfirmation: Bool?
    /// Where the item sits in the frame: [left, top, right, bottom], each a
    /// 0-1 fraction of the image. The Worker grounds each recognised name
    /// with the vision model's detection head; see `groundItems` in scan.js.
    var box: [Double]?

    // --- what the label said, and what it matched -----------------------
    //
    // The model's job is now to *read* the package, not to name it. These
    // are the result: `labelText` is the wording it read, and the rest is
    // what that resolved to in the grocery database. A row with `matched`
    // false was read but not recognised — `name` is then the tidied label
    // text and the row arrives unticked for the user to fix.

    /// The wording printed on the package, as read.
    var labelText: String?
    /// Barcode digits, when any were legible.
    var barcode: String?
    /// Whether the catalogue recognised it.
    var matched: Bool?
    /// The catalogue item's id, when it did.
    var itemId: Int?
    var itemSlug: String?
    /// The aisle slug, matching `GroceryAisle`'s cases.
    var aisle: String?
    var category: String?
    /// Which matching stage answered: gtin, product-text, item-text, vector,
    /// cache. Shown in the scanner's debug line, not to the user.
    var matchMethod: String?
    var matchConfidence: Double?
  }

  private struct ReadBody: Encodable {
    var read: [ReadRow]
  }

  /// One package the phone read, in the shape `/scan` takes.
  ///
  /// Deliberately the same field names the model's rows use, so the Worker's
  /// `normalizeItem` needs no second dialect to understand: whether a row was
  /// read by a model in Cloudflare or by Vision on this phone, it is a label,
  /// a brand, a code and a box.
  struct ReadRow: Encodable, Equatable {
    var labelText: String?
    var brand: String?
    var barcode: String?
    var confidence: Double
    var box: [Double]?
  }

  /// What the phone read, ready for the wire.
  ///
  /// Split out and internal because of the flip inside it: Vision reports
  /// normalized rectangles with the origin at the bottom left, and the scan
  /// wire format — with the marker overlay that consumes it — puts the origin
  /// at the top left. Get that backwards and every marker lands mirrored
  /// about the middle of the frame, which reads as a recognition bug rather
  /// than as arithmetic.
  nonisolated static func readRows(from read: [FusedItem]) -> [ReadRow] {
    read.map { item in
      ReadRow(
        labelText: item.labelText.nilIfEmpty,
        brand: item.parsed?.brand.nilIfEmpty,
        barcode: item.gtin,
        confidence: item.confidence,
        box: wireBox(item.box)
      )
    }
  }

  /// A Vision rectangle as `[left, top, right, bottom]`, or nil for anything
  /// too small or too strange to draw.
  nonisolated static func wireBox(_ box: CGRect) -> [Double]? {
    let values = [box.minX, 1 - box.maxY, box.maxX, 1 - box.minY].map(Double.init)
    guard values.allSatisfy(\.isFinite) else { return nil }
    let clamped = values.map { min(max($0, 0), 1) }
    guard clamped[2] - clamped[0] >= 0.02, clamped[3] - clamped[1] >= 0.02 else { return nil }
    return clamped
  }

  /// A package size the model read off the label: "1.89 L" as text, with the
  /// parsed amount available if arithmetic is ever wanted.
  private struct Size: Decodable {
    var amount: Double?
    var unit: String?
    var text: String?
  }

  /// One finished scan: what was found, and how sure the model was of each.
  struct Result {
    var items: [PantryItem]
    /// Ids of the rows the model was confident enough about to tick in review.
    /// A guess is still shown — the shelf is no longer in front of the camera,
    /// so a wrong name the user can correct beats a silent omission.
    var confident: Set<UUID>
    /// Which model answered and how long it took. Surfaced in the scanner so a
    /// bad scan can be reported as more than "it didn't work".
    var detail: String?
    /// Per-row size candidates for items whose label the model could not read
    /// — what that product is sold in at the user's store, in their country's
    /// units. Review shows these as one-tap chips.
    var sizeOptions: [UUID: [String]] = [:]
    /// Rows whose size genuinely needs the user's answer. Always a subset of
    /// `sizeOptions.keys`.
    var needsSize: Set<UUID> = []
    /// The store the receipt was printed by, when the scan was a receipt and
    /// its header was readable. Used to offer updating the store setting.
    var store: String?
    /// Where each item sits in the scanned frame, normalized to the image
    /// (origin top-left, 0-1 on both axes). Only rows the model could place
    /// appear; the scanner draws these as markers on the captured photo so
    /// the user can see what was recognised where.
    var boxes: [UUID: CGRect] = [:]
  }

  // MARK: - Scan

  /// `reading` is the frame the phone reads for itself, which wants more
  /// pixels than the one it uploads: the vision model resizes anything large
  /// before it looks, but Vision's own OCR and barcode decoding are limited
  /// by exactly the detail `ScanFrame.jpeg` throws away. Defaults to the
  /// upload frame, so every existing caller and test keeps working.
  func scan(
    jpeg: Data, reading: Data? = nil, mode: Mode, store: String = ""
  ) async throws -> Result {
    if mode == .receipt { return try await scanReceipt(jpeg: jpeg, store: store) }
    return try await scanShelf(jpeg: jpeg, reading: reading ?? jpeg, store: store)
  }

  /// A shelf scan reads the packages on the phone and sends what it read.
  ///
  /// The move the receipt path already made, for the same measured reason.
  /// Vision reads printed text the vision models cannot, and a barcode read
  /// by a check-digit symbology is not a reading at all — it is the product's
  /// name, exactly, for free, offline. `ShelfFrameReader` joins the two by
  /// geometry and the Worker does what it is genuinely better at: matching
  /// what was read against the grocery catalogue. Eleven model round trips
  /// per shelf — one to read, ten to place boxes — become none.
  ///
  /// The fallbacks are the receipt path's ladder, best evidence first. What
  /// the phone read goes as text; a Worker that refuses the text body (an
  /// older deployment) gets the photo; no Worker at all and the rows become
  /// pantry rows here, unticked. A frame the phone could not read — glare,
  /// unlabelled bags, a shelf shot from across the room — skips to the photo
  /// immediately, because a vision model is then the only evidence there is.
  ///
  /// That last fallback is per *frame*, not per package: a photo where two
  /// labels read and three did not is sent as the two. Asking a model about
  /// only the packages that failed needs the Worker to crop, which is a
  /// later step.
  private func scanShelf(jpeg: Data, reading: Data, store: String) async throws -> Result {
    let read = (try? await ShelfFrameReader.read(fromJPEG: reading, store: store)) ?? []
    guard ShelfFrameReader.worthSending(read) else {
      return try await uploadPhoto(jpeg: jpeg, mode: .shelf, store: store)
    }
    do {
      return try await uploadRead(read, store: store)
    } catch ScanError.unreachable {
      return Self.offlineShelfResult(read: read)
    } catch {
      do {
        return try await uploadPhoto(jpeg: jpeg, mode: .shelf, store: store)
      } catch {
        return Self.offlineShelfResult(read: read)
      }
    }
  }

  /// A receipt scan reads the paper on the phone and sends text, not pixels.
  ///
  /// Measured, not preferred: Vision OCR captures every printed line where
  /// the Worker's vision models drop more than half (`scripts/receipt_bench.py`,
  /// 105/105 against 44/105 across tilt, blur, shadow and recompression). The
  /// Worker still does the naming — "GV WHL MLK GAL" is not a pantry row —
  /// but from exact text, which is a language problem, not an eyesight one.
  ///
  /// The fallbacks form a ladder, best evidence first: rows the phone read go
  /// as text; a Worker that refuses the text body (an older deployment) gets
  /// the photo; no Worker at all and the rows are parsed on the phone —
  /// abbreviated names the user can correct, never a dead scanner. A frame
  /// with no legible print (glare, a crumpled ball) skips straight to the
  /// photo path, because the photo is the only evidence there is.
  private func scanReceipt(jpeg: Data, store: String) async throws -> Result {
    let rows = (try? await ReceiptFrameOCR.rows(fromJPEG: jpeg)) ?? []
    guard ReceiptFrameOCR.looksLikeReceiptText(rows) else {
      return try await uploadPhoto(jpeg: jpeg, mode: .receipt, store: store)
    }
    // The till time read off the same paper. It rides along locally rather
    // than through the Worker because expiry is computed at item creation,
    // and the date is the phone's to read — it is printed on the rows the
    // phone just recognised.
    let purchasedAt = ReceiptDateParser.purchaseDate(in: rows)
    do {
      return try await uploadLines(rows, store: store, purchasedAt: purchasedAt)
    } catch ScanError.unreachable {
      return Self.offlineReceiptResult(rows: rows, purchasedAt: purchasedAt)
    } catch {
      do {
        // The date rides along here too — the photo answers the naming,
        // but the till time was read off this paper and stays authoritative.
        return try await uploadPhoto(jpeg: jpeg, mode: .receipt, store: store, purchasedAt: purchasedAt)
      } catch {
        return Self.offlineReceiptResult(rows: rows, purchasedAt: purchasedAt)
      }
    }
  }

  private func uploadPhoto(
    jpeg: Data, mode: Mode, store: String, purchasedAt: Date? = nil
  ) async throws -> Result {
    var request = try Self.scanRequest(
      base: base, mode: mode, store: store, token: AccountStore.shared.sessionToken)
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    request.httpBody = jpeg
    return try await send(request, purchasedAt: purchasedAt)
  }

  private func uploadRead(_ read: [FusedItem], store: String) async throws -> Result {
    var request = try Self.scanRequest(
      base: base, mode: .shelf, store: store, token: AccountStore.shared.sessionToken)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(ReadBody(read: Self.readRows(from: read)))
    return try await send(request, purchasedAt: nil)
  }

  private func uploadLines(_ rows: [String], store: String, purchasedAt: Date?) async throws -> Result {
    var request = try Self.scanRequest(
      base: base, mode: .receipt, store: store, token: AccountStore.shared.sessionToken)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["lines": rows])
    return try await send(request, purchasedAt: purchasedAt)
  }

  private nonisolated static func scanRequest(
    base: String, mode: Mode, store: String, token: String?
  ) throws -> URLRequest {
    guard var components = URLComponents(string: "\(base)/scan") else {
      throw ScanError.unreachable
    }
    var query = [URLQueryItem(name: "mode", value: mode.rawValue)]
    if !store.isEmpty { query.append(URLQueryItem(name: "store", value: store)) }
    components.queryItems = query
    guard let url = components.url else { throw ScanError.unreachable }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    // The Worker asks for an account on the paths that call a model, because
    // those spend its daily neuron budget and the Worker URL is extractable
    // from this binary. A shelf the phone read itself (`read`) is answered
    // from the catalogue and needs no token, so a signed-out scan still
    // works — it is the photo fallback that requires signing in.
    //
    // Passed in rather than read here: `AccountStore` is main-actor isolated
    // and this builder is `nonisolated`, so the callers — which are already
    // on the actor — do the reading.
    if let token, !token.isEmpty {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    return request
  }

  private func send(_ request: URLRequest, purchasedAt: Date?) async throws -> Result {
    // One quiet retry before the user hears about it. The platform in front
    // of the vision models sheds load in brief bursts — a 503 with an HTML
    // body, seen in benchmark runs — and the second attempt a moment later
    // almost always lands. One retry, not a loop: the user is holding a
    // camera up, and twelve seconds of silent retrying reads as a hang.
    var lastError: ScanError = .unreachable
    for attempt in 0..<2 {
      if attempt > 0 { try? await Task.sleep(for: .seconds(1.5)) }
      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await session.data(for: request)
      } catch {
        lastError = .unreachable
        continue
      }
      if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
        if http.statusCode == 413 { throw ScanError.tooLarge }
        let message = ScanError.server(
          Self.serverMessage(data) ?? "The scanner is having trouble. Try again in a moment.")
        if http.statusCode >= 500 {
          lastError = message
          continue
        }
        throw message
      }
      guard let result = Self.decodeResult(data, purchasedAt: purchasedAt) else {
        throw ScanError.server("The scanner sent something unreadable.")
      }
      return result
    }
    throw lastError
  }

  /// The no-network answer: the rows Vision read, parsed on the phone.
  ///
  /// Names stay as the till abbreviated them, so nothing is pre-ticked —
  /// a row the user has to read before keeping beats a scan that dies with
  /// the connection. The purchase date still lands, and with it expiry.
  nonisolated static func offlineReceiptResult(rows: [String], purchasedAt: Date?) -> Result {
    let parsed = PantryReceiptOCR.parse(
      lines: PantryReceiptOCR.itemLines(from: rows), purchasedAt: purchasedAt)
    return Result(items: parsed.candidates, confident: [], detail: "offline · typed from the label")
  }

  /// The no-network answer for a shelf: what the phone read, as pantry rows.
  ///
  /// Nothing is pre-ticked. The label text is the wording on the package
  /// rather than a product anybody sells — "Chunky Garden Vegetable" is not a
  /// pantry row — and the catalogue is the thing that turns one into the
  /// other. A row the user has to read before keeping still beats a scanner
  /// that dies with the connection.
  ///
  /// A package that showed a code and no readable print is named the way the
  /// barcode scanner already names one it cannot look up, so the two routes
  /// do not disagree in the same list.
  nonisolated static func offlineShelfResult(read: [FusedItem]) -> Result {
    var items: [PantryItem] = []
    var boxes: [UUID: CGRect] = [:]
    for row in read {
      let wording = row.parsed?.product.nilIfEmpty ?? row.labelText.nilIfEmpty
      let name = displayName(wording ?? row.gtin.map { "Code \($0.suffix(5))" } ?? "")
      guard !name.isEmpty else { continue }
      var item = PantryItem.stocked(
        name: name, quantity: nil, unit: nil, brand: row.parsed?.brand.nilIfEmpty)
      item.labelText = row.labelText.nilIfEmpty
      item.barcode = row.gtin
      if let rect = normalizedBox(wireBox(row.box)) { boxes[item.id] = rect }
      items.append(item)
    }
    return Result(
      items: items, confident: [], detail: "offline · read on this phone", boxes: boxes)
  }

  /// The wire bytes as a `Result`, or nil when they are not the Worker's
  /// shape. Split from `scan` so the decoding — the part with no network in
  /// it — is testable the same way the Worker's parser is.
  ///
  /// `purchasedAt` is the till time the phone read off the same receipt; it
  /// has to arrive here, not be patched on after, because `.stocked` counts
  /// each item's expiry from it at creation.
  nonisolated static func decodeResult(_ data: Data, purchasedAt: Date? = nil) -> Result? {
    guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
    return result(from: decoded, purchasedAt: purchasedAt)
  }

  private static func serverMessage(_ data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    return object["message"] as? String
  }

  private nonisolated static func result(from response: Response, purchasedAt: Date? = nil) -> Result {
    var items: [PantryItem] = []
    var confident: Set<UUID> = []
    var sizeOptions: [UUID: [String]] = [:]
    var needsSize: Set<UUID> = []
    var boxes: [UUID: CGRect] = [:]
    for row in response.items {
      let name = displayName(row.name)
      guard !name.isEmpty else { continue }
      var item = PantryItem.stocked(
        name: name,
        quantity: row.quantity,
        unit: row.unit,
        brand: row.brand,
        purchasedAt: purchasedAt
      )
      item.imageURL = row.imageUrl ?? PantryProductImage.urlString(for: name)
      item.packageSize = row.size?.text
      item.itemDescription = row.description
      // The aisle comes from the catalogue when the label matched, and from
      // the keyword classifier when it did not. The catalogue's answer is
      // better: it is the section a real product is filed under rather than
      // a guess from the words in a name.
      if let aisle = row.aisle.flatMap(GroceryAisle.init(rawValue:)) {
        item.categoryIcon = aisle.icon
      }
      item.catalogItemID = row.itemId
      item.labelText = row.labelText
      // The code the phone read and the Worker echoed back. The offline
      // path keeps it, so this path has to as well: it is what the review
      // screen's barcode teaching and any later barcode scan key on.
      item.barcode = row.barcode
      if let options = row.sizeOptions, !options.isEmpty {
        sizeOptions[item.id] = options
        if row.needsSizeConfirmation == true { needsSize.insert(item.id) }
      }
      if let box = normalizedBox(row.box) { boxes[item.id] = box }
      items.append(item)
      // The same bar the old visual gate used. Below it the row is listed but
      // not ticked, so a guess never lands in the pantry unread.
      //
      // A row that matched nothing in the catalogue is never ticked whatever
      // its confidence says: the words were read clearly and still named no
      // product anybody sells, which is exactly the row a person should look
      // at. (The Worker caps these too; this is the same rule stated where
      // the ticking happens.)
      if (row.confidence ?? 0) >= 0.6, row.matched != false { confident.insert(item.id) }
    }
    var detail: String?
    if let model = response.model {
      let short = model.split(separator: "/").last.map(String.init) ?? model
      detail = response.ms.map { "\(short) · \($0) ms" } ?? short
    }
    return Result(
      items: items, confident: confident, detail: detail,
      sizeOptions: sizeOptions, needsSize: needsSize, store: response.store, boxes: boxes)
  }

  /// A wire box as a normalized rect, or nil for anything doubtful.
  ///
  /// The Worker already validated shape and range; this re-checks anyway,
  /// because a marker drawn from a bad rect points the user at the wrong
  /// jar with total conviction, and nil merely means no marker.
  nonisolated static func normalizedBox(_ values: [Double]?) -> CGRect? {
    guard let values, values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
    let x0 = min(max(values[0], 0), 1)
    let y0 = min(max(values[1], 0), 1)
    let x1 = min(max(values[2], 0), 1)
    let y1 = min(max(values[3], 0), 1)
    guard x1 - x0 >= 0.02, y1 - y0 >= 0.02 else { return nil }
    return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }

  /// "whole milk" as the server sends it becomes "Whole milk" for a pantry row.
  /// Sentence case rather than title case: the pantry reads as a list a person
  /// wrote, and "Whole Milk" reads as a catalogue entry.
  nonisolated static func displayName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return "" }
    return String(first).uppercased() + trimmed.dropFirst()
  }
}

// MARK: - Frame preparation

enum ScanFrame {
  /// The longest edge a scan frame is sent at.
  ///
  /// The vision model resizes anything larger before it looks at it, so the
  /// extra pixels buy nothing and cost upload seconds on the connection a
  /// kitchen actually has. 1280 keeps a shelf's price labels legible; 0.78
  /// spends a little more of the upload on the small type those labels are
  /// set in — compression artefacts land on exactly the glyphs the model
  /// needs — while a typical frame stays comfortably under half a megabyte.
  static let maxEdge: CGFloat = 1280
  static let quality: CGFloat = 0.78

  /// The longest edge the *phone* reads at, which is not the same number.
  ///
  /// The two frames are limited by different things. A vision model resizes
  /// anything larger before it looks, so uploading more than 1280 buys
  /// nothing; Vision's own OCR and its barcode decoder are limited by exactly
  /// the detail that resize throws away. Small print on a shelf label is a
  /// few pixels tall at 1280 and comfortably legible at 2400, and a barcode
  /// — bars a third of a millimetre wide — needs every pixel it can get.
  /// This frame never leaves the phone, so its size costs upload nothing.
  static let readingMaxEdge: CGFloat = 2400
  static let readingQuality: CGFloat = 0.9

  /// Downscaled, re-oriented JPEG bytes for one captured photo.
  ///
  /// `UIImage.jpegData` alone is not enough: a photo straight off the camera
  /// carries its rotation in EXIF, and the model reads the pixels, so a shelf
  /// shot in portrait arrived on its side and was described as one.
  static func jpeg(
    from image: UIImage, maxEdge: CGFloat = maxEdge, quality: CGFloat = quality
  ) -> Data? {
    let size = image.size
    guard size.width > 0, size.height > 0 else { return nil }
    let scale = min(1, maxEdge / max(size.width, size.height))
    let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    format.opaque = true
    let redrawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    return redrawn.jpegData(compressionQuality: quality)
  }

  /// The same frame, kept big, for the reading the phone does itself.
  static func readingJPEG(from image: UIImage) -> Data? {
    jpeg(from: image, maxEdge: readingMaxEdge, quality: readingQuality)
  }
}
