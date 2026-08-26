import SwiftUI

struct ScannedItemsReviewView: View {
  let items: [PantryItem]
  var title: String = "Add these?"
  var onConfirm: ([PantryItem]) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selected: Set<UUID>
  @State private var drafts: [UUID: PantryItem]
  @State private var editingID: UUID?
  /// Rows the scanner could not read a size for, each with the sizes that
  /// product is sold in at the user's store. Rendered as one-tap chips.
  private let sizeOptions: [UUID: [String]]
  @State private var needsSize: Set<UUID>
  /// The store a scanned receipt was printed by, when it differs from the
  /// settings field — surfaced as a one-tap "use it from now on" banner.
  private let detectedStore: String?
  @State private var storeSaved = false

  /// `preselected` is nil when every row is already trusted. The live scan
  /// passes a subset so unsure reads are visible but not silently added.
  init(
    items: [PantryItem],
    title: String = "Add these?",
    preselected: Set<UUID>? = nil,
    sizeOptions: [UUID: [String]] = [:],
    needsSize: Set<UUID> = [],
    detectedStore: String? = nil,
    onConfirm: @escaping ([PantryItem]) -> Void
  ) {
    self.items = items
    self.title = title
    self.onConfirm = onConfirm
    self.sizeOptions = sizeOptions
    self.detectedStore = detectedStore
    _needsSize = State(initialValue: needsSize)
    _selected = State(initialValue: preselected ?? Set(items.map(\.id)))
    var d: [UUID: PantryItem] = [:]
    for item in items { d[item.id] = item }
    _drafts = State(initialValue: d)
  }

  var body: some View {
    NavigationStack {
      List {
        if let banner = storeBannerText {
          storeBanner(banner)
            .listRowBackground(Theme.sage.opacity(0.15))
        }
        ForEach(items) { item in
          row(for: item)
            .listRowBackground(Theme.cream)
        }
      }
      .scrollContentBackground(.hidden)
      .background(Theme.parchment)
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .task { ProductImageStore.shared.warm(items.map(\.name)) }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add \(selected.count)") {
            confirm()
          }
          .disabled(selected.isEmpty)
        }
      }
    }
  }

  // MARK: - Store banner

  /// Non-nil when the receipt named a store worth remembering: the settings
  /// field is empty, or set to somewhere else.
  private var storeBannerText: String? {
    guard !storeSaved, let store = detectedStore, !store.isEmpty else { return nil }
    let current = HouseholdSettings.shared.storeLabel
    guard current.lowercased() != store.lowercased() else { return nil }
    return store
  }

  private func storeBanner(_ store: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "storefront")
        .foregroundStyle(Theme.sage)
      VStack(alignment: .leading, spacing: 2) {
        Text("Receipt from \(store)")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(Theme.ink)
        Text("Use it to sharpen brands and package sizes on future scans?")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
      }
      Spacer()
      Button("Use") {
        HouseholdSettings.shared.groceryStore = store
        storeSaved = true
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Theme.terracotta)
      .buttonStyle(.plain)
    }
  }

  // MARK: - Rows

  @ViewBuilder
  private func row(for item: PantryItem) -> some View {
    if editingID == item.id {
      renameRow(for: item)
    } else {
      VStack(alignment: .leading, spacing: 8) {
        toggleRow(for: item)
        if let options = sizeOptions[item.id], needsSize.contains(item.id) || chosenSize(for: item) != nil {
          sizeChips(for: item, options: options)
        }
      }
    }
  }

  private func toggleRow(for item: PantryItem) -> some View {
    Button {
      toggle(item.id)
    } label: {
      HStack(spacing: 12) {
        Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(selected.contains(item.id) ? Theme.sage : Theme.ink.opacity(0.35))
        ProductThumb(
          url: item.imageURL.flatMap(URL.init(string:))
            ?? ProductImageStore.shared.url(for: item.name),
          fallbackSymbol: item.categoryIcon,
          size: 40
        )
        VStack(alignment: .leading, spacing: 2) {
          Text(displayName(for: item))
            .font(.body.weight(.medium))
            .foregroundStyle(Theme.ink)
          Text((drafts[item.id] ?? item).summaryDescription)
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.55))
          // What the product *is*, straight from the scan. One line, clipped:
          // review is a checklist, not a catalogue page.
          if let blurb = item.itemDescription, !blurb.isEmpty {
            Text(blurb)
              .font(.caption2)
              .foregroundStyle(Theme.ink.opacity(0.45))
              .lineLimit(2)
          }
          // Its own line rather than another clause on `summaryDescription`:
          // that line is already dense and renders on every pantry row, and
          // when it is present this is the fact the user most wants to check
          // — the expiry below it was counted from this date, not from today.
          if let bought = item.purchaseLabel {
            Text(bought)
              .font(.caption2.weight(.semibold))
              .foregroundStyle(Theme.sage)
          }
          // What the camera read, when it did not match the grocery
          // database. The name above is then that text tidied up rather than
          // a product anybody sells, and this is the row to check: the words
          // were legible, they just named nothing known.
          if item.catalogItemID == nil, let label = item.labelText,
            label.caseInsensitiveCompare(item.name) != .orderedSame
          {
            HStack(spacing: 4) {
              Image(systemName: "text.viewfinder").font(.system(size: 9))
              Text("Read \"\(label)\" — not in the grocery database")
                .lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(Theme.terracotta.opacity(0.85))
          }
        }
        Spacer()
        // Every row, not just barcode rows: shelf and receipt reads are the
        // ones most likely to arrive misread, and without this the only
        // correction loop is add-wrong, find in pantry, edit, retype.
        Button {
          editingID = item.id
        } label: {
          Image(systemName: "pencil")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.ink.opacity(0.4))
        }
        .buttonStyle(.plain)
      }
    }
  }

  // MARK: - Size confirmation

  /// The size the user has picked for a row, if any.
  private func chosenSize(for item: PantryItem) -> String? {
    drafts[item.id]?.packageSize
  }

  /// The scanner could not read this label's size, so it asks: the likely
  /// sizes for this product at the user's store, as one-tap chips. Optional on
  /// purpose — an unanswered row still adds, with no size recorded, because
  /// blocking twelve groceries on one unknowable jar would be worse.
  private func sizeChips(for item: PantryItem, options: [String]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("What size?")
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.terracotta)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(options, id: \.self) { option in
            sizeChip(option, item: item)
          }
        }
      }
    }
    .padding(.leading, 52)
  }

  private func sizeChip(_ option: String, item: PantryItem) -> some View {
    let picked = chosenSize(for: item) == option
    return Button {
      if picked {
        drafts[item.id]?.packageSize = nil
        needsSize.insert(item.id)
      } else {
        drafts[item.id]?.packageSize = option
        needsSize.remove(item.id)
        // Confirming a size is as deliberate as ticking the row; a row the
        // user just sized is a row they mean to add.
        selected.insert(item.id)
      }
    } label: {
      Text(option)
        .font(.caption.weight(picked ? .bold : .medium))
        .foregroundStyle(picked ? Theme.cream : Theme.ink)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(picked ? Theme.sage : Theme.ink.opacity(0.08), in: Capsule())
    }
    .buttonStyle(.plain)
  }

  private func renameRow(for item: PantryItem) -> some View {
    HStack(spacing: 12) {
      Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(selected.contains(item.id) ? Theme.sage : Theme.ink.opacity(0.35))
      TextField("Item name", text: Binding(
        get: { drafts[item.id]?.name ?? item.name },
        set: { newValue in drafts[item.id]?.name = newValue }
      ))
      .textFieldStyle(.pantry)
      .autocorrectionDisabled()
      Button("Save") {
        if let draft = drafts[item.id] {
          teachIfBarcode(draft)
        }
        editingID = nil
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Theme.terracotta)
    }
  }

  private func displayName(for item: PantryItem) -> String {
    drafts[item.id]?.name ?? item.name
  }

  private func toggle(_ id: UUID) {
    if selected.contains(id) {
      selected.remove(id)
    } else {
      selected.insert(id)
    }
  }

  /// When the user renames a barcode-confirmed item, teach the mapping so
  /// future scans of that barcode resolve instantly to their chosen name.
  private func teachIfBarcode(_ item: PantryItem) {
    guard let barcode = item.barcode, !barcode.isEmpty else { return }
    let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, !name.hasPrefix("Code ") else { return }
    PantryStore.shared.teachBarcodeName(barcode: barcode, name: name)
  }

  private func confirm() {
    let picked = items.compactMap { item -> PantryItem? in
      guard selected.contains(item.id) else { return nil }
      return drafts[item.id] ?? item
    }
    onConfirm(picked)
    dismiss()
  }
}
