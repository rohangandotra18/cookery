import AVFoundation
import Foundation
import Vision

/// Grocery barcode normalization. UPC-A, EAN-13, UPC-E, and GS1 wrap the same GTIN.
enum BarcodeCodec {
  /// What an eight-digit payload actually is.
  ///
  /// UPC-E and EAN-8 are both eight digits and there is no way to tell them
  /// apart from the digits alone — every UPC-E is also a syntactically valid
  /// EAN-8. They are different GTINs, so guessing wrong looks up a different
  /// product. The scanner knows which symbology it read; this carries that
  /// answer to the one place it matters.
  enum EightDigitReading {
    case ean8
    case upce
    case unknown

    init(_ symbology: VNBarcodeSymbology) {
      switch symbology {
      case .ean8: self = .ean8
      case .upce: self = .upce
      default: self = .unknown
      }
    }

    init(_ type: AVMetadataObject.ObjectType) {
      switch type {
      case .ean8: self = .ean8
      case .upce: self = .upce
      default: self = .unknown
      }
    }
  }

  static var visionSymbologies: [VNBarcodeSymbology] {
    [
      .ean8, .ean13, .upce, .code128, .code39, .code93, .itf14, .i2of5, .codabar,
      .qr, .dataMatrix, .pdf417, .gs1DataBar, .gs1DataBarExpanded, .gs1DataBarLimited,
    ]
  }

  static var metadataTypes: [AVMetadataObject.ObjectType] {
    [
      .ean8, .ean13, .upce, .code128, .code39, .code93, .code39Mod43, .itf14,
      .interleaved2of5, .codabar, .qr, .dataMatrix, .pdf417,
    ]
  }

  static func payload(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let gtin = gs1GTIN(in: trimmed) { return gtin }
    let digits = trimmed.filter(\.isNumber)
    if digits.count >= 6 { return digits }
    return trimmed
  }

  /// The 2-D carriers. Their payloads are URLs, serials and JSON far more
  /// often than bare product codes, so a digit run inside one is never
  /// promoted to a GTIN — a promo QR whose URL digits happen to pass a
  /// check digit would otherwise stand a phantom item on the shelf at full
  /// confidence. The one exception is a GS1 Application Identifier payload,
  /// "01" plus fourteen digits: that is a GTIN by construction, whatever
  /// symbology carried it.
  private static let matrixSymbologies: Set<VNBarcodeSymbology> = [.qr, .dataMatrix, .pdf417]

  /// `isReliableGrocery` with the carrier known: a linear retail symbology
  /// answers as before; a 2-D code is only reliable through the GS1 path.
  static func isReliableGrocery(_ raw: String, symbology: VNBarcodeSymbology) -> Bool {
    if matrixSymbologies.contains(symbology) {
      guard let gtin = gs1GTIN(in: raw) else { return false }
      return hasValidCheckDigit(gtin)
    }
    return isReliableGrocery(raw)
  }

  /// True for grocery GTINs whose check digit is valid. Rejects short OCR fragments.
  static func isReliableGrocery(_ raw: String) -> Bool {
    if let gtin = gs1GTIN(in: raw) {
      return hasValidCheckDigit(gtin)
    }
    guard let seed = payload(raw) else { return false }
    let digits = seed.filter(\.isNumber)
    guard digits.count == seed.count else { return false }
    switch digits.count {
    case 8:
      // Either reading is legitimate grocery packaging; accept whichever one
      // passes its own check digit.
      if expandUPCE(digits) != nil { return true }
      return hasValidCheckDigit(digits)
    case 12, 13, 14:
      if hasValidCheckDigit(digits) { return true }
      return hasValidCheckDigit(canonical(digits))
    default:
      return false
    }
  }

  static func hasValidCheckDigit(_ digits: String) -> Bool {
    let d = digits.filter(\.isNumber)
    guard d.count >= 8, let last = d.last else { return false }
    return eanCheckDigit(String(d.dropLast())) == String(last)
  }

  static func canonical(_ raw: String, reading: EightDigitReading = .unknown) -> String {
    let seed = payload(raw) ?? raw.filter(\.isNumber)
    if seed.count == 8 { return canonicalEightDigit(seed, reading: reading) }
    if seed.count == 12 { return padEAN13(seed) }
    if seed.count == 14, seed.hasPrefix("0") { return String(seed.dropFirst()) }
    if seed.count == 14 { return seed }
    return seed
  }

  static func canonical(_ raw: String, symbology: VNBarcodeSymbology) -> String {
    canonical(raw, reading: EightDigitReading(symbology))
  }

  static func canonical(_ raw: String, metadataType: AVMetadataObject.ObjectType) -> String {
    canonical(raw, reading: EightDigitReading(metadataType))
  }

  /// An EAN-8 is already a GTIN and must be left alone. A UPC-E is shorthand
  /// and has to be expanded before anything will recognise it.
  ///
  /// With no symbology to go on, expansion happens only when the UPC-E reading
  /// checks out *and* the EAN-8 reading does not — so a real EAN-8 is never
  /// rewritten into a GTIN belonging to some other product. Ambiguous codes
  /// keep their eight digits here; `lookupKeys` still offers both readings to
  /// the catalog, which is the right place to try two possibilities.
  private static func canonicalEightDigit(_ digits: String, reading: EightDigitReading) -> String {
    switch reading {
    case .ean8:
      return digits
    case .upce:
      return expandUPCE(digits).map(padEAN13) ?? digits
    case .unknown:
      guard let expanded = expandUPCE(digits), !hasValidCheckDigit(digits) else { return digits }
      return padEAN13(expanded)
    }
  }

  static func lookupKeys(_ raw: String) -> [String] {
    var keys: [String] = []
    func add(_ value: String) {
      guard !value.isEmpty, !keys.contains(value) else { return }
      keys.append(value)
    }
    add(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    let digits = payload(raw) ?? raw.filter(\.isNumber)
    add(digits)
    let canon = canonical(raw)
    add(canon)
    if canon.count == 13, canon.hasPrefix("0") {
      add(String(canon.dropFirst()))
    }
    if digits.count == 12 {
      add(padEAN13(digits))
    }
    if digits.count == 8, let expanded = expandUPCE(digits) {
      add(expanded)
      add(padEAN13(expanded))
    }
    if digits.count == 14 {
      add(String(digits.dropFirst()))
    }
    return keys
  }

  static func eanCheckDigit(_ body: String) -> String? {
    let digits = body.filter(\.isNumber).compactMap { Int(String($0)) }
    guard !digits.isEmpty else { return nil }
    var sum = 0
    for (index, digit) in digits.reversed().enumerated() {
      sum += digit * (index.isMultiple(of: 2) ? 3 : 1)
    }
    return String((10 - (sum % 10)) % 10)
  }

  static func expandUPCE(_ upce: String) -> String? {
    let digits = upce.filter(\.isNumber)
    let ns: Character
    let six: [Character]
    let check: Character?
    if digits.count == 8 {
      ns = digits.first ?? "0"
      six = Array(digits.dropFirst().prefix(6))
      check = digits.last
    } else if digits.count == 6 {
      ns = "0"
      six = Array(digits)
      check = nil
    } else {
      return nil
    }
    guard six.count == 6 else { return nil }
    let last = six[5]
    let body: String
    switch last {
    case "0", "1", "2":
      body = "\(ns)\(six[0])\(six[1])\(last)0000\(six[2])\(six[3])\(six[4])"
    case "3":
      body = "\(ns)\(six[0])\(six[1])\(six[2])00000\(six[3])\(six[4])"
    case "4":
      body = "\(ns)\(six[0])\(six[1])\(six[2])\(six[3])00000\(six[4])"
    default:
      body = "\(ns)\(six[0])\(six[1])\(six[2])\(six[3])\(six[4])0000\(last)"
    }
    guard body.count == 11, let computed = eanCheckDigit(body) else { return nil }
    // A supplied check digit that disagrees means this was never a UPC-E.
    // Returning the expansion anyway — as this did until the disagreement was
    // noticed and then ignored — hands back a GTIN for a different product.
    if let check, String(check) != computed { return nil }
    return body + computed
  }

  private static func padEAN13(_ upc: String) -> String {
    let digits = upc.filter(\.isNumber)
    if digits.count == 13 { return digits }
    if digits.count == 12 { return "0" + digits }
    return digits
  }

  private static func gs1GTIN(in raw: String) -> String? {
    let compact = raw.filter { !$0.isWhitespace && $0 != "(" && $0 != ")" }
    let pattern = #"01(\d{14})"#
    guard let match = compact.range(of: pattern, options: .regularExpression) else { return nil }
    let captured = String(compact[match]).suffix(14)
    return String(captured)
  }
}
