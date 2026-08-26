import SwiftUI

/// Ways into the pantry: a photo of a shelf, a photo of a receipt, a barcode,
/// or a typed name.
///
/// The shelf and receipt routes are server-side now (`ScanService`). The NFC
/// route is gone — grocery packaging does not carry NFC tags, so it was a row
/// in this list that could only ever fail.
struct AddItemSheet: View {
  var model: PantryModel
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var quantityText = "1"
  @State private var unit = "items"
  /// Which camera screen is up, if any. One optional rather than a flag per
  /// route: two of them could be true at once, and a `fullScreenCover` racing
  /// another `fullScreenCover` presents neither.
  @State private var capturing: ScanService.Mode?
  @State private var showBarcode = false
  /// Up while barcodes are being resolved against Open Food Facts. The shelf
  /// and receipt routes show their own progress on the camera screen.
  @State private var isIdentifying = false
  @State private var errorText: String?
  @State private var reviewItems: [PantryItem] = []
  @State private var reviewPreselected: Set<UUID>?
  @State private var reviewSizeOptions: [UUID: [String]] = [:]
  @State private var reviewNeedsSize: Set<UUID> = []
  @State private var reviewStore: String?
  @State private var showReview = false
  @State private var addedFeedback = 0
  /// Every name this pantry has held, loaded once per presentation. The typed
  /// row completes from it — typos into `addOrTopUp` mint duplicate rows that
  /// dodge merging, and the fix is upstream of the store, at the keyboard.
  @State private var knownItems: [PantryStore.KnownName] = []

  /// Matches from the grocery database, alongside the pantry's own history.
  ///
  /// The history knows what *this* kitchen has bought; the catalogue knows
  /// what exists. A first-launch pantry has no history at all, and that is
  /// exactly when somebody is typing the most.
  @State private var catalogMatches: [GroceryItem] = []
  @State private var catalogPick: GroceryItem?
  @State private var catalogTask: Task<Void, Never>?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          scanBlock
          typedBlock
          if let errorText {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              Image(systemName: "exclamationmark.circle.fill")
              Text(errorText)
            }
            .font(.footnote)
            .foregroundStyle(Theme.terracotta)
            .padding(.horizontal, 4)
          }
        }
        .pantryPage()
        .padding(.top, 8)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .sensoryFeedback(.success, trigger: addedFeedback)
      .navigationTitle("Add to pantry")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
      .fullScreenCover(item: $capturing) { mode in
        CaptureScannerView(mode: mode) { result in
          commitScan(result, mode: mode)
        }
        .ignoresSafeArea()
      }
      .fullScreenCover(isPresented: $showBarcode) {
        BarcodeScannerView { scanned in
          Task { await lookupBarcodes(scanned) }
        }
        .ignoresSafeArea()
      }
      .task { knownItems = PantryStore.shared.knownNames() }
      .sheet(isPresented: $showReview) {
        ScannedItemsReviewView(
          items: reviewItems,
          preselected: reviewPreselected,
          sizeOptions: reviewSizeOptions,
          needsSize: reviewNeedsSize,
          detectedStore: reviewStore
        ) { picked in
          // `.unmergeableUnit` is the store saying "the shop happened but the
          // amount did not move" — a count of flour onto a row typed in
          // grams. The review sheet closes itself either way; staying up here
          // instead of dismissing is what lets the note be read.
          let outcomes = model.addAll(picked)
          addedFeedback += 1
          let stuck: [(item: PantryItem, row: PantryItem)] = zip(picked, outcomes).compactMap {
            item, outcome in
            guard case .unmergeableUnit(let row) = outcome else { return nil }
            return (item, row)
          }
          if let note = unmergeableNote(stuck) {
            errorText = note
          } else {
            dismiss()
          }
        }
      }
      .overlay {
        if isIdentifying {
          ZStack {
            Theme.ink.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 12) {
              ProgressView()
                .tint(Theme.cream)
              Text("Looking up barcodes…")
                .font(.headline)
                .foregroundStyle(Theme.cream)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
          }
        }
      }
    }
  }

  private var scanBlock: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Scan")
      VStack(spacing: 0) {
        scanRow("camera.viewfinder", "Shelf or fridge", tint: Theme.terracotta) {
          capturing = .shelf
        }
        scanRow("doc.viewfinder", "Receipt", tint: Theme.terracotta) { capturing = .receipt }
        scanRow("barcode.viewfinder", "Barcode", tint: Theme.ink, isLast: true) {
          showBarcode = true
        }
      }
      .pantryCard(vertical: 6)
    }
  }

  private var canAddTyped: Bool {
    !name.trimmingCharacters(in: .whitespaces).isEmpty
  }

  private var typedBlock: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Or type it")
      VStack(spacing: 12) {
        TextField("Whole milk", text: $name)
          .textFieldStyle(.pantry)
          .textInputAutocapitalization(.sentences)
          .onChange(of: name) { _, typed in
            // The pick only survives while the field still says what was
            // picked. Editing the name past it means the person meant
            // something else, and keeping the id would file the row under a
            // catalogue item they can no longer see.
            if let pick = catalogPick, pick.name.caseInsensitiveCompare(typed) != .orderedSame {
              catalogPick = nil
            }
            searchCatalog(typed)
          }
        suggestionRow
        catalogRow
        HStack(spacing: 12) {
          TextField("1", text: $quantityText)
            .keyboardType(.decimalPad)
            .textFieldStyle(.pantry)
            .frame(width: 88)
          TextField("items", text: $unit)
            .textFieldStyle(.pantry)
            .autocorrectionDisabled()
        }
        Button("Add item", action: addTyped)
          .buttonStyle(.pantryPrimary)
          .disabled(!canAddTyped)
          .opacity(canAddTyped ? 1 : 0.5)
      }
      .pantryCard()
    }
  }

  /// Completions from the pantry's own history, shown once two characters are
  /// down. Tapping one fills the name and the unit the row was measured in.
  @ViewBuilder private var suggestionRow: some View {
    let matches = Self.typedSuggestions(for: name, known: knownItems)
    if !matches.isEmpty {
      FlowRow(spacing: 8) {
        ForEach(matches, id: \.name) { known in
          Button {
            name = known.name
            if let unitHint = known.unit { unit = unitHint }
          } label: {
            Text(known.name)
              .font(.caption.weight(.semibold))
              .foregroundStyle(Theme.ink)
              .lineLimit(1)
              .padding(.horizontal, 12)
              .padding(.vertical, 8)
              .background(Theme.terracotta.opacity(0.10), in: Capsule())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Use \(known.name)")
        }
      }
    }
  }

  /// Matches from the grocery database, under the pantry's own history.
  ///
  /// Marked with their aisle, because the same word can be two products —
  /// "cream" is a dairy tub and a pantry jar — and the aisle is the fastest
  /// way for a person to tell which one is meant.
  @ViewBuilder private var catalogRow: some View {
    if !catalogMatches.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text("In the grocery database")
          .font(.caption2.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(0.45))
        FlowRow(spacing: 8) {
          ForEach(catalogMatches) { item in
            Button {
              name = item.name
              catalogPick = item
              if !item.defaultUnit.isEmpty { unit = item.defaultUnit }
              catalogMatches = []
            } label: {
              HStack(spacing: 5) {
                Image(systemName: item.groceryAisle.icon).font(.system(size: 9))
                Text(item.name).font(.caption.weight(.semibold)).lineLimit(1)
              }
              .foregroundStyle(Theme.sage)
              .padding(.horizontal, 12)
              .padding(.vertical, 8)
              .background(Theme.sage.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Use \(item.name), \(item.groceryAisle.title)")
          }
        }
      }
    }
  }

  /// Debounced, because this runs on every keystroke.
  ///
  /// 250ms is under the pause between words when somebody is typing a name
  /// and long enough that "m", "mi", "mil", "milk" is one request rather
  /// than four.
  private func searchCatalog(_ typed: String) {
    catalogTask?.cancel()
    let trimmed = typed.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2 else {
      catalogMatches = []
      return
    }
    catalogTask = Task {
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled else { return }
      let found = await GroceryCatalog.shared.search(trimmed, limit: 6)
      guard !Task.isCancelled else { return }
      // Anything the pantry already suggests is not worth saying twice.
      let already = Set(Self.typedSuggestions(for: trimmed, known: knownItems).map { PantryStore.normalize($0.name) })
      catalogMatches = found.filter { !already.contains(PantryStore.normalize($0.name)) }
    }
  }

  /// Prefix hits first, then substring, then one-typo fuzzy — five at most,
  /// and nothing once the typed name already is one of them. Pure and static
  /// so the ranking is testable without a view.
  nonisolated static func typedSuggestions(
    for typed: String, known: [PantryStore.KnownName], limit: Int = 5
  ) -> [PantryStore.KnownName] {
    let trimmed = typed.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 2 else { return [] }
    let needle = PantryStore.normalize(trimmed)
    guard !needle.isEmpty else { return [] }

    var prefix: [PantryStore.KnownName] = []
    var contains: [PantryStore.KnownName] = []
    var fuzzy: [PantryStore.KnownName] = []
    for item in known {
      let candidate = PantryStore.normalize(item.name)
      if candidate == needle { return [] }
      if candidate.hasPrefix(needle) {
        prefix.append(item)
      } else if candidate.contains(needle) {
        contains.append(item)
      } else if FuzzyMatch.haystackContains(candidate, needle) {
        fuzzy.append(item)
      }
    }
    return Array((prefix + contains + fuzzy).prefix(limit))
  }

  private func scanRow(
    _ icon: String, _ title: String, tint: Color, isLast: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    CardRow(isLast: isLast, action: action) {
      IconBadge(systemImage: icon, tint: tint)
      Text(title)
        .font(.body.weight(.medium))
        .foregroundStyle(Theme.ink)
    }
  }

  private func addTyped() {
    let qty = PantryItem.believableQuantity(quantityText)
    var item = PantryItem.stocked(
      name: name, quantity: qty, unit: unit.isEmpty ? "items" : unit)
    // A catalogue pick carries its id and its aisle through. A typed name
    // that matched nothing keeps the keyword-classified aisle it already
    // has — the row still works, it simply cannot join to recipes on an
    // integer.
    if let pick = catalogPick {
      item.catalogItemID = pick.id
      item.categoryIcon = pick.groceryAisle.icon
      if item.imageURL == nil { item.imageURL = pick.imageUrl }
    }
    if case .unmergeableUnit(let row) = model.add(item) {
      errorText = unmergeableNote([(item, row)])
      return
    }
    dismiss()
  }

  /// Copy for adds the pantry took everything from except the amount.
  /// Mirrors `GroceryStocking.message` so this sheet and the grocery list say
  /// the same thing about the same outcome.
  private func unmergeableNote(_ stuck: [(item: PantryItem, row: PantryItem)]) -> String? {
    guard let first = stuck.first else { return nil }
    let units = Set(stuck.compactMap { $0.row.unit?.nilIfEmpty })
    let name = first.item.name.capitalized
    let subject =
      stuck.count == 1 ? "\(name) is" : "\(name) and \(stuck.count - 1) more are"
    let where_ =
      units.count == 1
      ? "already in the pantry measured in \(units.first ?? "")"
      : "already in the pantry in a different unit"
    return "\(subject) \(where_), so the amount did not change. Set it on the pantry row."
  }

  /// Everything a scan found goes to review before it reaches the pantry.
  ///
  /// Rows the model was sure about arrive ticked; the rest are listed unticked
  /// rather than dropped, because by the time this sheet is up the shelf is no
  /// longer in front of the camera and a name the user can correct beats an
  /// omission they never learn about.
  private func commitScan(_ result: ScanService.Result, mode: ScanService.Mode) {
    guard !result.items.isEmpty else {
      errorText = mode == .receipt
        ? "Nothing on that receipt read as groceries. Try again with the item rows filling the frame."
        : "Nothing was recognised. Get closer so the labels fill the frame."
      return
    }
    reviewItems = GroceryStoreBias.apply(
      to: result.items, store: HouseholdSettings.shared.storeLabel)
    // `GroceryStoreBias` rewrites names but keeps ids, so the confident set
    // and the size metadata still point at the right rows.
    reviewPreselected = result.confident
    reviewSizeOptions = result.sizeOptions
    reviewNeedsSize = result.needsSize
    reviewStore = result.store
    showReview = true
  }

  private func lookupBarcodes(_ scanned: [ScannedBarcode]) async {
    guard !scanned.isEmpty else { return }
    isIdentifying = true
    errorText = nil
    defer { isIdentifying = false }
    // Look up all barcodes in parallel for speed.
    let results = await withTaskGroup(of: (ScannedBarcode, PantryStore.BarcodeLookup?).self) {
      group in
      for entry in scanned {
        group.addTask {
          let hit = await PantryStore.shared.lookupBarcodeProduct(barcode: entry.raw)
          return (entry, hit)
        }
      }
      var out: [(ScannedBarcode, PantryStore.BarcodeLookup?)] = []
      for await (entry, hit) in group {
        out.append((entry, hit))
      }
      return out
    }
    let items: [PantryItem] = results.map { (entry, hit) in
      let canonical = BarcodeCodec.canonical(entry.raw)
      // The scanner showed "×3" for three scans of one tin; three tins is what
      // has to reach the pantry.
      let quantity = Double(max(1, entry.count))
      if let hit {
        var item = PantryItem.stocked(
          name: hit.name, quantity: quantity, barcode: canonical, brand: hit.brand)
        item.imageURL = PantryProductImage.urlString(for: hit.name, preferred: hit.imageURL)
        item.packageSize = hit.size
        return item
      }
      // Barcode valid but unknown — passes the gate thanks to check-digit rule.
      return PantryItem.stocked(
        name: "Code \(canonical.suffix(5))", quantity: quantity, barcode: canonical)
    }
    guard !items.isEmpty else {
      errorText = "Could not read any barcodes."
      return
    }
    reviewItems = items
    // Pre-tick items that have a real product name; leave unknowns unticked.
    reviewPreselected = Set(items.filter { !$0.name.hasPrefix("Code ") }.map(\.id))
    showReview = true
  }
}
