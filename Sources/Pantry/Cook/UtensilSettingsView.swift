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

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        PageHeader(
          "Your kitchen",
          subtitle: "What you own decides the quantities, the batches and the timings."
        )

        ForEach(UtensilInventory.catalogByRole(), id: \.role) { group in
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

        rememberedSubstitutions
        learnedTiming

        // Centred inside a full-width label rather than outside a bare
        // `Button`: a `.frame` applied to the button grows its layout box and
        // leaves the tap target on the text.
        Button { showResetConfirm = true } label: {
          Text("Reset to a basic kitchen")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.terracotta)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 4)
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

  // MARK: - Rows

  @ViewBuilder
  private func utensilRow(_ utensil: Utensil, isLast: Bool) -> some View {
    let owned = inventory.entry(for: utensil)
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        IconBadge(
          systemImage: utensil.icon, tint: owned == nil ? Theme.ink.opacity(0.3) : Theme.terracotta)
        Text(utensil.title)
          .foregroundStyle(Theme.ink)
        Spacer(minLength: 8)
        Toggle(utensil.title, isOn: Binding(
          get: { inventory.owns(utensil) },
          set: { _ in inventory.toggle(utensil) }
        ))
        .labelsHidden()
        .tint(Theme.sage)
      }
      .padding(.vertical, 10)

      if let owned, utensil.isSized {
        sizeRow(utensil, owned: owned)
      }
      if !isLast {
        Divider().overlay(Theme.rule)
      }
    }
  }

  /// A 10" skillet is not a 12" one, and that difference is exactly what turns
  /// "sear the chicken" into "sear the chicken in two batches".
  @ViewBuilder
  private func sizeRow(_ utensil: Utensil, owned: OwnedUtensil) -> some View {
    switch owned.capacity {
    case .diameter(let inches):
      HStack(spacing: 12) {
        Text("Across")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
        Spacer()
        Text(String(format: "%g\"", inches))
          .font(.subheadline.weight(.semibold).monospacedDigit())
          .foregroundStyle(Theme.ink)
        Stepper("Diameter", value: Binding(
          get: { inches },
          set: { inventory.setInches($0, for: utensil) }
        ), in: 6...20, step: 1)
        .labelsHidden()
      }
      .padding(.bottom, 10)
      .padding(.leading, 46)
    case .volume(let litres):
      HStack(spacing: 12) {
        Text("Holds")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
        Spacer()
        Text(String(format: "%g L", litres))
          .font(.subheadline.weight(.semibold).monospacedDigit())
          .foregroundStyle(Theme.ink)
        Stepper("Capacity", value: Binding(
          get: { litres },
          set: { inventory.setLitres($0, for: utensil) }
        ), in: 0.5...20, step: 0.5)
        .labelsHidden()
      }
      .padding(.bottom, 10)
      .padding(.leading, 46)
    case nil:
      EmptyView()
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
                tint: verdict.accepted ? Theme.sage : Theme.ink.opacity(0.35))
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
              .foregroundStyle(Theme.terracotta)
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
          IconBadge(systemImage: "gauge.medium", tint: Theme.sage)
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
            .foregroundStyle(Theme.terracotta)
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
