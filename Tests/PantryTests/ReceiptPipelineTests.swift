import CoreGraphics
import Foundation
import Testing

@testable import Cookery

/// The receipt path's reading half: fragments into rows, rows into the
/// offline fallback, and the purchase date riding the decode into expiry.
///
/// The recognition itself (Vision on real pixels) is measured by
/// `scripts/receipt_bench.py`, not here — these tests pin the plumbing that
/// turns what Vision returns into what the rest of the app consumes, because
/// that is the part a refactor can quietly break.
struct ReceiptRowMergingTests {
  private func fragment(_ text: String, x: CGFloat, y: CGFloat, h: CGFloat = 0.03)
    -> ReceiptFrameOCR.Fragment
  {
    ReceiptFrameOCR.Fragment(text: text, box: CGRect(x: x, y: y, width: 0.2, height: h))
  }

  @Test func nameAndPriceOnOneLineJoinLeftToRight() {
    // Vision reports the price as its own observation at the right margin,
    // at (almost) the same height. The parser needs them as one row.
    let rows = ReceiptFrameOCR.mergedRows([
      fragment("3.48", x: 0.75, y: 0.700),
      fragment("GV WHL MLK GAL", x: 0.05, y: 0.702),
    ])
    #expect(rows == ["GV WHL MLK GAL 3.48"])
  }

  @Test func separateLinesStayTopToBottom() {
    let rows = ReceiptFrameOCR.mergedRows([
      fragment("BAN", x: 0.05, y: 0.50),
      fragment("WALMART", x: 0.30, y: 0.90),
      fragment("GV WHL MLK GAL", x: 0.05, y: 0.70),
    ])
    #expect(rows == ["WALMART", "GV WHL MLK GAL", "BAN"])
  }

  @Test func nearbyButDistinctLinesDoNotMerge() {
    // Two receipt rows one line apart: centres differ by more than half a
    // line height, so they must not collapse into one row.
    let rows = ReceiptFrameOCR.mergedRows([
      fragment("LG EGGS 18CT", x: 0.05, y: 0.660),
      fragment("GV WHL MLK GAL", x: 0.05, y: 0.700),
    ])
    #expect(rows.count == 2)
  }

  @Test func receiptTextGateNeedsTwoWordyRows() {
    #expect(ReceiptFrameOCR.looksLikeReceiptText(["WALMART", "GV WHL MLK GAL 3.48"]))
    #expect(!ReceiptFrameOCR.looksLikeReceiptText(["7", "-", "3.48"]))
    #expect(!ReceiptFrameOCR.looksLikeReceiptText([]))
    // One legible row alone is not a receipt — it is a label or a glare
    // artefact, and the photo path judges those better.
    #expect(!ReceiptFrameOCR.looksLikeReceiptText(["MILK"]))
  }
}

struct ReceiptOfflineFallbackTests {
  @Test func offlineRowsBecomeUntickedItems() {
    let result = ScanService.offlineReceiptResult(
      rows: [
        "WALMART", "SUPERCENTER #2251", "555 MAIN ST",
        "GV WHL MLK GAL 3.48", "TOTAL 23.88", "VISA ****1234",
      ],
      purchasedAt: nil)
    // The item row survives as an (abbreviated) candidate; the header — store
    // name, branch number, street address — and the totals and payment rows
    // do not. Nothing is pre-ticked: these names are the till's, and the
    // user has to read them before they land.
    #expect(result.items.count == 1)
    #expect(result.items[0].name.lowercased().contains("whl mlk"))
    #expect(result.confident.isEmpty)
  }

  @Test func offlinePurchaseDateDrivesExpiry() throws {
    let purchased = try #require(
      Calendar.current.date(byAdding: .day, value: -3, to: .now))
    let result = ScanService.offlineReceiptResult(
      rows: ["GV WHL MLK GAL 3.48"], purchasedAt: purchased)
    let item = try #require(result.items.first)
    #expect(item.purchasedAt == purchased)
    // Shelf life counts from the till, not from the scan: an expiry computed
    // from `.now` would land days later than one computed from Saturday's
    // receipt read on Tuesday.
    let fromPurchase = PantryShelfLife.defaultExpiry(for: item.name, from: purchased)
    #expect(item.expiryDate == fromPurchase)
  }
}

struct ReceiptDecodePurchasedAtTests {
  private let wire = """
    {"items":[{"name":"whole milk","quantity":1,"unit":"items","confidence":0.9}],
     "mode":"receipt","store":"Walmart","model":"@cf/meta/llama-3.3-70b-instruct-fp8-fast","ms":900}
    """

  @Test func purchasedAtThreadsIntoDecodedItems() throws {
    let purchased = try #require(
      Calendar.current.date(byAdding: .day, value: -2, to: .now))
    let result = try #require(
      ScanService.decodeResult(Data(wire.utf8), purchasedAt: purchased))
    let item = try #require(result.items.first)
    #expect(item.purchasedAt == purchased)
    #expect(item.expiryDate == PantryShelfLife.defaultExpiry(for: "whole milk", from: purchased))
  }

  @Test func decodeWithoutADateKeepsTodayAnchoring() throws {
    let result = try #require(ScanService.decodeResult(Data(wire.utf8)))
    #expect(result.items.first?.purchasedAt == nil)
  }
}

