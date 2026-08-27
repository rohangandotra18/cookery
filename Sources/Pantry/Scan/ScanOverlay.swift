import SwiftUI
import UIKit

/// One recognised item, placed on the captured frame.
///
/// The rect is in *image* space — normalized 0-1, origin top-left, exactly as
/// the Worker sends it — and is mapped into view space at draw time, because
/// the frozen photo is shown aspect-fill and the crop depends on the screen.
struct ScanMarker: Identifiable, Equatable {
  let id: UUID
  var name: String
  var quantity: Double?
  var rect: CGRect
  var confident: Bool

  var label: String {
    if let quantity, quantity > 1 {
      let count =
        quantity == quantity.rounded()
        ? String(Int(quantity)) : String(quantity)
      return "\(name) ×\(count)"
    }
    return name
  }
}

/// The coordinate arithmetic for drawing on an aspect-filled photo.
///
/// Pure functions, because the failure mode of overlay math is a marker
/// pointing at the wrong jar with total conviction, and the only way to keep
/// that from regressing is tests with hand-checked numbers.
enum ScanGeometry {
  /// Where a normalized image rect lands in a view showing that image
  /// aspect-fill (scaled to cover, centred, edges cropped).
  static func fillRect(normalized: CGRect, imageSize: CGSize, viewSize: CGSize) -> CGRect {
    guard imageSize.width > 0, imageSize.height > 0, viewSize.width > 0, viewSize.height > 0
    else { return .zero }
    let scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
    let shownWidth = imageSize.width * scale
    let shownHeight = imageSize.height * scale
    let offsetX = (viewSize.width - shownWidth) / 2
    let offsetY = (viewSize.height - shownHeight) / 2
    return CGRect(
      x: normalized.minX * shownWidth + offsetX,
      y: normalized.minY * shownHeight + offsetY,
      width: normalized.width * shownWidth,
      height: normalized.height * shownHeight
    )
  }

  /// Markers for one scan, in the order the items arrived.
  static func markers(for result: ScanService.Result) -> [ScanMarker] {
    result.items.compactMap { item in
      guard let rect = result.boxes[item.id] else { return nil }
      return ScanMarker(
        id: item.id,
        name: item.name,
        quantity: item.quantity,
        rect: rect,
        confident: result.confident.contains(item.id)
      )
    }
  }

  /// A marker whose visible part is a sliver is noise — the box sits in the
  /// strip the aspect-fill crop discarded.
  static func isWorthDrawing(_ rect: CGRect, in viewSize: CGSize) -> Bool {
    let visible = rect.intersection(CGRect(origin: .zero, size: viewSize))
    return !visible.isNull && visible.width >= 24 && visible.height >= 24
  }
}

/// The recognised items, drawn where they were seen on the frozen frame.
///
/// Confident rows get a solid sage box; guesses a dashed white one — the
/// stroke itself says "check this one". Labels pop in staggered so five
/// results read as five, not as one blink.
struct ScanMarkerOverlay: View {
  var markers: [ScanMarker]
  var imageSize: CGSize
  var revealed: Bool

  var body: some View {
    GeometryReader { geo in
      ForEach(Array(markers.enumerated()), id: \.element.id) { index, marker in
        let rect = ScanGeometry.fillRect(
          normalized: marker.rect, imageSize: imageSize, viewSize: geo.size)
        if ScanGeometry.isWorthDrawing(rect, in: geo.size) {
          MarkerBox(marker: marker, rect: rect, viewSize: geo.size, revealed: revealed)
            .animation(
              .spring(duration: 0.38, bounce: 0.28).delay(Double(index) * 0.07),
              value: revealed)
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

private struct MarkerBox: View {
  var marker: ScanMarker
  var rect: CGRect
  var viewSize: CGSize
  var revealed: Bool

  var body: some View {
    let visible = rect.intersection(CGRect(origin: .zero, size: viewSize))
    ZStack(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: 10)
        .stroke(
          marker.confident ? Theme.olive : .white.opacity(0.9),
          style: StrokeStyle(
            lineWidth: 2.5, dash: marker.confident ? [] : [7, 5])
        )
        .frame(width: visible.width, height: visible.height)
        .position(x: visible.midX, y: visible.midY)

      label
        .position(labelPosition(for: visible))
    }
    .opacity(revealed ? 1 : 0)
    .scaleEffect(revealed ? 1 : 0.85, anchor: UnitPoint(
      x: visible.midX / max(viewSize.width, 1),
      y: visible.midY / max(viewSize.height, 1)))
  }

  private var label: some View {
    Text(marker.label)
      .font(.footnote.weight(.bold))
      .lineLimit(1)
      .foregroundStyle(marker.confident ? Theme.ink : .white)
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(marker.confident ? Theme.olive : Color.black.opacity(0.6), in: Capsule())
      .fixedSize()
  }

  /// The label sits above its box when there is headroom, inside it when the
  /// box touches the top of the screen, and never off either side edge.
  private func labelPosition(for box: CGRect) -> CGPoint {
    let estimatedWidth = CGFloat(marker.label.count) * 8 + 24
    let y = box.minY >= 34 ? box.minY - 16 : box.minY + 18
    let x = min(max(box.minX + estimatedWidth / 2, 12 + estimatedWidth / 2),
                viewSize.width - estimatedWidth / 2 - 12)
    return CGPoint(x: x, y: y)
  }
}

/// A sage band sweeping down the frozen photo while the Worker reads it —
/// the "scanning" verb, drawn. The photo underneath is the answer to "what
/// is it scanning": exactly this frame, not the live view behind it.
struct ScanSweep: View {
  @State private var progress: CGFloat = -0.25

  var body: some View {
    GeometryReader { geo in
      LinearGradient(
        colors: [.clear, Theme.olive.opacity(0.35), Theme.olive.opacity(0.65), .clear],
        startPoint: .top, endPoint: .bottom
      )
      .frame(height: geo.size.height * 0.24)
      .offset(y: progress * geo.size.height)
      .onAppear {
        withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: false)) {
          progress = 1.05
        }
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// One frame of white, gone in a third of a second: the shutter click made
/// visible, so a tap that took a photo never reads as a tap that did nothing.
struct ShutterFlash: View {
  var trigger: Int
  @State private var visible = false

  var body: some View {
    Color.white
      .opacity(visible ? 0.8 : 0)
      .ignoresSafeArea()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .onChange(of: trigger) {
        var off = Transaction()
        off.disablesAnimations = true
        withTransaction(off) { visible = true }
        withAnimation(.easeOut(duration: 0.32)) { visible = false }
      }
  }
}

/// Four corner brackets a step in from the edges: the frame the prompt keeps
/// telling the user to fill, drawn instead of described.
struct FramingBrackets: View {
  var body: some View {
    GeometryReader { geo in
      let inset: CGFloat = 26
      let arm: CGFloat = 30
      let rect = CGRect(origin: .zero, size: geo.size).insetBy(dx: inset, dy: inset)
      Path { path in
        for (corner, dx, dy) in [
          (CGPoint(x: rect.minX, y: rect.minY), CGFloat(1), CGFloat(1)),
          (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
          (CGPoint(x: rect.minX, y: rect.maxY), 1, -1),
          (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
        ] {
          path.move(to: CGPoint(x: corner.x, y: corner.y + dy * arm))
          path.addLine(to: corner)
          path.addLine(to: CGPoint(x: corner.x + dx * arm, y: corner.y))
        }
      }
      .stroke(.white.opacity(0.4), style: StrokeStyle(lineWidth: 3, lineCap: .round))
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
