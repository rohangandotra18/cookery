import SwiftUI

/// One recipe as a card in the two-up grid.
///
/// Tall rather than a full-width row. A row is right for a short list you read
/// top to bottom — this week's plan, the picker — but "All recipes" is a
/// hundred and forty thousand dishes you *browse*, and browsing is done on
/// pictures. Two columns of photo-led cards fit twice as many on a screen and
/// let the photo be the thing you scan.
///
/// Everything about the layout is written to survive a narrow column at an
/// accessibility text size:
///
///   * The photo is a fixed 4:3 box driven by the column width, so it never
///     grows with the text and the two cards in a row keep the same picture.
///   * The name is capped at two lines. A grid row is as tall as its tallest
///     card, so one recipe called "Slow-roasted shoulder of lamb with anchovy,
///     rosemary and white beans" would otherwise leave the card beside it
///     sitting in a field of cream.
///   * The badges wrap in a `FlowRow` rather than an `HStack`, because a time
///     pill and a diet pill side by side do not fit half a phone.
struct RecipeGridCard: View {
  /// The time pill reads `recipe.timeLabel`, so every list that draws this
  /// card shows one. It used to be a parameter, which is why the same recipe
  /// showed a time while browsing and none in search, the picker or the
  /// cookbook: only the browse path had a catalogue row to read it from.
  let recipe: RankedRecipe
  /// Draws a play glyph on the photo. `CatalogRecipe.hasVideo` is where this
  /// comes from — see the `youtubeUrl` field there.
  var hasVideo: Bool = false

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      photo
      Text(recipe.summary.name)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Theme.ink)
        .multilineTextAlignment(.leading)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
      Text(recipe.matchCaption(compact: true))
        .font(.caption2)
        .foregroundStyle(recipe.captionColor)
        .lineLimit(2)
      if recipe.timeLabel != nil || recipe.dietWarning != nil {
        FlowRow(spacing: 4) {
          if let timeLabel = recipe.timeLabel {
            HStack(spacing: 3) {
              Image(systemName: "clock")
                .font(.system(size: 8, weight: .semibold))
              Text(timeLabel)
                .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(Theme.olive)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Theme.olive.opacity(0.12), in: Capsule())
          }
          if let warning = recipe.dietWarning {
            DietBadge(text: warning)
          }
        }
      }
    }
    // Both frames earn their keep. The width one stops a short name from
    // shrinking the card to fit itself; the height one makes the card fill the
    // grid row, so the two cards side by side end at the same line instead of
    // one floating above a gap.
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .pantryCard(horizontal: 10, vertical: 10)
    .contentShape(Rectangle())
  }

  /// A 4:3 photo box that takes its size from the column.
  ///
  /// `Color.clear` with an aspect ratio rather than a fixed height: the two
  /// columns are whatever half the screen is on this phone, and a hard-coded
  /// height leaves letterboxing on a Pro Max and crops on an SE.
  private var photo: some View {
    Color.clear
      .aspectRatio(4.0 / 3.0, contentMode: .fit)
      .overlay {
        AsyncImage(url: recipe.summary.thumbnailURL) { phase in
          switch phase {
          case .success(let image):
            image.resizable().scaledToFill()
          default:
            // Same reasoning as `RecipeThumb`: most of the corpus has no
            // photo, and a blank tile reads as a broken card rather than as a
            // recipe nobody photographed.
            Image(systemName: "fork.knife")
              .font(.system(size: 24, weight: .light))
              .foregroundStyle(Theme.olive.opacity(0.7))
          }
        }
      }
      .background(Theme.olive.opacity(0.10))
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .overlay(alignment: .topTrailing) {
        if hasVideo { playGlyph }
      }
  }

  private var playGlyph: some View {
    Image(systemName: "play.fill")
      .font(.system(size: 9, weight: .black))
      .foregroundStyle(Theme.cream)
      .frame(width: 22, height: 22)
      .background(Theme.ink.opacity(0.55), in: Circle())
      .padding(5)
      .accessibilityLabel("Has a video")
  }
}

/// The two columns every grid in the Recipes tab uses.
///
/// Two, fixed, rather than `.adaptive`: an adaptive grid quietly drops to one
/// column at large text sizes, and "all recipes in a two-up grid" is the whole
/// point of the layout. The cards are built to hold two columns instead — a
/// capped photo and a two-line name — so nothing has to reflow.
enum RecipeGrid {
  static let columns = [
    GridItem(.flexible(), spacing: 12, alignment: .top),
    GridItem(.flexible(), spacing: 12, alignment: .top),
  ]
  static let spacing: CGFloat = 12
}
