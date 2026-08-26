import CoreNFC
import SwiftUI
import UIKit

/// NFC tag scanner for grocery products with embedded NFC tags.
///
/// This is the phone-accessible version of the RFID approach used in Penn
/// State's smart inventory research. Many modern grocery products — especially
/// premium brands, pharmacy items, and retailer-tagged goods — carry NFC tags
/// that can be read by holding the phone near them.
///
/// NFC reads are instant and require no line-of-sight, unlike camera scanning.
/// The tag's NDEF payload typically contains a URI (e.g. a product page) or
/// text that can be used to identify the product.
///
/// The scanner reads one tag at a time (an iOS limitation) but stays open for
/// batch scanning — tap "Scan another" after each read, then "Done" to commit
/// the accumulated items.
struct NFCTagScannerView: View {
  var onFinish: ([NFCScanResult]) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var scanner: NFCReader?
  @State private var results: [NFCScanResult] = []
  @State private var status: String = "Hold your phone near an NFC tag"
  @State private var isScanning = false

  var body: some View {
    NavigationStack {
    VStack(spacing: 24) {
      Spacer()

      Image(systemName: "wave.3.right.circle.fill")
        .font(.system(size: 80))
        .foregroundStyle(isScanning ? Theme.terracotta : Theme.ink.opacity(0.3))
        .symbolEffect(.bounce, value: isScanning)

      Text(status)
        .font(.headline)
        .foregroundStyle(Theme.ink)
        .multilineTextAlignment(.center)

      if !results.isEmpty {
        ScrollView {
          VStack(spacing: 8) {
            ForEach(results) { result in
              HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(Theme.sage)
                VStack(alignment: .leading, spacing: 2) {
                  Text(result.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                  Text(result.payloadDescription)
                    .font(.caption)
                    .foregroundStyle(Theme.ink.opacity(0.5))
                }
                Spacer()
              }
              .padding(.horizontal, 16)
              .padding(.vertical, 10)
              .background(Theme.cream, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
          }
        }
        .frame(maxHeight: 240)
        .padding(.horizontal, 20)
      }

      Spacer()

      Button(action: startScan) {
        Label(isScanning ? "Scanning…" : "Scan NFC tag", systemImage: "wave.3.right")
          .font(.headline)
          .frame(maxWidth: .infinity, minHeight: 52)
          .foregroundStyle(Theme.cream)
          .background(isScanning ? Theme.sage.opacity(0.6) : Theme.terracotta, in: RoundedRectangle(cornerRadius: 16))
      }
      .disabled(isScanning)
      .padding(.horizontal, 20)

      if !results.isEmpty {
        Button("Done (\(results.count))") {
          onFinish(results)
          dismiss()
        }
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(Theme.ink)
        .background(Theme.sage, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
      }
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("NFC Scan")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          scanner?.stop()
          dismiss()
        }
      }
    }
    }
  }

  private func startScan() {
    guard NFCReader.readingAvailable else {
      status = "NFC is not available on this device."
      return
    }
    isScanning = true
    status = "Hold your phone near an NFC tag"
    let reader = NFCReader { result in
      isScanning = false
      switch result {
      case .read(let scan):
        results.append(scan)
        status = "Read \(scan.displayName). Tap again for more."
      case .notSupported:
        status = "NFC is not available on this device."
      case .invalid:
        status = "Tag has no readable product data."
      case .cancelled:
        status = "Scan cancelled. Tap to try again."
      }
    }
    scanner = reader
    reader.start()
  }
}

/// One NFC scan result, carrying whatever identity the tag provided.
///
/// `Sendable` because it is produced on the reader session's own queue and has
/// to reach the main actor to become a review row. Three optional strings and a
/// UUID; nothing here is reference-typed.
struct NFCScanResult: Identifiable, Equatable, Sendable {
  let id = UUID()
  /// URI from the tag, if it carried one (e.g. a product page URL).
  var uri: String?
  /// Text payload, if the tag carried NDEF text.
  var text: String?
  /// A barcode embedded in the NDEF payload, if present.
  var barcode: String?

  var displayName: String {
    if let barcode, let product = PantryStore.shared.peekBarcodeProduct(barcode: barcode) {
      return product.name
    }
    if let text, !text.isEmpty { return text }
    if let uri, !uri.isEmpty { return uri }
    return "NFC Tag"
  }

  var payloadDescription: String {
    if let barcode { return "Barcode: \(barcode)" }
    if let uri { return uri }
    if let text { return "Text tag" }
    return "Unknown payload"
  }

  func toPantryItem() -> PantryItem {
    if let barcode, let product = PantryStore.shared.peekBarcodeProduct(barcode: barcode) {
      return PantryItem.stocked(name: product.name, barcode: barcode, brand: product.brand)
    }
    if let text, !text.isEmpty {
      return PantryItem.stocked(name: text)
    }
    return PantryItem.stocked(name: "NFC Tag")
  }
}

/// Wraps NFCNDEFReaderSession with a simple callback interface.
final class NFCReader: NSObject, NFCNDEFReaderSessionDelegate {
  enum Result: Sendable {
    case read(NFCScanResult)
    case notSupported
    case invalid
    case cancelled
  }

  /// `@MainActor` in the type, so the compiler enforces what the callback
  /// actually does: the closure installed by `NFCTagScannerView` writes SwiftUI
  /// `@State`. Declaring it here is what turns the old silent off-main write
  /// into something that would not compile.
  private let onResult: @MainActor @Sendable (Result) -> Void
  private var session: NFCNDEFReaderSession?

  static var readingAvailable: Bool {
    NFCNDEFReaderSession.readingAvailable
  }

  init(onResult: @escaping @MainActor @Sendable (Result) -> Void) {
    self.onResult = onResult
  }

  /// Every result goes through here, on the main queue.
  ///
  /// `NFCNDEFReaderSession` was created with `queue: nil`, which Apple
  /// documents as "the session creates a serial dispatch queue for you" — so
  /// every delegate callback arrives off the main thread. The closure they were
  /// being handed to writes SwiftUI `@State` (`isScanning`, `results`,
  /// `status`), and nothing in the chain hopped: the compiler cannot catch it
  /// because a nonisolated call into a nonisolated closure is legal all the way
  /// down. The result was an unsynchronised append to the results array and
  /// SwiftUI state written off-main — a missed redraw, a button stuck on
  /// "Scanning…", or an AttributeGraph trap.
  ///
  /// `BarcodeCaptureController` in `BarcodeScannerView` already hops for the
  /// same reason; this is the convention it follows.
  private func deliver(_ result: Result) {
    Task { @MainActor [onResult] in onResult(result) }
  }

  func start() {
    guard NFCNDEFReaderSession.readingAvailable else {
      deliver(.notSupported)
      return
    }
    let session = NFCNDEFReaderSession(
      delegate: self,
      queue: nil,
      invalidateAfterFirstRead: true
    )
    session.alertMessage = "Hold your phone near the NFC tag."
    session.begin()
    self.session = session
  }

  func stop() {
    session?.invalidate()
    session = nil
  }

  // MARK: - NFCNDEFReaderSessionDelegate

  func readerSession(_ session: NFCNDEFReaderSession, didDetectNDEFs messages: [NFCNDEFMessage]) {
    for message in messages {
      for record in message.records {
        if let result = parse(record) {
          deliver(.read(result))
          return
        }
      }
    }
    deliver(.invalid)
  }

  func readerSession(_ session: NFCNDEFReaderSession, didInvalidateWithError error: Error) {
    if let nfcError = error as? NFCReaderError,
      nfcError.code == .readerSessionInvalidationErrorUserCanceled
    {
      deliver(.cancelled)
      return
    }
    if let nfcError = error as? NFCReaderError,
      nfcError.code == .readerSessionInvalidationErrorFirstNDEFTagRead
    {
      // Session invalidated after first read — this is normal.
      return
    }
    deliver(.invalid)
  }

  // MARK: - NDEF parsing

  private func parse(_ record: NFCNDEFPayload) -> NFCScanResult? {
    let typeString = String(data: record.type, encoding: .utf8) ?? ""
    // URI record — may contain a product page or a barcode URI.
    if record.typeNameFormat == .nfcWellKnown, typeString == "U" {
      let uri = uriPayload(record.payload)
      if let uri {
        // Check if the URI contains a barcode (e.g. gs1.org links).
        if let barcode = extractBarcode(from: uri) {
          return NFCScanResult(uri: uri, text: nil, barcode: barcode)
        }
        return NFCScanResult(uri: uri, text: nil, barcode: nil)
      }
    }
    // Text record.
    if record.typeNameFormat == .nfcWellKnown, typeString == "T" {
      let text = textPayload(record.payload)
      if let text, !text.isEmpty {
        if let barcode = extractBarcode(from: text) {
          return NFCScanResult(uri: nil, text: text, barcode: barcode)
        }
        return NFCScanResult(uri: nil, text: text, barcode: nil)
      }
    }
    // External type — some retail tags use custom types.
    if record.typeNameFormat == .nfcExternal {
      let text = String(data: record.payload, encoding: .utf8)
      if let text, !text.isEmpty {
        if let barcode = extractBarcode(from: text) {
          return NFCScanResult(uri: nil, text: text, barcode: barcode)
        }
        return NFCScanResult(uri: nil, text: text, barcode: nil)
      }
    }
    return nil
  }

  /// Decode a well-known URI payload (NFC RTD-URI).
  private func uriPayload(_ data: Data) -> String? {
    guard data.count >= 1 else { return nil }
    let prefixCode = data[0]
    let prefixes: [UInt8: String] = [
      0: "", 1: "http://www.", 2: "https://www.", 3: "http://", 4: "https://",
      5: "tel:", 6: "mailto:", 7: "ftp://anonymous@", 8: "ftp://ftp.",
    ]
    let prefix = prefixes[prefixCode] ?? ""
    guard let suffix = String(data: data.dropFirst(), encoding: .utf8) else { return nil }
    return prefix + suffix
  }

  /// Decode a well-known text payload (NFC RTD-TEXT).
  private func textPayload(_ data: Data) -> String? {
    guard data.count >= 2 else { return nil }
    let status = data[0]
    let languageCodeLength = Int(status & 0x3F)
    guard data.count > 1 + languageCodeLength else { return nil }
    let textData = data.dropFirst(1 + languageCodeLength)
    return String(data: textData, encoding: .utf8)
  }

  /// Extract a numeric barcode from a URI or text string.
  private func extractBarcode(from text: String) -> String? {
    // Look for 8-14 digit sequences that pass check-digit validation.
    let digitRuns = text.split(whereSeparator: { !$0.isNumber }).filter { $0.count >= 8 && $0.count <= 14 }
    for run in digitRuns {
      let digits = String(run)
      if BarcodeCodec.isReliableGrocery(digits) {
        return BarcodeCodec.canonical(digits)
      }
    }
    return nil
  }
}
