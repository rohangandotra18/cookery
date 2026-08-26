import SwiftUI

enum Theme {
  static let parchment = Color(red: 0.957, green: 0.937, blue: 0.902)
  static let ink = Color(red: 0.173, green: 0.141, blue: 0.086)
  static let terracotta = Color(red: 0.769, green: 0.361, blue: 0.149)
  static let sage = Color(red: 0.357, green: 0.478, blue: 0.353)
  static let cream = Color(red: 0.988, green: 0.976, blue: 0.957)
  static let rule = Color(red: 0.173, green: 0.141, blue: 0.086).opacity(0.12)
  /// Unidentified live-scan marks. Reads as alert-red on a dark camera preview.
  static let scanMiss = Color(red: 0.90, green: 0.22, blue: 0.18)
}

extension Color {
  /// Compatibility with Pearl recipe-category colors.
  static let brandAccent = Theme.terracotta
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
