import SwiftUI

extension RankedRecipe {
  /// The line under a recipe's name: how much of it the pantry already covers.
  ///
  /// An extension rather than something a card owns, because the caption is
  /// the same fact wherever a recipe is drawn: one that says "3 of 9
  /// ingredients" in one place and something slightly different in another
  /// reads as two different facts about the same dish.
  ///
  /// `compact` is for the two-up grid, where a column is about half a phone
  /// wide and the long form wraps to three lines under a two-line title. The
  /// grid is the only caller left now that the full-width row has gone.
  func matchCaption(compact: Bool = false) -> String {
    if isLoading {
      // A browse row knows how long the ingredient list is. What it cannot
      // know is how much of it you have: the listing endpoint is a public
      // cache with no pantry in it, and nothing goes on to fetch the bodies.
      // So "Checking…" promised an answer that never arrived — and now that
      // "All recipes" is the first thing on the tab, that was every card on
      // the screen, for ever. The count is the true thing it can say.
      if totalCount > 0 {
        return "\(totalCount) ingredient\(totalCount == 1 ? "" : "s")"
      }
      return compact ? "Checking…" : "Checking ingredients…"
    }
    if prefersExpiring {
      return compact
        ? "\(haveCount) of \(totalCount) · use it up"
        : "\(haveCount) of \(totalCount) · uses food that expires soon"
    }
    return "\(haveCount) of \(totalCount) ingredients"
  }

  /// The caption's colour. Grey while the ingredients are still unknown, so a
  /// row that has not been read does not wear the green of one that has.
  var captionColor: Color {
    isLoading ? Theme.ink.opacity(0.5) : badgeColor
  }
}

/// A recipe photo, or the plate glyph while there is not one.
///
/// The placeholder is a filled tile rather than a blank: recipe thumbnails come
/// from a corpus of a hundred thousand rows and plenty have none, and a hole in
/// the list reads as a broken row rather than a recipe without a picture.
struct RecipeThumb: View {
  let url: URL?
  var size: CGFloat = 64

  var body: some View {
    AsyncImage(url: url) { phase in
      switch phase {
      case .success(let image):
        image.resizable().scaledToFill()
      default:
        Image(systemName: "fork.knife")
          .font(.system(size: size * 0.34, weight: .light))
          .foregroundStyle(Theme.sage.opacity(0.7))
      }
    }
    .frame(width: size, height: size)
    .background(Theme.sage.opacity(0.10))
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
  }
}

/// Amber pill marking a recipe that clashes with a household diet. Advisory
/// only — allergen recipes are filtered out rather than badged.
struct DietBadge: View {
  let text: String

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 9, weight: .semibold))
      Text(text)
        .font(.caption2.weight(.semibold))
    }
    .foregroundStyle(Theme.terracotta)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(Theme.terracotta.opacity(0.12), in: Capsule())
  }
}

/// A grocery product photo — the item on white, the way a supermarket shows it.
///
/// White rather than the app's parchment on purpose: every source it draws from
/// (TheMealDB's ingredient library, Open Food Facts' front-of-pack shots) cuts
/// the product out on white, so a tinted tile behind one renders as a grey
/// halo around the item.
struct ProductThumb: View {
  let url: URL?
  var fallbackSymbol: String = "basket"
  var size: CGFloat = 48

  var body: some View {
    Group {
      if let url {
        AsyncImage(url: url) { phase in
          switch phase {
          case .success(let image):
            image
              .resizable()
              .scaledToFit()
              .padding(3)
          case .failure:
            glyph
          default:
            // Not the glyph: swapping a symbol in and then a photo over it is
            // two visible changes per row on every scroll.
            Color.clear
          }
        }
      } else {
        glyph
      }
    }
    .frame(width: size, height: size)
    .background(Color.white)
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .stroke(Theme.rule, lineWidth: 1)
    )
  }

  private var glyph: some View {
    Image(systemName: fallbackSymbol)
      .font(.system(size: size * 0.4, weight: .light))
      .foregroundStyle(Theme.sage.opacity(0.75))
  }
}
