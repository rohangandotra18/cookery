import SwiftUI
import UIKit

// MARK: - Layout constants


extension Theme {
  /// Horizontal page margin used by every tab and sheet.
  static let margin: CGFloat = 20
  static let cardRadius: CGFloat = 18
  static let controlRadius: CGFloat = 12

  /// Editorial serif (New York) for titles. `.custom("New York")` is not a
  /// registered font name and silently falls back to sans; the serif design does.
  ///
  /// Scaled through `UIFontMetrics` because `.system(size:)` has no
  /// `relativeTo:` of its own — without the metrics step the point size is
  /// fixed, and at accessibility text sizes every page title becomes the
  /// smallest text on its screen.
  static func serif(_ size: CGFloat, weight: Font.Weight = .bold, relativeTo style: Font.TextStyle = .title) -> Font {
    .system(
      size: UIFontMetrics(forTextStyle: style.uiTextStyle).scaledValue(for: size),
      weight: weight, design: .serif)
  }
}

extension Font.TextStyle {
  fileprivate var uiTextStyle: UIFont.TextStyle {
    switch self {
    case .largeTitle: .largeTitle
    case .extraLargeTitle: .extraLargeTitle
    case .extraLargeTitle2: .extraLargeTitle2
    case .title: .title1
    case .title2: .title2
    case .title3: .title3
    case .headline: .headline
    case .subheadline: .subheadline
    case .body: .body
    case .callout: .callout
    case .footnote: .footnote
    case .caption: .caption1
    case .caption2: .caption2
    @unknown default: .body
    }
  }
}

// MARK: - Page header

/// Serif page title with an optional one-line subtitle and a trailing accessory
/// (usually a round action button). Every tab uses this so the top of each
/// screen lines up.
struct PageHeader<Trailing: View>: View {
  let title: String
  var subtitle: String? = nil
  var mark: Bool = false
  @ViewBuilder var trailing: () -> Trailing

  init(
    _ title: String,
    subtitle: String? = nil,
    mark: Bool = false,
    @ViewBuilder trailing: @escaping () -> Trailing
  ) {
    self.title = title
    self.subtitle = subtitle
    self.mark = mark
    self.trailing = trailing
  }

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .center, spacing: 10) {
          if mark {
            PantryMark()
              .frame(width: 30, height: 30)
          }
          Text(title)
            .font(Theme.serif(36, relativeTo: .largeTitle))
            .foregroundStyle(Theme.ink)
        }
        if let subtitle, !subtitle.isEmpty {
          Text(subtitle)
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.6))
            .lineLimit(2)
        }
      }
      Spacer(minLength: 0)
      trailing()
        .padding(.top, 6)
    }
    .padding(.top, 12)
  }
}

extension PageHeader where Trailing == EmptyView {
  init(_ title: String, subtitle: String? = nil, mark: Bool = false) {
    self.init(title, subtitle: subtitle, mark: mark) { EmptyView() }
  }
}

// MARK: - Section label

/// Small caps label that sits above a card.
struct SectionLabel: View {
  let text: String
  var color: Color = Theme.ink.opacity(0.5)

  init(_ text: String, color: Color = Theme.ink.opacity(0.5)) {
    self.text = text
    self.color = color
  }

  var body: some View {
    Text(text.uppercased())
      .font(.caption.weight(.semibold))
      .tracking(1.1)
      .foregroundStyle(color)
      .padding(.leading, 4)
  }
}

// MARK: - Round icon button

/// 40pt filled circle with an SF Symbol. Used for page-level actions (add, rebuild).
struct RoundIconButton: View {
  let systemImage: String
  var tint: Color = Theme.terracotta
  var label: String
  var action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.body.weight(.semibold))
        .foregroundStyle(Theme.cream)
        .frame(width: 44, height: 44)
        .background(tint, in: Circle())
        // Without this the tap target is the glyph — about 17pt of SF Symbol
        // inside a 44pt circle, which is why the add buttons in the page
        // headers so often did nothing.
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }
}

// MARK: - Full-width action button

/// A full-width filled button whose *whole* pill responds to a tap.
///
/// This exists because of the bug it replaces, which was everywhere:
///
/// ```swift
/// Button("Done", action: onDone)
///   .frame(maxWidth: .infinity, minHeight: 52)   // ← grows the *button*
///   .background(Theme.sage, in: RoundedRectangle(cornerRadius: 16))
/// ```
///
/// `.frame` applied outside a `Button` grows the button's layout box and
/// centres its label inside it; SwiftUI still hit-tests the **label**. So the
/// screen showed a 52pt-tall pill running the width of the phone and only the
/// four characters of the word "Done" actually did anything. That is the
/// scanner's Done button, and the same spelling was used for every full-width
/// button in the app.
///
/// Here the frame, the background and the content shape are all applied to the
/// *label*, inside the button, which is the only arrangement where the pill and
/// the tap target are the same rectangle.
struct WideButton: View {
  let title: String
  var systemImage: String? = nil
  var tint: Color = Theme.terracotta
  var foreground: Color = Theme.cream
  var isEnabled: Bool = true
  let action: () -> Void

  init(
    _ title: String,
    systemImage: String? = nil,
    tint: Color = Theme.terracotta,
    foreground: Color = Theme.cream,
    isEnabled: Bool = true,
    action: @escaping () -> Void
  ) {
    self.title = title
    self.systemImage = systemImage
    self.tint = tint
    self.foreground = foreground
    self.isEnabled = isEnabled
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        if let systemImage {
          Image(systemName: systemImage)
            .font(.headline)
        }
        Text(title)
          .font(.headline)
      }
      .foregroundStyle(foreground)
      .frame(maxWidth: .infinity, minHeight: 52)
      .background(tint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .opacity(isEnabled ? 1 : 0.45)
  }
}

/// A bare text button with a guaranteed 44×44 tap target.
///
/// The minimum Apple asks for, and the reason the Cancel on every full-screen
/// scanner was a coin toss: the label was ~60×20pt, sat against the left edge
/// where the system's back-swipe also lives, and `.frame(minHeight: 44)`
/// outside the button did nothing for the hit region.
struct TapTargetButton: View {
  let title: String
  var tint: Color = Theme.terracotta
  var weight: Font.Weight = .semibold
  let action: () -> Void

  init(
    _ title: String, tint: Color = Theme.terracotta, weight: Font.Weight = .semibold,
    action: @escaping () -> Void
  ) {
    self.title = title
    self.tint = tint
    self.weight = weight
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.body.weight(weight))
        .foregroundStyle(tint)
        .padding(.horizontal, 14)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - Icon badge

/// Tinted rounded square with a symbol. Leads a row.
struct IconBadge: View {
  let systemImage: String
  var tint: Color = Theme.terracotta

  var body: some View {
    Image(systemName: systemImage)
      .font(.body.weight(.medium))
      .foregroundStyle(tint)
      .frame(width: 34, height: 34)
      .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
  }
}

// MARK: - Card list rows

/// A tappable row inside a card: badge, title, chevron. Draws its own divider
/// unless it is the last row.
struct CardRow<Label: View>: View {
  var isLast: Bool = false
  var showsChevron: Bool = true
  var action: (() -> Void)? = nil
  @ViewBuilder var label: () -> Label

  var body: some View {
    VStack(spacing: 0) {
      Group {
        if let action {
          Button(action: action) { rowContent }
            .buttonStyle(.plain)
        } else {
          rowContent
        }
      }
      if !isLast {
        Divider().overlay(Theme.rule)
      }
    }
  }

  private var rowContent: some View {
    HStack(spacing: 12) {
      label()
      if showsChevron {
        Spacer(minLength: 8)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.3))
      }
    }
    .padding(.vertical, 12)
    .contentShape(Rectangle())
  }
}

// MARK: - Empty state

/// Centered card for "nothing here yet" screens. One title, one line, one action.
struct EmptyStateCard<Action: View>: View {
  let systemImage: String
  let title: String
  let message: String
  @ViewBuilder var action: () -> Action

  init(
    systemImage: String,
    title: String,
    message: String,
    @ViewBuilder action: @escaping () -> Action
  ) {
    self.systemImage = systemImage
    self.title = title
    self.message = message
    self.action = action
  }

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(.system(size: 30, weight: .regular))
        .foregroundStyle(Theme.sage)
        .frame(width: 64, height: 64)
        .background(Theme.sage.opacity(0.12), in: Circle())
        .padding(.bottom, 4)
      Text(title)
        .font(Theme.serif(22, weight: .semibold, relativeTo: .title2))
        .foregroundStyle(Theme.ink)
      Text(message)
        .font(.subheadline)
        .foregroundStyle(Theme.ink.opacity(0.6))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      action()
        .padding(.top, 6)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 12)
    .pantryCard()
  }
}

extension EmptyStateCard where Action == EmptyView {
  init(systemImage: String, title: String, message: String) {
    self.init(systemImage: systemImage, title: title, message: message) { EmptyView() }
  }
}

// MARK: - Buttons

/// Full-width filled button in terracotta with cream text.
struct PrimaryButtonStyle: ButtonStyle {
  var tint: Color = Theme.terracotta

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.headline)
      .foregroundStyle(Theme.cream)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 14)
      .background(tint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .opacity(configuration.isPressed ? 0.85 : 1)
  }
}

/// Compact pill button in terracotta. For inline calls to action.
struct PillButtonStyle: ButtonStyle {
  var tint: Color = Theme.terracotta

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Theme.cream)
      .padding(.horizontal, 18)
      .padding(.vertical, 10)
      .background(tint, in: Capsule())
      .contentShape(Capsule())
      .opacity(configuration.isPressed ? 0.85 : 1)
  }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
  static var pantryPrimary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == PillButtonStyle {
  static var pantryPill: PillButtonStyle { PillButtonStyle() }
}

// MARK: - Text fields

/// Parchment-filled text field with a hairline border. Matches the cards.
struct PantryFieldStyle: TextFieldStyle {
  func _body(configuration: TextField<Self._Label>) -> some View {
    configuration
      .font(.body)
      .foregroundStyle(Theme.ink)
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .background(Theme.parchment, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
          .stroke(Theme.rule, lineWidth: 1)
      )
  }
}

extension TextFieldStyle where Self == PantryFieldStyle {
  static var pantry: PantryFieldStyle { PantryFieldStyle() }
}

// MARK: - Page scaffold

extension View {
  /// Parchment background, edge to edge, with the standard page margin.
  func pantryPage() -> some View {
    self
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, Theme.margin)
      .padding(.bottom, 24)
  }
}
