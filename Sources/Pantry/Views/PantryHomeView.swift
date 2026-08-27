import SwiftUI

struct PantryHomeView: View {
  var model: PantryModel
  var showAddOnAppear = false
  @State private var showAdd = false
  @State private var editing: PantryItem?
  @State private var share = HouseholdShareStore.shared
  @State private var query = ""
  /// The last swipe-deleted item, held while the undo capsule is up. A full
  /// swipe on a moving list is easy to land by accident, and the row carries
  /// state worth keeping — expiry, fill, barcode, photo — so deletion gets an
  /// undo rather than a confirmation that would slow every deliberate one.
  @State private var lastRemoved: PantryItem?
  @State private var undoDismiss: Task<Void, Never>?
  @State private var removeTick = 0
  @State private var favouriteTick = 0
  /// Low-stock rows already pushed to the grocery list from their chip, so the
  /// plus reads as done rather than offering the same add twice.
  @State private var listedLowStock: Set<UUID> = []
  /// Product photos, resolved by the Worker and cached on disk. Observed so a
  /// batch landing mid-scroll redraws the rows it was fetched for.
  private var images = ProductImageStore.shared

  private var pageInsets: EdgeInsets {
    EdgeInsets(top: 0, leading: Theme.margin, bottom: 0, trailing: Theme.margin)
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          PageHeader(
            "Pantry",
            subtitle: model.items.isEmpty
              ? "Scan a shelf to start."
              : "\(model.items.count) item\(model.items.count == 1 ? "" : "s") on hand."
          ) {
            RoundIconButton(systemImage: "plus", label: "Add to pantry") {
              showAdd = true
            }
          }
          .padding(.bottom, 12)
          .plainRow(insets: pageInsets)
        }

        if !model.items.isEmpty {
          Section {
            searchField
              .padding(.bottom, 12)
              .plainRow(insets: pageInsets)
          }
        }

        // The strips answer "what needs attention", which is a whole-pantry
        // question; while a search is narrowing the list they only push the
        // matches further down the screen.
        if !isSearching {
          if !model.expiring.isEmpty {
            Section {
              statusStrip(title: "Use soon", color: Theme.amber, items: model.expiring)
                .padding(.bottom, 12)
                .plainRow(insets: pageInsets)
            }
          }
          if !model.lowStock.isEmpty {
            Section {
              statusStrip(
                title: "Running low", color: Theme.olive, items: model.lowStock,
                showsAddToList: true
              )
              .padding(.bottom, 12)
              .plainRow(insets: pageInsets)
            }
          }
        }

        if model.items.isEmpty {
          Section {
            EmptyStateCard(
              systemImage: "cabinet",
              title: "Nothing on the shelves yet",
              message: "Scan a shelf, a barcode, or a receipt."
            ) {
              Button("Add to pantry") { showAdd = true }
                .buttonStyle(.pantryPill)
            }
            .plainRow(insets: pageInsets)
          }
        } else if isSearching && visibleGroups.isEmpty {
          Section {
            EmptyStateCard(
              systemImage: "magnifyingglass",
              title: "Nothing matches",
              message: "No pantry item is named “\(query.trimmingCharacters(in: .whitespaces))”."
            )
            .plainRow(insets: pageInsets)
          }
        } else {
          ForEach(visibleGroups, id: \.aisle) { group in
            Section {
              HStack(spacing: 6) {
                Image(systemName: group.aisle.icon)
                  .font(.caption.weight(.semibold))
                Text(group.aisle.title.uppercased())
                  .font(.caption.weight(.semibold))
                  .tracking(1.1)
              }
              .foregroundStyle(Theme.ink.opacity(0.5))
              .padding(.leading, 4)
              .padding(.top, 10)
              .padding(.bottom, 8)
              .plainRow(insets: pageInsets)

              ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                let isFirst = index == 0
                let isLast = index == group.items.count - 1
                Button {
                  editing = item
                } label: {
                  pantryRow(item, showsDivider: !isLast)
                }
                .listRowInsets(
                  EdgeInsets(top: 0, leading: Theme.margin, bottom: 0, trailing: Theme.margin)
                )
                .listRowSeparator(.hidden)
                .listRowBackground(cardBackground(isFirst: isFirst, isLast: isLast))
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                  Button(role: .destructive) {
                    removeWithUndo(item)
                  } label: {
                    Label("Remove", systemImage: "trash")
                  }
                }
                // Leading edge rather than a button inside the row: the row is
                // already a button that opens the editor, and a second tap
                // target inside it is a coin toss on a moving list.
                // No full swipe here, though delete has one: an over-travelled
                // scroll flick toggling a favourite in silence — with no undo
                // toast, unlike delete — is how stars appeared "by themselves".
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                  let mine = model.isMyFavourite(item)
                  Button {
                    model.toggleFavourite(item)
                    favouriteTick += 1
                  } label: {
                    Label(
                      mine ? "Unfavourite" : "Favourite",
                      systemImage: mine ? "star.slash" : "star")
                  }
                  .tint(Theme.amber)
                }
              }
            }
          }
        }
      }
      .listStyle(.plain)
      .listSectionSpacing(0)
      .scrollContentBackground(.hidden)
      .background(Theme.parchment.ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      .overlay(alignment: .bottom) { undoCapsule }
      .animation(.snappy(duration: 0.25), value: lastRemoved?.id)
      .sensoryFeedback(.impact(weight: .medium), trigger: removeTick)
      .sensoryFeedback(.impact(weight: .light), trigger: favouriteTick)
      .sheet(isPresented: $showAdd) {
        AddItemSheet(model: model)
      }
      .sheet(item: $editing) { item in
        EditItemSheet(item: item, model: model)
      }
      .task {
        model.reload()
        images.warm(model.items.map(\.name))
        if showAddOnAppear { showAdd = true }
      }
      // A scan, an undo or a household merge all change the set of names on
      // screen, and none of them re-fire `.task`.
      .onChange(of: model.items.count) {
        images.warm(model.items.map(\.name))
      }
      // The household poll merges other phones' edits into the pantry file on
      // its own schedule, and a file is not observable. `.task` above runs
      // once per view identity, so without this the other phone's milk lands
      // on disk and this tab keeps rendering the pre-sync pantry.
      .onChange(of: share.revision) {
        model.reload()
      }
    }
  }

  private var isSearching: Bool {
    !query.trimmingCharacters(in: .whitespaces).isEmpty
  }

  /// The aisle groups the list renders: everything, or the rows matching the
  /// search. Aisles keep their order so a filtered list still reads like the
  /// pantry, just shorter.
  private var visibleGroups: [(aisle: GroceryAisle, items: [PantryItem])] {
    let needle = query.trimmingCharacters(in: .whitespaces)
    guard !needle.isEmpty else { return model.grouped }
    return model.grouped.compactMap { group in
      let hits = group.items.filter { $0.name.localizedCaseInsensitiveContains(needle) }
      return hits.isEmpty ? nil : (group.aisle, hits)
    }
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(Theme.ink.opacity(0.4))
      TextField("Search the pantry", text: $query)
        .textFieldStyle(.plain)
        .foregroundStyle(Theme.ink)
        .autocorrectionDisabled()
      if !query.isEmpty {
        Button {
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(Theme.ink.opacity(0.3))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        .stroke(Theme.rule, lineWidth: 1)
    )
  }

  /// "Removed Olive oil — Undo", five seconds to change your mind.
  @ViewBuilder private var undoCapsule: some View {
    if let removed = lastRemoved {
      HStack(spacing: 14) {
        Text("Removed \(removed.name)")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.cream)
          .lineLimit(1)
        Button("Undo") {
          undoDismiss?.cancel()
          lastRemoved = nil
          model.restore(removed)
        }
        .font(.subheadline.weight(.bold))
        .foregroundStyle(Theme.cream)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
      .background(Theme.ink.opacity(0.92), in: Capsule())
      .padding(.bottom, 12)
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }

  private func removeWithUndo(_ item: PantryItem) {
    model.remove(id: item.id)
    removeTick += 1
    undoDismiss?.cancel()
    lastRemoved = item
    undoDismiss = Task {
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      lastRemoved = nil
    }
  }

  private func statusStrip(
    title: String, color: Color, items: [PantryItem], showsAddToList: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title.uppercased())
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .tracking(1.1)
      // Chips rather than a joined sentence: each name opens its row, and a
      // low-stock chip carries the one action its strip exists to prompt —
      // putting the item on the list.
      FlowRow(spacing: 8) {
        ForEach(items) { item in
          statusChip(item, color: color, showsAddToList: showsAddToList)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .pantryCard()
  }

  private func statusChip(_ item: PantryItem, color: Color, showsAddToList: Bool) -> some View {
    HStack(spacing: 6) {
      Button {
        editing = item
      } label: {
        Text(item.name)
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink)
          .lineLimit(1)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Edit \(item.name)")
      if showsAddToList {
        let listed = listedLowStock.contains(item.id)
        Button {
          guard !listed else { return }
          GroceryListStore.shared.addManual(name: item.name)
          share.noteLocalChange()
          listedLowStock.insert(item.id)
        } label: {
          Image(systemName: listed ? "checkmark.circle.fill" : "plus.circle")
            .font(.body)
            .foregroundStyle(listed ? Theme.olive : color)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          listed ? "\(item.name) is on the grocery list" : "Add \(item.name) to the grocery list")
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(color.opacity(0.10), in: Capsule())
  }

  /// Cream card background for a row inside an aisle group. First and last rows
  /// round the outer corners so the group reads as one card.
  private func cardBackground(isFirst: Bool, isLast: Bool) -> some View {
    let r = Theme.cardRadius
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: isFirst ? r : 0,
      bottomLeadingRadius: isLast ? r : 0,
      bottomTrailingRadius: isLast ? r : 0,
      topTrailingRadius: isFirst ? r : 0,
      style: .continuous
    )
    return shape
      .fill(Theme.cream)
      .overlay(shape.stroke(Theme.rule, lineWidth: 1))
      .padding(.horizontal, Theme.margin)
      .padding(.bottom, isLast ? 4 : 0)
  }

  /// "Sam's favourite" / "Sam and Ada's favourite". Nil when nobody else has
  /// starred it — your own star is the glyph beside the name, and repeating it
  /// here would put a line under every row you care about.
  private func favouriteCaption(_ item: PantryItem) -> String? {
    let names = model.otherFavouriteNames(item)
    guard !names.isEmpty else { return nil }
    let list: String
    switch names.count {
    case 1: list = names[0]
    case 2: list = "\(names[0]) and \(names[1])"
    default: list = names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
    return "\(list)'s favourite"
  }

  private func pantryRow(_ item: PantryItem, showsDivider: Bool) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        pantryThumb(item)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 5) {
            Text(item.name)
              .font(.body.weight(.medium))
              .foregroundStyle(Theme.ink)
            if model.isMyFavourite(item) {
              Image(systemName: "star.fill")
                .font(.caption2)
                .foregroundStyle(Theme.amber)
                .accessibilityLabel("One of your favourites")
            }
          }
          Text(item.summaryDescription)
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.5))
          // Whose it is, not just that somebody's. "A favourite" would leave
          // the person holding the phone no wiser about whether to re-buy it.
          if let others = favouriteCaption(item) {
            Text(others)
              .font(.caption2)
              .foregroundStyle(Theme.amber.opacity(0.85))
          }
        }
        Spacer()
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.25))
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      if showsDivider {
        Divider().overlay(Theme.rule).padding(.leading, 76)
      }
    }
    .contentShape(Rectangle())
  }

  /// The product photo for a row.
  ///
  /// Three sources, in order: the URL the row was scanned or looked up with,
  /// then whatever the Worker resolved for the name (see `ProductImageStore`),
  /// then the aisle glyph. Drawn on white rather than the tinted parchment,
  /// because every photo it can get is a product cut out on a white background
  /// and a tinted tile behind one shows as a grey halo.
  private func pantryThumb(_ item: PantryItem) -> some View {
    ProductThumb(
      url: item.imageURL.flatMap(URL.init(string:)) ?? images.url(for: item.name),
      fallbackSymbol: item.categoryIcon
    )
  }
}

private extension View {
  /// A List row with no chrome: clear background, no separator, page margins.
  func plainRow(insets: EdgeInsets) -> some View {
    self
      .listRowInsets(insets)
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
  }
}

struct EditItemSheet: View {
  let item: PantryItem
  var model: PantryModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var draft: PantryItem
  private var settings: HouseholdSettings { HouseholdSettings.shared }

  init(item: PantryItem, model: PantryModel) {
    self.item = item
    self.model = model
    _draft = State(initialValue: item)
  }

  /// The aisle the row currently shelves under: the stored icon when one was
  /// picked, the classifier's guess from the name otherwise. Same precedence
  /// as `PantryModel.grouped`.
  private var aisle: GroceryAisle {
    GroceryAisle.from(icon: draft.categoryIcon) ?? GroceryAisle.classify(draft.name)
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Item")
            VStack(spacing: 12) {
              TextField("Name", text: $draft.name)
                .textFieldStyle(.pantry)
              HStack {
                Text("Amount")
                  .foregroundStyle(Theme.ink)
                Spacer()
                Text(draft.quantityLabel ?? "unset")
                  .font(.body.weight(.semibold).monospacedDigit())
                  .foregroundStyle(Theme.ink)
                Stepper(
                  "Amount",
                  value: Binding(
                    get: { draft.quantity ?? 0 },
                    set: { draft.quantity = $0 }
                  ),
                  // The cap the add paths validate against, not an invented
                  // one: a 500 g row stepped inside 0...99 was clamped to 99
                  // on the first tap, and Save persisted the corruption.
                  in: 0...PantryItem.maxBelievableQuantity,
                  step: 1
                )
                .labelsHidden()
              }
              Divider().overlay(Theme.rule)
              HStack {
                Text("Aisle")
                  .foregroundStyle(Theme.ink)
                Spacer()
                // `classify` guesses from the name, and "coconut milk" in
                // Dairy is the kind of guess it gets wrong. Picking here
                // writes the aisle's icon onto the row, which grouping reads
                // back before ever consulting the classifier — so the fix
                // sticks, in the pantry and in the shopping walk order.
                Menu {
                  ForEach(GroceryAisle.allCases) { choice in
                    Button {
                      draft.categoryIcon = choice.icon
                    } label: {
                      Label(choice.title, systemImage: choice.icon)
                    }
                  }
                } label: {
                  HStack(spacing: 6) {
                    Image(systemName: aisle.icon)
                      .font(.caption.weight(.semibold))
                    Text(aisle.title)
                      .font(.body.weight(.medium))
                    Image(systemName: "chevron.up.chevron.down")
                      .font(.caption2.weight(.semibold))
                      .opacity(0.6)
                  }
                  .foregroundStyle(Theme.olive)
                }
              }
            }
            .pantryCard()
          }

          storeLookup

          fillBlock

          VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Expiry")
            VStack(spacing: 12) {
              Toggle(
                "Track expiry",
                isOn: Binding(
                  get: { draft.expiryDate != nil },
                  set: { on in
                    if on {
                      draft.expiryDate =
                        draft.expiryDate
                        ?? PantryShelfLife.defaultExpiry(for: draft.name)
                        ?? Date()
                    } else {
                      draft.expiryDate = nil
                    }
                  }
                )
              )
              .tint(Theme.olive)
              if draft.expiryDate != nil {
                Divider().overlay(Theme.rule)
                DatePicker(
                  "Best before",
                  selection: Binding(
                    get: { draft.expiryDate ?? Date() },
                    set: { draft.expiryDate = $0 }
                  ),
                  displayedComponents: .date
                )
                .tint(Theme.olive)
              }
            }
            .foregroundStyle(Theme.ink)
            .pantryCard()
          }

          // The list row's swipe is the only other way to delete, and nothing
          // teaches a swipe. The editor is where the user already is when an
          // item turns out to be wrong, duplicated, or gone.
          Button("Remove from pantry", role: .destructive) {
            model.remove(id: item.id)
            dismiss()
          }
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.olive)
          .frame(maxWidth: .infinity)
          .padding(.top, 4)
        }
        .pantryPage()
        .padding(.top, 8)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle("Edit item")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            model.update(draft)
            dismiss()
          }
          .fontWeight(.semibold)
        }
      }
    }
  }

  /// How full the packet is.
  ///
  /// This is the only place it can be set. It used to be asked for by the
  /// still-photo scan, one sheet per item, at the moment the user least wanted
  /// a questionnaire — and the live scan never asked at all, it read the figure
  /// off the pantry row it was topping up. Now the row is where it is answered,
  /// once, when the user is looking at the row anyway. `LiveScanEngine` still
  /// carries it forward on a top-up, so a half jar stays half after a re-scan.

  /// "Find at Target", when a shop is set.
  ///
  /// It opens that chain's own search with the item's name in it, and nothing
  /// else: only the name leaves the phone, in the query string. It is a search
  /// rather than a link to a product because the app holds no product ids for
  /// any of these shops — a URL naming one item would be a guess presented as
  /// a fact — and it quotes no price because nothing here knows one.
  @ViewBuilder
  private var storeLookup: some View {
    if let title = GroceryStoreDirectory.lookupTitle(for: settings.storeLabel),
      let url = GroceryStoreDirectory.searchURL(for: searchTerm, at: settings.storeLabel)
    {
      Button { openURL(url) } label: {
        HStack(spacing: 12) {
          IconBadge(systemImage: "magnifyingglass", tint: Theme.juniper)
          VStack(alignment: .leading, spacing: 2) {
            Text(title)
              .font(.body)
              .foregroundStyle(Theme.ink)
            Text("Opens the shop's own search")
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.5))
          }
          Spacer(minLength: 12)
          Image(systemName: "arrow.up.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.ink.opacity(0.3))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .pantryCard()
    }
  }

  /// Brand and name when the row carries a brand, because "Kirkland peanut
  /// butter" finds the jar and "peanut butter" finds a page of them. The pack
  /// size is left out: retailer search indexes rarely match on it and it turns
  /// a good query into no results.
  private var searchTerm: String {
    let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let brand = draft.brand?.trimmingCharacters(in: .whitespacesAndNewlines),
      !brand.isEmpty,
      !name.lowercased().contains(brand.lowercased())
    else { return name }
    return "\(brand) \(name)"
  }
  private var fillBlock: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("How full")
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 8) {
          ForEach(FillChoice.quarters) { choice in
            fillChip(choice)
          }
        }
        // The same scale in words. Nobody looks at a jar and thinks "0.4", and
        // the two rows write to one value, so either way of saying it lands in
        // the same place.
        FlowRow(spacing: 8) {
          ForEach(FillChoice.phrases) { choice in
            fillChip(choice, fixedWidth: false)
          }
        }
        if draft.fillFraction != nil {
          Button("Not tracking it") { draft.fillFraction = nil }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.ink.opacity(0.45))
        } else {
          Text("Optional. Set it and the amount reads “half a jar” rather than “1 item”.")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.45))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
    }
  }

  private func fillChip(_ choice: FillChoice, fixedWidth: Bool = true) -> some View {
    let selected = draft.fillFraction == choice.fraction
    return Button {
      // Tapping the chosen one again clears it, so "how full" can be unset
      // without a second control to find.
      draft.fillFraction = selected ? nil : choice.fraction
    } label: {
      Text(choice.title)
        .font(fixedWidth ? .subheadline.weight(.semibold) : .caption.weight(.semibold))
        .foregroundStyle(selected ? Theme.cream : Theme.ink)
        .frame(maxWidth: fixedWidth ? .infinity : nil)
        .padding(.horizontal, fixedWidth ? 0 : 12)
        .padding(.vertical, 10)
        .background(
          selected ? Theme.olive : Theme.olive.opacity(0.10),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(choice.title) full")
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// Chips that wrap onto the next line rather than squeezing.
///
/// `Layout` rather than a `LazyVGrid`: the phrases are different lengths, and a
/// grid would size every column to "A little less than half" and leave the rest
/// swimming in space.
struct FlowRow: Layout {
  var spacing: CGFloat = 8

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.replacingUnspecifiedDimensions().width
    let rows = layout(subviews: subviews, width: width)
    let height = rows.last.map { $0.y + $0.height } ?? 0
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    for row in layout(subviews: subviews, width: bounds.width) {
      subviews[row.index].place(
        at: CGPoint(x: bounds.minX + row.x, y: bounds.minY + row.y),
        proposal: ProposedViewSize(width: row.width, height: row.height))
    }
  }

  private struct Placed {
    var index: Int
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
  }

  private func layout(subviews: Subviews, width: CGFloat) -> [Placed] {
    var out: [Placed] = []
    var x: CGFloat = 0
    var y: CGFloat = 0
    var lineHeight: CGFloat = 0
    for index in subviews.indices {
      let size = subviews[index].sizeThatFits(.unspecified)
      if x > 0, x + size.width > width {
        x = 0
        y += lineHeight + spacing
        lineHeight = 0
      }
      out.append(Placed(index: index, x: x, y: y, width: size.width, height: size.height))
      x += size.width + spacing
      lineHeight = max(lineHeight, size.height)
    }
    return out
  }
}
