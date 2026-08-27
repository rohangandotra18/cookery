import SwiftUI

/// First-launch setup: who is eating, what they cannot eat, and how they want
/// to plan. Every step is skippable — the defaults (no diets, no allergies,
/// plan by day) are a working configuration, so nobody is trapped here.
///
/// The step bodies come from `DietaryEditors`, the same views Settings uses,
/// so the two can never drift.
struct OnboardingView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var step = 0

  private var profile: HouseholdProfile { HouseholdProfile.shared }
  @Bindable private var settings = HouseholdSettings.shared

  private let lastStep = 2

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          progress
          switch step {
          case 0: whoIsEating
          case 1: allergies
          default: planning
          }
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .safeAreaInset(edge: .bottom) { footer }
      .toolbar(.hidden, for: .navigationBar)
    }
    .interactiveDismissDisabled()
  }

  // MARK: - Progress

  private var progress: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 6) {
        ForEach(0...lastStep, id: \.self) { index in
          Capsule()
            .fill(index <= step ? Theme.olive : Theme.rule)
            .frame(height: 4)
        }
      }
      .padding(.top, 24)

      Text("Step \(step + 1) of \(lastStep + 1)")
        .font(.caption.weight(.semibold))
        .tracking(1.1)
        .foregroundStyle(Theme.ink.opacity(0.45))
    }
  }

  // MARK: - Step 1

  /// Households of one or two keep the light form: a count, the table's
  /// diets, then allergies. Anything bigger switches to a person-by-person
  /// form — with that many eaters, "the household is vegetarian" stops
  /// being how anyone actually eats.
  private var asksPerPerson: Bool { settings.householdSize > 2 }

  private var whoIsEating: some View {
    VStack(alignment: .leading, spacing: 18) {
      stepTitle(
        "Who's eating?",
        "Portions and the grocery list follow this count."
      )
      HouseholdSizeRow(count: $settings.householdSize)

      if asksPerPerson {
        Text("That's a full table — next you'll give each person a name and any dietary restrictions, so every plate is safe for whoever it lands in front of.")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .frame(maxWidth: .infinity, alignment: .leading)
          .pantryCard()
      } else {
        VStack(alignment: .leading, spacing: 8) {
          SectionLabel("Any diets to follow?", color: Theme.olive)
          DietPicker(profile: profile)
          Text("Dishes that clash get a badge, not a ban — you can still cook them.")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.45))
            .padding(.leading, 4)
        }
      }
    }
  }

  // MARK: - Step 2

  @ViewBuilder
  private var allergies: some View {
    if asksPerPerson {
      VStack(alignment: .leading, spacing: 18) {
        stepTitle(
          "Who are they?",
          "A name and any dietary restrictions for each person. Signed in, this saves to your Cookery account so a new phone remembers everyone."
        )
        HouseholdAllergyEditor(profile: profile, includeDiets: true)
      }
    } else {
      VStack(alignment: .leading, spacing: 18) {
        stepTitle(
          "Any allergies?",
          "Add anyone with an allergy. Recipes containing it are hidden everywhere — not just flagged."
        )
        HouseholdAllergyEditor(profile: profile)
      }
    }
  }

  // MARK: - Step 3

  private var planning: some View {
    VStack(alignment: .leading, spacing: 18) {
      stepTitle(
        "How do you plan?",
        "You can change this any time in Settings."
      )
      PlanningStylePicker(profile: profile)
    }
  }

  private func stepTitle(_ title: String, _ blurb: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(Theme.serif(32, relativeTo: .largeTitle))
        .foregroundStyle(Theme.ink)
      Text(blurb)
        .font(.subheadline)
        .foregroundStyle(Theme.ink.opacity(0.6))
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: - Footer

  private var footer: some View {
    VStack(spacing: 10) {
      Button(step == lastStep ? "Start cooking" : "Continue") {
        if step == lastStep {
          finish()
        } else {
          // Entering the per-person step: one row per seat, ready to name.
          // `setMemberCount` rather than a grow-only helper, so stepping the
          // wizard back to a smaller household and forward again does not
          // leave orphan seats behind. Everything it can drop here is blank.
          if step == 0 && asksPerPerson {
            profile.setMemberCount(settings.householdSize)
          }
          withAnimation(.snappy(duration: 0.25)) { step += 1 }
        }
      }
      .buttonStyle(.pantryPrimary)

      HStack {
        if step > 0 {
          Button("Back") {
            withAnimation(.snappy(duration: 0.25)) { step -= 1 }
          }
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(0.55))
        }
        Spacer()
        Button("Skip setup") { finish() }
          .font(.subheadline.weight(.medium))
          .foregroundStyle(Theme.ink.opacity(0.45))
      }
    }
    .padding(.horizontal, Theme.margin)
    .padding(.top, 12)
    .padding(.bottom, 8)
    .background(Theme.parchment)
  }

  private func finish() {
    // Drop blank members someone added but never filled in, so an empty row
    // does not linger in Settings.
    profile.members.removeAll(where: \.isBlank)
    profile.setupCompleted = true
    dismiss()
  }
}

#Preview {
  OnboardingView()
}
