import SwiftUI

/// Which shop you buy from, and what knowing that is worth.
///
/// This replaced a free-text field in the middle of the Settings list. Two
/// problems with that field: it was the only inline editor left on a screen
/// whose whole shape is "row, value, chevron", and nothing it changed was
/// visible, so it read as a setting that did nothing.
///
/// It is a list now, and the choice earns its place three ways: the shop's own
/// brands are recognised on a receipt, the package sizes offered after a scan
/// match what that shop actually sells, and every item on the list and in the
/// pantry gets a "Find at …" that opens the shop's own search.
struct StorePickerView: View {
  @Bindable var settings: HouseholdSettings

  /// The free-text box, for a shop not on the list. Kept in local state until
  /// it is committed so every keystroke does not rewrite the setting — and so
  /// the row above does not flicker between "Any" and half a shop's name.
  @State private var custom = ""
  @FocusState private var customFocused: Bool

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        knownStores
        customStore
        Text(
          "Cookery uses this to spot the shop's own brands on a receipt, to offer the pack "
            + "sizes it actually sells, and to look items up on its website."
        )
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.5))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
        // Said out loud, because it is the obvious next expectation and the
        // honest answer is no: nothing here knows a price or what is on a
        // shelf today, and a screen that implied otherwise would be lying.
        Text("Prices and what's in stock are not available — the lookup opens the shop's own search.")
          .font(.footnote)
          .foregroundStyle(Theme.ink.opacity(0.4))
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 4)
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Store")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    .onAppear {
      // Only when it is genuinely a shop off the list. Showing "Target" in the
      // custom box next to a ticked Target row reads as two settings.
      let current = settings.storeLabel
      custom = GroceryStoreDirectory.store(named: current) == nil ? current : ""
    }
  }

  private var knownStores: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Where you shop")
      VStack(spacing: 0) {
        row(name: "Any", subtitle: "No shop in particular", isSelected: settings.storeLabel.isEmpty) {
          settings.groceryStore = ""
          custom = ""
          customFocused = false
        }
        Divider().overlay(Theme.rule)
        ForEach(Array(GroceryStoreDirectory.all.enumerated()), id: \.element.id) { index, store in
          row(
            name: store.name,
            subtitle: brandLine(for: store.name),
            isSelected: isSelected(store.name)
          ) {
            settings.groceryStore = store.name
            custom = ""
            customFocused = false
          }
          if index < GroceryStoreDirectory.all.count - 1 {
            Divider().overlay(Theme.rule)
          }
        }
      }
      .pantryCard(vertical: 4)
    }
  }

  /// The free-text escape hatch, and it is not optional.
  ///
  /// A receipt scan writes whatever shop name the model read straight into this
  /// setting (see `ScannedItemsReviewView`), and the server recognises far more
  /// chains than the ten with private labels here. Somewhere else has to stay
  /// typeable or a Wegmans shopper loses the setting entirely.
  private var customStore: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Somewhere else")
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          TextField("Shop name", text: $custom)
            .textFieldStyle(.pantry)
            .autocorrectionDisabled()
            .focused($customFocused)
            .submitLabel(.done)
            .onSubmit { commitCustom() }
          Button("Use") { commitCustom() }
            .buttonStyle(.pantryPill)
            .disabled(custom.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
      .pantryCard()
    }
  }

  private func commitCustom() {
    let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    settings.groceryStore = trimmed
    customFocused = false
  }

  private func isSelected(_ name: String) -> Bool {
    settings.storeLabel.caseInsensitiveCompare(name) == .orderedSame
  }

  /// The shop's own brands, from the lexicon the receipt scanner already uses.
  /// Real data, not decoration: it is exactly what picking this shop changes.
  private func brandLine(for name: String) -> String? {
    let labels = GroceryStoreBias.privateLabels(for: name)
      .map { $0.split(separator: " ").map(\.capitalized).joined(separator: " ") }
    guard !labels.isEmpty else { return nil }
    return labels.prefix(3).joined(separator: ", ")
  }

  private func row(
    name: String, subtitle: String?, isSelected: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        IconBadge(
          systemImage: "storefront.fill",
          tint: isSelected ? Theme.juniper : Theme.ink.opacity(0.3))
        VStack(alignment: .leading, spacing: 2) {
          Text(name)
            .font(.body)
            .foregroundStyle(Theme.ink)
          if let subtitle {
            Text(subtitle)
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.5))
              .lineLimit(1)
          }
        }
        Spacer(minLength: 12)
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .font(.title3)
          .foregroundStyle(isSelected ? Theme.juniper : Theme.ink.opacity(0.25))
      }
      .padding(.vertical, 12)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}
