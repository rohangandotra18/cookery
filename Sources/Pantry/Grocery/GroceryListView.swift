import SwiftUI

/// The List tab: what to buy for the planned meals, grouped by supermarket
/// aisle in walk order. Ticking items off and pushing them into the pantry
/// closes the loop — bought food becomes pantry stock, which in turn drops
/// those ingredients off the next recompute.
struct GroceryListView: View {
  var model: PantryModel

  @State private var lines: [GroceryLine] = []
  /// Favourites nobody in the house currently has any of. Computed in
  /// `refresh` rather than per redraw, because it walks the pantry.
  @State private var wantedFavourites: [Favourite] = []
  /// What the household has asked for and nobody here has answered.
  @State private var nudges: [UrgentRequest] = []
  @State private var share = HouseholdShareStore.shared
  @State private var newItem = ""
  @State private var refreshing = false
  /// Set when ticked lines reached the pantry but their amounts did not.
  @State private var stockNote: String?
  @FocusState private var addFieldFocused: Bool
  /// Counters for sensory feedback, bumped by the action itself rather than
  /// derived from list state: a remote merge also changes the counts, and the
  /// phone should not buzz for someone else's shopping.
  @State private var tickFeedback = 0
  @State private var stockedFeedback = 0
  @Environment(\.openURL) private var openURL
  private var settings: HouseholdSettings { HouseholdSettings.shared }

  private var store: GroceryListStore { GroceryListStore.shared }
  private var checkedCount: Int { lines.filter(\.checked).count }
  private var remaining: Int { lines.count - checkedCount }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          header
          addRow
          // Above everything, including the list itself. A nudge is somebody
          // saying "now" — burying it under the week's shopping is the same as
          // not showing it.
          NudgeBanner(nudges: nudges, onAcknowledge: acknowledge, onResolve: resolve)
          stockNoteCard
          favouritesCard
          if refreshing && lines.isEmpty {
            loadingRow
          } else if lines.isEmpty {
            EmptyStateCard(
              systemImage: "basket",
              title: "Nothing to buy",
              message: "Plan a few meals and anything the pantry is missing shows up here."
            )
          } else {
            ForEach(GroceryListStore.grouped(lines), id: \.aisle) { section in
              aisleSection(section.aisle, section.lines)
            }
            if checkedCount > 0 { checkedActions }
          }
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      // The check-off is done eyes-off, mid-shop; the tap needs to land in the
      // hand, not just on the screen. The scanners already set this
      // expectation on every capture.
      .sensoryFeedback(.impact(weight: .light), trigger: tickFeedback)
      .sensoryFeedback(.success, trigger: stockedFeedback)
      .task { await refresh() }
      .refreshable { await refresh() }
      // The household poll merges other people's edits into the store on its
      // own schedule, and a file is not observable. Without this the other
      // phone's milk sits on disk behind a screen that never redraws.
      .onChange(of: share.revision) {
        // The same merge that moved the grocery rows may have rewritten the
        // pantry, and `wanted` reads it — so the model is reloaded first
        // rather than judged against pre-merge shelves.
        model.reload()
        lines = store.load()
        nudges = NudgeStore.shared.unanswered()
        recomputeWantedFavourites()
      }
    }
  }

  // MARK: - Pieces

  /// Favourites the house has run out of.
  ///
  /// Deliberately *not* folded into the derived list. A grocery line means
  /// "a meal on the plan needs this"; a favourite means "somebody likes this",
  /// which is a suggestion and not a requirement, and the recompute has no way
  /// to tell the two apart once they are the same kind of row. Kept beside the
  /// list, one tap from being on it.
  @ViewBuilder private var favouritesCard: some View {
    if !wantedFavourites.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("Favourites you're out of", color: Theme.amber)
        VStack(spacing: 0) {
          ForEach(Array(wantedFavourites.enumerated()), id: \.element.id) { index, favourite in
            Button {
              store.addManual(name: favourite.displayName)
              lines = store.load()
              recomputeWantedFavourites()
              share.noteLocalChange()
            } label: {
              HStack(spacing: 10) {
                Image(systemName: "star.fill")
                  .font(.caption)
                  .foregroundStyle(Theme.amber)
                VStack(alignment: .leading, spacing: 1) {
                  Text(favourite.displayName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                  if let whose = share.attribution(for: favourite.addedBy) {
                    Text("\(whose)'s favourite")
                      .font(.caption2)
                      .foregroundStyle(Theme.ink.opacity(0.5))
                  }
                }
                Spacer()
                Image(systemName: "plus.circle")
                  .font(.body)
                  .foregroundStyle(Theme.olive)
              }
              .padding(.vertical, 9)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if index < wantedFavourites.count - 1 {
              Divider().overlay(Theme.rule)
            }
          }
        }
        .pantryCard()
      }
    }
  }

  private var header: some View {
    PageHeader("List", subtitle: subtitle) {
      RoundIconButton(systemImage: "arrow.clockwise", label: "Refresh from plan") {
        Task { await refresh() }
      }
      .disabled(refreshing)
    }
  }

  private var subtitle: String {
    if lines.isEmpty { return "Built from what you planned." }
    if remaining == 0 { return "All \(lines.count) picked up." }
    return "\(remaining) to buy\(checkedCount > 0 ? " · \(checkedCount) in the cart" : "")."
  }

  private var addRow: some View {
    HStack(spacing: 10) {
      TextField("Add something else", text: $newItem)
        .textFieldStyle(.pantry)
        .autocorrectionDisabled()
        .submitLabel(.done)
        .focused($addFieldFocused)
        .onSubmit(addManual)
      Button(action: addManual) {
        Image(systemName: "plus")
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.cream)
          .frame(width: 44, height: 44)
          .background(Theme.olive, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
          .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
      }
      .buttonStyle(.plain)
      .disabled(newItem.trimmingCharacters(in: .whitespaces).isEmpty)
      .accessibilityLabel("Add to list")
    }
  }

  /// The one place "you bought it, the pantry did not take it" is said out
  /// loud. Quiet and dismissible: it is a mismatch to resolve, not an error.
  @ViewBuilder private var stockNoteCard: some View {
    if let stockNote {
      HStack(alignment: .top, spacing: 12) {
        IconBadge(systemImage: "exclamationmark.triangle.fill", tint: Theme.scanMiss)
        Text(stockNote)
          .font(.subheadline)
          .foregroundStyle(Theme.ink)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button {
          self.stockNote = nil
        } label: {
          Image(systemName: "xmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.ink.opacity(0.4))
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss")
      }
      .pantryCard()
    }
  }

  private var loadingRow: some View {
    HStack(spacing: 10) {
      ProgressView().tint(Theme.olive)
      Text("Working out what you need…")
        .font(.subheadline)
        .foregroundStyle(Theme.ink.opacity(0.6))
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 40)
  }

  private func aisleSection(_ aisle: GroceryAisle, _ rows: [GroceryLine]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: aisle.icon)
          .font(.caption)
        Text(aisle.title.uppercased())
          .font(.caption.weight(.semibold))
          .tracking(1.1)
      }
      .foregroundStyle(Theme.olive)
      .padding(.leading, 4)

      VStack(spacing: 0) {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, line in
          VStack(spacing: 0) {
            lineRow(line)
            if index != rows.count - 1 { Divider().overlay(Theme.rule) }
          }
        }
      }
      .pantryCard(vertical: 6)
    }
  }

  private func lineRow(_ line: GroceryLine) -> some View {
    HStack(spacing: 12) {
      // The circle only *shows* the state; the whole row is the tap target
      // (`onTapGesture` below). When this was its own Button, two
      // recognizers overlapped on the same rows and taps near the circle
      // landed on neither — the classic "tap sometimes does nothing".
      Image(systemName: line.checked ? "checkmark.circle.fill" : "circle")
        .font(.title3)
        .foregroundStyle(line.checked ? Theme.olive : Theme.ink.opacity(0.25))

      VStack(alignment: .leading, spacing: 2) {
        Text(line.name.capitalized)
          .font(.body.weight(.medium))
          .foregroundStyle(line.checked ? Theme.ink.opacity(0.4) : Theme.ink)
          .strikethrough(line.checked, color: Theme.ink.opacity(0.35))
          .multilineTextAlignment(.leading)
        if let subtitle = line.subtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.45))
            .lineLimit(1)
        }
        // Quiet on purpose: one caption, only when somebody else put the row
        // there. Rows added before sharing existed carry no author and render
        // with nothing extra at all.
        if let author = share.attribution(for: line.addedBy) {
          Text("Added by \(author)")
            .font(.caption2)
            .foregroundStyle(Theme.olive)
            .lineLimit(1)
        }
      }

      Spacer(minLength: 8)

      if let measure = line.measure, !measure.isEmpty {
        Text(measure)
          .font(.caption.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(line.checked ? 0.3 : 0.55))
      }

      // The same menu the long press opens, behind a control you can see.
      // Without it, removal was reachable only by knowing to hold the row —
      // and a line nobody wants gets ticked off instead, which then wrongly
      // feeds "Add to pantry".
      Menu {
        // Only when a shop is set, because "Find at" with nothing after it is
        // a menu item that cannot mean anything. It opens the shop's own
        // search for this item's name — no price, no stock, because nothing
        // here knows either.
        if let title = GroceryStoreDirectory.lookupTitle(for: settings.storeLabel) {
          Button {
            if let url = GroceryStoreDirectory.searchURL(
              for: line.name, at: settings.storeLabel)
            {
              openURL(url)
            }
          } label: {
            Label(title, systemImage: "magnifyingglass")
          }
        }
        Button(role: .destructive) {
          remove(line)
        } label: {
          Label("Remove", systemImage: "trash")
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(.caption.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.35))
          .frame(width: 28, height: 28)
          .contentShape(Rectangle())
      }
      .accessibilityLabel("More options for \(line.name)")
    }
    .padding(.vertical, 10)
    .contentShape(Rectangle())
    .onTapGesture { toggle(line) }
    // No context menu. It predates the visible ellipsis menu, which now
    // carries the same single action — and a long press that pops a menu
    // competes with the scroll drag, so people got a menu when they meant
    // to fling the list.
    .accessibilityElement(children: .combine)
    .accessibilityAction(named: line.checked ? "Uncheck" : "Check off") { toggle(line) }
    .accessibilityAction(named: "Remove") { remove(line) }
    .accessibilityAction(named: GroceryStoreDirectory.lookupTitle(for: settings.storeLabel) ?? "Find at store") {
      if let url = GroceryStoreDirectory.searchURL(for: line.name, at: settings.storeLabel) {
        openURL(url)
      }
    }
  }

  private func remove(_ line: GroceryLine) {
    store.remove(id: line.id)
    lines = store.load()
    recomputeWantedFavourites()
    share.noteLocalChange()
  }

  private var checkedActions: some View {
    VStack(spacing: 10) {
      Button {
        stockChecked()
      } label: {
        Label("Add \(checkedCount) to pantry", systemImage: "cabinet")
      }
      .buttonStyle(PrimaryButtonStyle(tint: Theme.olive))

      Button {
        store.removeChecked()
        lines = store.load()
        recomputeWantedFavourites()
        share.noteLocalChange()
      } label: {
        Text("Clear picked up")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(0.55))
          .frame(maxWidth: .infinity, minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }
    .padding(.top, 4)
  }

  // MARK: - Actions

  private func toggle(_ line: GroceryLine) {
    store.setChecked(!line.checked, id: line.id)
    lines = store.load()
    tickFeedback += 1
    share.noteLocalChange()
  }

  private func addManual() {
    let text = newItem.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return }
    store.addManual(name: text)
    newItem = ""
    addFieldFocused = false
    lines = store.load()
    recomputeWantedFavourites()
    share.noteLocalChange()
  }

  /// Re-answers `wanted` from the current list and pantry. `wanted`'s own
  /// rule drops anything already on the list, so every mutation that adds or
  /// removes a line calls this — leaving it to the next full refresh keeps
  /// the card offering what the user was just told to buy.
  private func recomputeWantedFavourites() {
    wantedFavourites = Self.wanted(
      FavouriteStore.shared.load(), pantry: model.items, lines: lines)
  }

  private func refresh() async {
    refreshing = true
    defer { refreshing = false }
    model.reload()
    lines = await store.refresh()
    // No-op unless the user turned sharing on. Runs after the recompute so
    // the household sees the same list this phone just settled on.
    await share.sync()
    lines = store.load()
    recomputeWantedFavourites()
    nudges = NudgeStore.shared.unanswered()
  }

  /// "I've got it." Also puts the thing on the list, because saying you will
  /// buy something and then having to type it in is how it gets forgotten.
  private func acknowledge(_ nudge: UrgentRequest) {
    NudgeStore.shared.acknowledge(id: nudge.id)
    store.addManual(name: nudge.displayName)
    lines = store.load()
    recomputeWantedFavourites()
    nudges = NudgeStore.shared.unanswered()
    HouseholdNudgeNotifier.withdraw([nudge.id])
    share.noteLocalChange()
  }

  /// Clears it for the whole household — bought already, or asked in error.
  private func resolve(_ nudge: UrgentRequest) {
    NudgeStore.shared.resolve(id: nudge.id)
    nudges = NudgeStore.shared.unanswered()
    HouseholdNudgeNotifier.withdraw([nudge.id])
    share.noteLocalChange()
  }

  /// Which favourites the house has actually run out of.
  ///
  /// A row that is out of stock counts as run out: `isOut` is the pantry
  /// saying "you told me this is gone, I am keeping the row as a reminder",
  /// which is precisely the state a favourite exists to catch. Anything
  /// already on the list is dropped too — suggesting what you have just been
  /// told to buy is noise.
  ///
  /// Pure and static so the rule is testable without a view, a pantry file or
  /// a household.
  nonisolated static func wanted(
    _ favourites: [Favourite], pantry: [PantryItem], lines: [GroceryLine]
  ) -> [Favourite] {
    let stocked = Set(pantry.filter { !$0.isOut }.map(Favourite.key(for:)))
    let listed = Set(lines.filter { $0.deletedAt == nil }.map(\.matchKey))
    return favourites.filter { favourite in
      guard !favourite.itemKey.isEmpty, !stocked.contains(favourite.itemKey) else { return false }
      return !listed.contains(PantryStore.normalize(favourite.displayName))
    }
  }

  /// Moves ticked items into the pantry, then drops them from the list. The
  /// next recompute will not re-add them, because the pantry now covers them.
  ///
  /// Except for the lines the pantry would not take an amount for. Those stay
  /// ticked off nothing: dropping them anyway left the user with a list that
  /// says they are done and a stock figure that never moved, silently. They go
  /// back to unchecked and `stockNote` says why.
  private func stockChecked() {
    let picked = lines.filter(\.checked)
    guard !picked.isEmpty else { return }
    let items = picked.map { line -> PantryItem in
      let parsed = PantryItem.parsedMeasure(line.measure)
      return PantryItem.stocked(
        name: line.name, quantity: parsed.quantity, unit: parsed.unit)
    }
    let result = GroceryStocking.apply(lines: picked, outcomes: model.addAll(items))
    // Unticked before the sweep rather than re-added after it: `removeChecked`
    // tombstones, and a tombstone travels to the other phones.
    for line in result.unresolved { store.setChecked(false, id: line.id) }
    store.removeChecked()
    stockNote = result.message
    lines = store.load()
    recomputeWantedFavourites()
    stockedFeedback += 1
    share.noteLocalChange()
  }
}

/// What "Add to pantry" actually managed, per ticked line.
///
/// Ticking a line means two things at once — I bought this, and the pantry now
/// covers it — and `PantryStore.addOrTopUp` is the only thing that knows when
/// the second half failed: "1 item" of flour does not go onto a row typed as
/// `500 g`, and inventing a conversion there would be worse than declining
/// one. Declining it quietly, though, is how the list emptied while the stock
/// stood still. Split out of the view so the decision is testable without one.
enum GroceryStocking {
  struct Result: Equatable {
    /// Lines whose amount reached the pantry. Safe to clear off the list.
    var stocked: [GroceryLine] = []
    /// Lines the pantry took the expiry and the photo from but not the amount.
    var unresolved: [GroceryLine] = []
    /// Copy for the user, or nil when everything landed.
    var message: String?
  }

  /// `outcomes` are `PantryModel.addAll`'s, in the order the lines were passed.
  static func apply(lines: [GroceryLine], outcomes: [PantryStore.AddOutcome]) -> Result {
    var result = Result()
    var units: Set<String> = []
    for (index, line) in lines.enumerated() {
      if index < outcomes.count, case .unmergeableUnit(let row) = outcomes[index] {
        result.unresolved.append(line)
        if let unit = row.unit?.nilIfEmpty { units.insert(unit) }
      } else {
        result.stocked.append(line)
      }
    }
    result.message = message(for: result.unresolved, units: units)
    return result
  }

  static func message(for unresolved: [GroceryLine], units: Set<String>) -> String? {
    guard let first = unresolved.first else { return nil }
    let name = first.name.capitalized
    let subject =
      unresolved.count == 1 ? "\(name) is" : "\(name) and \(unresolved.count - 1) more are"
    // Naming the unit only when there is one of them: "measured in g and cans"
    // reads like a bug report, and the row is one tap away either way.
    let where_ =
      units.count == 1
      ? "already in the pantry measured in \(units.first ?? "")"
      : "already in the pantry in a different unit"
    return
      "\(subject) \(where_), so the amount did not change. Left on the list — set it on the pantry row."
  }
}
