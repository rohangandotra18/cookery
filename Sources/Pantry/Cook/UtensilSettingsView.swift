import SwiftUI

/// "Your kitchen" — what you own, what size it is, and what the coach has
/// learned about how you cook.
///
/// Deliberately editable rather than inferred. The whole feature rests on the
/// app believing the user about their own cupboards, so there is no "we noticed
/// you might own a wok". It also mirrors how Settings already lets you forget
/// remembered looks: anything the app learned, you can see and delete.
///
/// No `NavigationStack` of its own — it is pushed from Settings and from the
/// guided cook, and nesting stacks breaks the back button on both.
struct UtensilSettingsView: View {
  @Bindable private var inventory = UtensilInventory.shared
  @Bindable private var substitutions = UtensilSubstitutionMemory.shared
  @Bindable private var timing = CookTimingMemory.shared

  @State private var showResetConfirm = false
  @State private var showForgetTimingConfirm = false
  /// Thirty-eight utensils across nine sections is more than a thumb wants to
  /// walk. The field narrows the same grouped list rather than replacing it
  /// with a flat one, so a match stays under the heading that explains it.
  @State private var query = ""

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        PageHeader(
          "Your kitchen",
          subtitle: "What you own decides the quantities, the batches and the timings."
        )

        searchField

        ForEach(visibleGroups, id: \.role) { group in
          VStack(alignment: .leading, spacing: 8) {
            SectionLabel(group.role.title)
            VStack(spacing: 0) {
              ForEach(Array(group.utensils.enumerated()), id: \.element) { index, utensil in
                utensilRow(utensil, isLast: index == group.utensils.count - 1)
              }
            }
            .pantryCard()
          }
        }

        if isSearching && visibleGroups.isEmpty {
          EmptyStateCard(
            systemImage: "magnifyingglass",
            title: "Nothing matches",
            message: "No pan, pot or tool is called \u{201C}\(query.trimmingCharacters(in: .whitespaces))\u{201D}."
          )
        }

        // Hidden while searching. They are not utensils, and leaving them
        // below a filtered list reads as though they matched.
        if !isSearching {
          rememberedSubstitutions
          learnedTiming

          // Centred inside a full-width label rather than outside a bare
          // `Button`: a `.frame` applied to the button grows its layout box and
          // leaves the tap target on the text.
          Button { showResetConfirm = true } label: {
            Text("Reset to a basic kitchen")
              .font(.subheadline.weight(.medium))
              .foregroundStyle(Theme.olive)
              .frame(maxWidth: .infinity, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .padding(.top, 4)
        }
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
    // Settings and Cook hide their own navigation bars. A screen pushed from
    // one of them has to ask for the bar back or it arrives with no way out.
    .toolbar(.visible, for: .navigationBar)
    .confirmationDialog(
      "Reset your kitchen?", isPresented: $showResetConfirm, titleVisibility: .visible
    ) {
      Button("Reset to the basics", role: .destructive) { inventory.resetToBasics() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This puts back the starting set of pans, pots and tools, and forgets the sizes you set.")
    }
    .confirmationDialog(
      "Forget your cook times?", isPresented: $showForgetTimingConfirm, titleVisibility: .visible
    ) {
      Button("Forget", role: .destructive) { timing.forgetAll() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Recipe times go back to what the recipe says until you cook a few more.")
    }
  }

  // MARK: - Search

  private var isSearching: Bool {
    !query.trimmingCharacters(in: .whitespaces).isEmpty
  }

  /// The catalogue, narrowed to what matches, with empty sections dropped.
  private var visibleGroups: [(role: UtensilRole, utensils: [Utensil])] {
    let needle = Self.folded(query)
    guard !needle.isEmpty else { return UtensilInventory.catalogByRole() }
    return UtensilInventory.catalogByRole().compactMap { group in
      // The role name counts as a match, so "pan" finds the whole Pans
      // section and "appliance" finds the blender you could not name.
      if Self.folded(group.role.title).contains(needle) { return group }
      let hits = group.utensils.filter { Self.folded($0.title).contains(needle) }
      return hits.isEmpty ? nil : (group.role, hits)
    }
  }

  /// Lowercased, accent-folded, and stripped of the punctuation nobody types.
  ///
  /// `Utensil.title` for the chef's knife carries a typographic apostrophe
  /// (U+2019). A plain case-insensitive contains would fail on "chef's knife"
  /// and on "chefs knife" alike, which makes the one row a search must never
  /// hide the one row it hid.
  private static func folded(_ text: String) -> String {
    text
      .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
      .replacingOccurrences(of: "[^a-z0-9 ]+", with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespaces)
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(Theme.ink.opacity(0.4))
      TextField("Search your kitchen", text: $query)
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .submitLabel(.done)
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(Theme.ink.opacity(0.3))
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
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

  // MARK: - Rows

  /// One kind of utensil: a toggle, then one size row per copy owned.
  ///
  /// The catalogue stays one row per kind — that is what keeps thirty-eight
  /// utensils scannable — and owning two skillets adds a second size row under
  /// the same heading rather than a second entry in the list.
  @ViewBuilder
  private func utensilRow(_ utensil: Utensil, isLast: Bool) -> some View {
    let copies = inventory.copies(of: utensil)
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        IconBadge(
          systemImage: utensil.icon, tint: copies.isEmpty ? Theme.ink.opacity(0.3) : Theme.olive)
        Text(utensil.title)
          .foregroundStyle(Theme.ink)
        Spacer(minLength: 8)
        Toggle(utensil.title, isOn: Binding(
          get: { inventory.owns(utensil) },
          set: { _ in inventory.toggle(utensil) }
        ))
        .labelsHidden()
        .tint(Theme.olive)
      }
      .padding(.vertical, 10)

      if utensil.isSized, !copies.isEmpty {
        ForEach(copies) { copy in
          sizeRow(copy, canRemove: copies.count > 1)
        }
        // The batching maths reaches for one vessel, never the sum of two —
        // see `CookPlan.batchNotes`. So the screen has to say which one, or a
        // second smaller pan looks like extra capacity it is not.
        if copies.count > 1 {
          Text("Batches are worked out from the \(copies[0].title.lowercased()), the roomiest one.")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.45))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 10)
            .padding(.leading, 46)
        }
        if copies.count < UtensilInventory.maxCopies {
          Button { inventory.addAnother(utensil) } label: {
            Text("Add another \(utensil.title.lowercased())")
              .font(.subheadline.weight(.medium))
              .foregroundStyle(Theme.olive)
              .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .padding(.bottom, 8)
          .padding(.leading, 46)
        }
      }
      if !isLast {
        Divider().overlay(Theme.rule)
      }
    }
  }

  /// A 10" skillet is not a 12" one, and that difference is exactly what turns
  /// "sear the chicken" into "sear the chicken in two batches".
  ///
  /// Everything here is keyed by the copy's id, not by its kind: with two
  /// skillets on screen a kind-keyed setter moved whichever row sorted first,
  /// however hard you pressed the other one's stepper.
  ///
  /// The remove control takes the place of the "Across"/"Holds" word rather
  /// than sitting beside it. That row already runs to about 210pt inside a
  /// card that gives it 200 on an iPhone SE, and the `"` and `L` on the value
  /// say what the number means anyway.
  @ViewBuilder
  private func sizeRow(_ copy: OwnedUtensil, canRemove: Bool) -> some View {
    switch copy.capacity {
    case .diameter(let inches):
      HStack(spacing: 12) {
        sizeLead("Across", copy: copy, canRemove: canRemove)
        Spacer()
        Text(String(format: "%g\"", inches))
          .font(.subheadline.weight(.semibold).monospacedDigit())
          .foregroundStyle(Theme.ink)
        Stepper("Diameter", value: Binding(
          get: { inches },
          set: { inventory.setInches($0, forID: copy.id) }
        ), in: UtensilInventory.inchRange, step: 1)
        .labelsHidden()
      }
      .padding(.bottom, 10)
      .padding(.leading, 46)
    case .volume(let litres):
      HStack(spacing: 12) {
        sizeLead("Holds", copy: copy, canRemove: canRemove)
        Spacer()
        Text(String(format: "%g L", litres))
          .font(.subheadline.weight(.semibold).monospacedDigit())
          .foregroundStyle(Theme.ink)
        Stepper("Capacity", value: Binding(
          get: { litres },
          set: { inventory.setLitres($0, forID: copy.id) }
        ), in: UtensilInventory.litreRange, step: 0.5)
        .labelsHidden()
      }
      .padding(.bottom, 10)
      .padding(.leading, 46)
    case nil:
      EmptyView()
    }
  }

  /// The word at the start of a size row, or a remove button in its place once
  /// there is more than one to remove.
  @ViewBuilder
  private func sizeLead(_ word: String, copy: OwnedUtensil, canRemove: Bool) -> some View {
    if canRemove {
      Button { inventory.remove(id: copy.id) } label: {
        Image(systemName: "minus.circle")
          .font(.body)
          .foregroundStyle(Theme.ink.opacity(0.3))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Remove the \(copy.title.lowercased())")
    } else {
      Text(word)
        .font(.subheadline)
        .foregroundStyle(Theme.ink.opacity(0.6))
    }
  }

  // MARK: - Remembered substitutions

  private var rememberedSubstitutions: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Remembered swaps")
      VStack(spacing: 0) {
        if substitutions.verdicts.isEmpty {
          Text("When you accept or turn down a stand-in during a cook, it is remembered here and not asked again.")
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.55))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        }
        ForEach(Array(substitutions.verdicts.enumerated()), id: \.element.id) { index, verdict in
          VStack(spacing: 0) {
            HStack(spacing: 12) {
              IconBadge(
                systemImage: verdict.accepted ? "checkmark" : "xmark",
                tint: verdict.accepted ? Theme.olive : Theme.ink.opacity(0.35))
              VStack(alignment: .leading, spacing: 2) {
                Text(verdict.summary)
                  .font(.subheadline)
                  .foregroundStyle(Theme.ink)
                Text(verdict.count == 1 ? "once" : "\(verdict.count) times")
                  .font(.caption)
                  .foregroundStyle(Theme.ink.opacity(0.45))
              }
              Spacer(minLength: 8)
              Button("Forget") {
                substitutions.forget(required: verdict.required, stand: verdict.stand)
              }
              .font(.subheadline.weight(.medium))
              .foregroundStyle(Theme.olive)
            }
            .padding(.vertical, 10)
            if index < substitutions.verdicts.count - 1 {
              Divider().overlay(Theme.rule)
            }
          }
        }
      }
      .pantryCard()
    }
  }

  // MARK: - Learned timing

  private var learnedTiming: some View {
    let profile = timing.profile
    let factor = profile.global.factor
    let percent = Int(((factor - 1) * 100).rounded())
    return VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Your pace")
      VStack(spacing: 0) {
        HStack(spacing: 12) {
          IconBadge(systemImage: "gauge.medium", tint: Theme.olive)
          VStack(alignment: .leading, spacing: 2) {
            Text(paceSentence(cooks: profile.cookCount, percent: percent))
              .font(.subheadline)
              .foregroundStyle(Theme.ink)
              .fixedSize(horizontal: false, vertical: true)
            Text(profile.cookCount == 1 ? "from 1 finished cook" : "from \(profile.cookCount) finished cooks")
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.45))
          }
          Spacer(minLength: 8)
          Button("Forget") { showForgetTimingConfirm = true }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.olive)
            .disabled(profile.cookCount == 0)
        }
        .padding(.vertical, 10)
      }
      .pantryCard()
    }
  }

  private func paceSentence(cooks: Int, percent: Int) -> String {
    guard cooks > 0 else { return "Cook something with the coach and it will learn your pace." }
    if percent >= 5 { return "You take about \(percent)% longer than recipes claim." }
    if percent <= -5 { return "You are about \(-percent)% quicker than recipes claim." }
    return "You cook at about the pace recipes assume."
  }
}
