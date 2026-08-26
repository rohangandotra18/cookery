import SwiftUI

/// The editing controls for the dietary profile, factored out of the setup
/// wizard so `SettingsView` can present the *same* views. Keeping one copy is
/// the point: a diet added here appears in both places automatically.

// MARK: - Diets

/// Multi-select list of diets the household follows.
struct DietPicker: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    VStack(spacing: 0) {
      ForEach(Array(Diet.allCases.enumerated()), id: \.element) { index, diet in
        let on = profile.diets.contains(diet)
        VStack(spacing: 0) {
          Button {
            profile.toggle(diet)
          } label: {
            HStack(spacing: 12) {
              Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(on ? Theme.sage : Theme.ink.opacity(0.25))
              VStack(alignment: .leading, spacing: 2) {
                Text(diet.title)
                  .font(.body.weight(.medium))
                  .foregroundStyle(Theme.ink)
                Text(diet.blurb)
                  .font(.caption)
                  .foregroundStyle(Theme.ink.opacity(0.5))
              }
              Spacer()
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          if index != Diet.allCases.count - 1 { Divider().overlay(Theme.rule) }
        }
      }
    }
    .pantryCard(vertical: 6)
  }
}

// MARK: - Household members and allergies

/// Named household members, each with their own allergen toggles — and,
/// with `includeDiets`, their own diet toggles too. The larger-household
/// setup path (more than two people) uses that form: every person gets a
/// name and their own restrictions, which is also what syncs to the
/// account.
struct HouseholdAllergyEditor: View {
  @Bindable var profile: HouseholdProfile
  var includeDiets = false
  @State private var expanded: UUID?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if profile.members.isEmpty {
        Text("No one added yet. Add anyone with an allergy so their food never gets suggested.")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .frame(maxWidth: .infinity, alignment: .leading)
          .pantryCard()
      } else {
        VStack(spacing: 0) {
          ForEach(Array(profile.members.enumerated()), id: \.element.id) { index, member in
            VStack(spacing: 0) {
              memberRow(member)
              if expanded == member.id {
                if includeDiets { dietGrid(for: member) }
                allergenGrid(for: member)
              }
              if index != profile.members.count - 1 { Divider().overlay(Theme.rule) }
            }
          }
        }
        .pantryCard(vertical: 6)
      }

      Button {
        profile.addMember()
        expanded = profile.members.last?.id
      } label: {
        Label("Add person", systemImage: "person.badge.plus")
          .font(.subheadline.weight(.semibold))
      }
      .buttonStyle(.pantryPill)
    }
  }

  private func memberRow(_ member: HouseholdMember) -> some View {
    HStack(spacing: 12) {
      TextField("Name", text: nameBinding(for: member))
        .font(.body.weight(.medium))
        .foregroundStyle(Theme.ink)
        .textFieldStyle(.plain)
        .autocorrectionDisabled()

      if !member.allergens.isEmpty || (includeDiets && !member.diets.isEmpty) {
        Text(
          (member.diets.map(\.title) + member.allergens.map(\.title))
            .joined(separator: ", ")
        )
        .font(.caption)
        .foregroundStyle(Theme.terracotta)
        .lineLimit(1)
      }

      Button {
        withAnimation(.snappy(duration: 0.2)) {
          expanded = expanded == member.id ? nil : member.id
        }
      } label: {
        Image(systemName: expanded == member.id ? "chevron.up" : "chevron.down")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.35))
      }
      .buttonStyle(.plain)
      .accessibilityLabel(expanded == member.id ? "Hide allergies" : "Edit allergies")

      Button {
        profile.removeMember(id: member.id)
      } label: {
        Image(systemName: "minus.circle")
          .font(.body)
          .foregroundStyle(Theme.ink.opacity(0.3))
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Remove \(member.displayName)")
    }
    .padding(.vertical, 10)
  }

  /// Per-person diets, shown above the allergen grid on the per-person
  /// setup path. Sage rather than terracotta: a diet flags a dish, an
  /// allergy removes it, and the colours keep carrying that difference.
  private func dietGrid(for member: HouseholdMember) -> some View {
    let columns = [GridItem(.adaptive(minimum: 108), spacing: 8)]
    return VStack(alignment: .leading, spacing: 6) {
      Text("Diets")
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.ink.opacity(0.45))
      LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
        ForEach(Diet.allCases, id: \.self) { diet in
          let on = member.diets.contains(diet)
          Button {
            profile.toggle(diet, forMemberID: member.id)
          } label: {
            HStack(spacing: 5) {
              Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.caption)
              Text(diet.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            }
            .foregroundStyle(on ? Theme.cream : Theme.ink.opacity(0.7))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Theme.sage : Theme.parchment, in: Capsule())
            .overlay(Capsule().stroke(Theme.rule, lineWidth: on ? 0 : 1))
          }
          .buttonStyle(.plain)
        }
      }
      Text("Allergies")
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.ink.opacity(0.45))
        .padding(.top, 4)
    }
    .padding(.bottom, 2)
  }

  private func allergenGrid(for member: HouseholdMember) -> some View {
    let columns = [GridItem(.adaptive(minimum: 108), spacing: 8)]
    return LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
      ForEach(Allergen.allCases, id: \.self) { allergen in
        let on = member.allergens.contains(allergen)
        Button {
          profile.toggle(allergen, forMemberID: member.id)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
              .font(.caption)
            Text(allergen.title)
              .font(.caption.weight(.medium))
              .lineLimit(1)
          }
          .foregroundStyle(on ? Theme.cream : Theme.ink.opacity(0.7))
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(on ? Theme.terracotta : Theme.parchment, in: Capsule())
          .overlay(Capsule().stroke(Theme.rule, lineWidth: on ? 0 : 1))
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.bottom, 12)
  }

  private func nameBinding(for member: HouseholdMember) -> Binding<String> {
    Binding(
      get: { profile.members.first { $0.id == member.id }?.name ?? "" },
      set: { newValue in
        guard let idx = profile.members.firstIndex(where: { $0.id == member.id }) else { return }
        profile.members[idx].name = newValue
      }
    )
  }
}

// MARK: - Planning style

/// Choice between planning by day of the week and keeping a simple list.
struct PlanningStylePicker: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    VStack(spacing: 0) {
      ForEach(Array(PlanningStyle.allCases.enumerated()), id: \.element) { index, style in
        let on = profile.planningStyle == style
        VStack(spacing: 0) {
          Button {
            profile.planningStyle = style
          } label: {
            HStack(spacing: 12) {
              Image(systemName: on ? "largecircle.fill.circle" : "circle")
                .font(.title3)
                .foregroundStyle(on ? Theme.sage : Theme.ink.opacity(0.25))
              VStack(alignment: .leading, spacing: 2) {
                Text(style.title)
                  .font(.body.weight(.medium))
                  .foregroundStyle(Theme.ink)
                Text(style.blurb)
                  .font(.caption)
                  .foregroundStyle(Theme.ink.opacity(0.5))
                  .fixedSize(horizontal: false, vertical: true)
                  .multilineTextAlignment(.leading)
              }
              Spacer()
              Image(systemName: style.icon)
                .foregroundStyle(Theme.ink.opacity(0.25))
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          if index != PlanningStyle.allCases.count - 1 { Divider().overlay(Theme.rule) }
        }
      }
    }
    .pantryCard(vertical: 6)
  }
}

// MARK: - Household size

struct HouseholdSizeRow: View {
  @Bindable var settings: HouseholdSettings

  var body: some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: "person.2.fill")
      Text("People in the house")
        .foregroundStyle(Theme.ink)
      Spacer()
      Text("\(settings.householdSize)")
        .font(.body.weight(.semibold).monospacedDigit())
        .foregroundStyle(Theme.ink)
      Stepper("People in the house", value: $settings.householdSize, in: 1...12)
        .labelsHidden()
    }
    .pantryCard()
  }
}
