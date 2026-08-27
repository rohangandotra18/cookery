import SwiftUI

enum Theme {
  static let parchment = Color(red: 0.957, green: 0.937, blue: 0.902)
  static let ink = Color(red: 0.173, green: 0.141, blue: 0.086)
  /// Olive Grove accents: olive is the action accent (buttons, tints, selected
  /// states); amber is the warm status accent (favourites, "use soon", ratings).
  static let olive = Color(red: 0.373, green: 0.451, blue: 0.271)
  static let amber = Color(red: 0.690, green: 0.486, blue: 0.173)
  /// Row tints, so a screen of settings rows is not a column of identical
  /// green squares.
  ///
  /// They name a topic. They never report a state — olive still means on or
  /// selected, amber still means warning — so a badge that says whether
  /// something is working keeps using those two and not these four.
  ///
  /// Each is matched to olive's weight against a cream card, measured as the
  /// glyph on its own 12% wash: olive 4.26, clay 4.27, fig 4.47, juniper 4.45,
  /// denim 4.23. That is what makes them read as one family rather than as a
  /// box of crayons.
  static let clay = Color(red: 0.647, green: 0.337, blue: 0.239)
  static let fig = Color(red: 0.545, green: 0.353, blue: 0.463)
  static let juniper = Color(red: 0.216, green: 0.451, blue: 0.424)
  static let denim = Color(red: 0.345, green: 0.435, blue: 0.545)
  static let cream = Color(red: 0.988, green: 0.976, blue: 0.957)
  static let rule = Color(red: 0.173, green: 0.141, blue: 0.086).opacity(0.12)
  /// Unidentified live-scan marks. Reads as alert-red on a dark camera preview.
  static let scanMiss = Color(red: 0.90, green: 0.22, blue: 0.18)
}

extension Color {
  /// Compatibility with Pearl recipe-category colors.
  static let brandAccent = Theme.olive
}

struct PantryCardModifier: ViewModifier {
  var horizontal: CGFloat = 16
  var vertical: CGFloat = 16

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, horizontal)
      .padding(.vertical, vertical)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .stroke(Theme.rule, lineWidth: 1)
      )
  }
}

extension View {
  func pantryCard(horizontal: CGFloat = 16, vertical: CGFloat = 16) -> some View {
    modifier(PantryCardModifier(horizontal: horizontal, vertical: vertical))
  }
}
