import SwiftUI

/// Cupboard, one shelf, a lidded jar. Matches the Cookery app icon.
///
/// Proportions are fractions of the square's side, measured off the icon artwork.
struct PantryMark: View {
  var color: Color = Theme.terracotta

  var body: some View {
    Canvas { context, size in
      let side = min(size.width, size.height)
      let origin = CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2)
      let line = side * 0.0352

      let cabinet = CGRect(
        x: origin.x + side * 0.2972,
        y: origin.y + side * 0.1257,
        width: side * 0.4047,
        height: side * 0.6917
      )
      context.stroke(
        Path(roundedRect: cabinet, cornerRadius: cabinet.width * 0.188),
        with: .color(color),
        style: StrokeStyle(lineWidth: line)
      )

      // Shelf, running the full outer width of the cabinet.
      let shelfY = cabinet.minY + cabinet.height * 0.4925
      var shelf = Path()
      shelf.move(to: CGPoint(x: cabinet.minX - line / 2, y: shelfY))
      shelf.addLine(to: CGPoint(x: cabinet.maxX + line / 2, y: shelfY))
      context.stroke(shelf, with: .color(color), style: StrokeStyle(lineWidth: line))

      // Jar, rounder at the shoulders than the base. It overlaps the shelf by a
      // hairline so the two read as one silhouette.
      let jarWidth = cabinet.width * 0.3492
      let jarHeight = cabinet.height * 0.2067
      let jarBottom = shelfY - line * 0.44
      let jar = CGRect(
        x: cabinet.minX + cabinet.width * 0.1711,
        y: jarBottom - jarHeight,
        width: jarWidth,
        height: jarHeight
      )
      context.fill(
        UnevenRoundedRectangle(
          topLeadingRadius: jarWidth * 0.321,
          bottomLeadingRadius: jarWidth * 0.265,
          bottomTrailingRadius: jarWidth * 0.265,
          topTrailingRadius: jarWidth * 0.321
        ).path(in: jar),
        with: .color(color)
      )

      let lidWidth = jarWidth * 0.783
      let lidHeight = line * 1.033
      let lid = CGRect(
        x: jar.midX - lidWidth / 2,
        y: jar.minY - line * 0.183 - lidHeight,
        width: lidWidth,
        height: lidHeight
      )
      context.fill(
        Path(roundedRect: lid, cornerRadius: lidHeight * 0.392),
        with: .color(color)
      )

      // Feet, capsule-ended, tucked up into the cabinet's bottom rail.
      let legInset = cabinet.width * 0.1291
      for x in [cabinet.minX + legInset, cabinet.maxX - legInset] {
        var leg = Path()
        leg.move(to: CGPoint(x: x, y: cabinet.maxY))
        leg.addLine(to: CGPoint(x: x, y: cabinet.maxY + line))
        context.stroke(
          leg,
          with: .color(color),
          style: StrokeStyle(lineWidth: line, lineCap: .round)
        )
      }
    }
    .aspectRatio(1, contentMode: .fit)
    .accessibilityHidden(true)
  }
}

#Preview {
  PantryMark()
    .frame(width: 120, height: 120)
    .padding(40)
    .background(Theme.parchment)
}
