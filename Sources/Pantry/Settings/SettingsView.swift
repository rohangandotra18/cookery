import SwiftUI

/// Settings, as a list of rows.
///
/// It used to be a scroll of inline editors, each with a paragraph underneath
/// explaining what it did. That is what "too much text" means: a screen you
/// have to read to use. Now every row states its setting on the left and its
/// current value on the right, the editors that need room have their own
/// screen, and the explanations live on those screens where the person reading
/// them has already decided they care.
///
/// The order is by how often a setting is changed, not by how the code is
/// organised: household first, then what the household eats, then the two
/// display preferences, then the things you touch once.
struct SettingsView: View {
  @Bindable private var settings = HouseholdSettings.shared
  @Bindable private var profile = HouseholdProfile.shared
  private var share = HouseholdShareStore.shared
  @State private var showResetConfirm = false
  @State private var account = AccountStore.shared
  @State private var plan = HouseholdPlanStore.shared
  @State private var showingSignIn = false
  @State private var showingSignOutConfirm = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          PageHeader("Settings")

          group("Account") {
            accountRow
            Divider().overlay(Theme.rule)
            NavigationLink { TasteProfileView() } label: {
              valueRow(
                icon: "chart.pie.fill", tint: Theme.terracotta, title: "Your taste",
                value: account.isSignedIn ? nil : "Sign in", chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { PlanTierView() } label: {
              valueRow(
                icon: "checkmark.shield.fill", tint: Theme.sage, title: "Who can plan",
                value: planTierValue, chevron: true)
            }
            .buttonStyle(.plain)
          }

          group("Household") {
            peopleRow
            // Three or more people get a per-person roster: names, diets,
            // allergies. The row only appears at that size because below it
            // the Diets and Allergies rows already cover everything.
            if settings.householdSize > 2 {
              Divider().overlay(Theme.rule)
              NavigationLink { HouseholdPeopleView(profile: profile) } label: {
                valueRow(
                  icon: "person.text.rectangle.fill", tint: Theme.sage,
                  title: "Names & restrictions", value: peopleValue, chevron: true)
              }
              .buttonStyle(.plain)
            }
            Divider().overlay(Theme.rule)
            NavigationLink { HouseholdShareView() } label: {
              valueRow(
                icon: "person.2.fill", tint: Theme.sage, title: "Sharing",
                value: sharingValue, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            storeRow
          }

          group("Eating") {
            NavigationLink { DietSettingsView(profile: profile) } label: {
              valueRow(
                icon: "leaf.fill", tint: Theme.sage, title: "Diets",
                value: dietsValue, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { AllergySettingsView(profile: profile) } label: {
              valueRow(
                icon: "exclamationmark.triangle.fill", tint: Theme.terracotta,
                title: "Allergies", value: allergiesValue, chevron: true)
            }
            .buttonStyle(.plain)
          }

          group("Cooking") {
            NavigationLink { PlanningStyleSettingsView(profile: profile) } label: {
              valueRow(
                icon: "calendar", tint: Theme.terracotta, title: "Planning",
                value: profile.planningStyle.title, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { UtensilSettingsView() } label: {
              valueRow(
                icon: "frying.pan", tint: Theme.terracotta, title: "Your kitchen",
                value: nil, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            // Says the same thing as the toggle on the recipe screen, because
            // it is the same setting. It no longer hides the recipe's own
            // amounts — both are shown; this only decides which is the big one.
            HStack(spacing: 12) {
              IconBadge(systemImage: "scalemass.fill")
              VStack(alignment: .leading, spacing: 2) {
                Text("Lead with metric")
                  .font(.body)
                  .foregroundStyle(Theme.ink)
                Text("Puts grams and millilitres first. The recipe's own amounts stay underneath.")
                  .font(.caption)
                  .foregroundStyle(Theme.ink.opacity(0.5))
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer(minLength: 12)
              Toggle("Lead with metric", isOn: $settings.convertToGrams)
                .labelsHidden()
                .tint(Theme.sage)
            }
            .padding(.vertical, 12)
          }

          group("Setup") {
            Button {
              showResetConfirm = true
            } label: {
              valueRow(
                icon: "arrow.counterclockwise", tint: Theme.ink.opacity(0.6),
                title: "Run setup again", value: nil, chevron: true)
            }
            .buttonStyle(.plain)
          }

          Text("Cookery keeps your shelves on this phone. Scans and recipe searches go to Cookery's own server.")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.4))
            .frame(maxWidth: .infinity, alignment: .center)
            .multilineTextAlignment(.center)
            .padding(.top, 4)
        }
        .pantryPage()
      }
      .background(Theme.parchment.ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      .confirmationDialog(
        "Run setup again?", isPresented: $showResetConfirm, titleVisibility: .visible
      ) {
        Button("Clear diets and allergies", role: .destructive) { profile.reset() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Your pantry and meal plan are untouched.")
      }
    }
  }

  // MARK: - Rows

  private var peopleRow: some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: "person.2.fill")
      Text("People")
        .font(.body)
        .foregroundStyle(Theme.ink)
      Spacer(minLength: 12)
      Text("\(settings.householdSize)")
        .font(.body.weight(.semibold).monospacedDigit())
        .foregroundStyle(Theme.ink)
      Stepper("People", value: $settings.householdSize, in: 1...12)
        .labelsHidden()
    }
    .padding(.vertical, 10)
  }

  private var storeRow: some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: "storefront.fill")
      Text("Store")
        .font(.body)
        .foregroundStyle(Theme.ink)
      Spacer(minLength: 12)
      TextField("Any", text: $settings.groceryStore)
        .multilineTextAlignment(.trailing)
        .font(.body)
        .foregroundStyle(Theme.ink.opacity(0.7))
        .autocorrectionDisabled()
        .frame(maxWidth: 180)
    }
    .padding(.vertical, 12)
  }

  /// Icon, title, current value, chevron. The whole row is the tap target —
  /// `contentShape` rather than trusting the `HStack`'s content bounds, which
  /// leave the gaps between the icon, the title and the chevron dead.
  private func valueRow(
    icon: String, tint: Color = Theme.terracotta, title: String, value: String?,
    chevron: Bool
  ) -> some View {
    HStack(spacing: 12) {
      IconBadge(systemImage: icon, tint: tint)
      Text(title)
        .font(.body)
        .foregroundStyle(Theme.ink)
      Spacer(minLength: 12)
      if let value {
        Text(value)
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.5))
          .lineLimit(1)
      }
      if chevron {
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(Theme.ink.opacity(0.3))
      }
    }
    .padding(.vertical, 12)
    .contentShape(Rectangle())
  }

  private func group<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel(title)
      VStack(spacing: 0) { content() }
        .pantryCard(vertical: 4)
    }
  }

  // MARK: - Account

  /// Signed in: the name, the address, and a way out. Signed out: one
  /// button.
  ///
  /// The unconfirmed state gets its own line rather than a badge, because it
  /// is the reason rating and sharing are refused and a person who cannot
  /// see why will assume the feature is broken.
  @ViewBuilder
  private var accountRow: some View {
    if let user = account.account {
      VStack(spacing: 0) {
        HStack(spacing: 12) {
          IconBadge(systemImage: "person.crop.circle.fill", tint: Theme.sage)
          VStack(alignment: .leading, spacing: 2) {
            Text(user.displayName).font(.body).foregroundStyle(Theme.ink)
            Text(user.email).font(.caption).foregroundStyle(Theme.ink.opacity(0.5))
          }
          Spacer(minLength: 0)
          Button("Sign out") { showingSignOutConfirm = true }
            .font(.footnote)
            .tint(Theme.ink.opacity(0.55))
        }
        .padding(.vertical, 12)
        if !user.emailVerified {
          VerifyEmailCard().padding(.bottom, 12)
        }
      }
      .confirmationDialog(
        "Sign out of Cookery?", isPresented: $showingSignOutConfirm, titleVisibility: .visible
      ) {
        Button("Sign out", role: .destructive) { Task { await account.signOut() } }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Your pantry, list and plan stay on this phone. Your ratings and shared recipes stay on your account.")
      }
    } else {
      Button { showingSignIn = true } label: {
        valueRow(
          icon: "person.crop.circle.badge.plus", tint: Theme.sage, title: "Sign in",
          value: nil, chevron: true)
      }
      .buttonStyle(.plain)
      .sheet(isPresented: $showingSignIn) { SignInView() }
    }
  }

  private var planTierValue: String {
    guard account.isSignedIn else { return "Sign in" }
    guard let household = plan.household ?? account.households.first.map(placeholder) else {
      return "No household"
    }
    return household.planMode.title
  }

  /// The account endpoint reports a household without its members; the plan
  /// store loads the full one lazily. This is enough to name the tier on a
  /// settings row without waiting for that.
  private func placeholder(_ summary: AccountHousehold) -> Household {
    Household(
      id: summary.id, name: summary.name,
      planMode: PlanMode(rawValue: summary.planMode) ?? .flat,
      role: HouseholdRole(rawValue: summary.role) ?? .admin,
      inviteCode: nil, permission: nil, members: [])
  }

  // MARK: - Values

  private var sharingValue: String {
    guard share.isEnabled else { return "Off" }
    if let issue = share.state.issue ?? share.lastIssue { return issue.shortLabel }
    if let synced = share.lastSyncedAt {
      return synced.formatted(.relative(presentation: .numeric))
    }
    return "On"
  }

  private var dietsValue: String {
    // The union: the household-wide diets plus anyone's own.
    let diets = profile.activeDiets
    if diets.isEmpty { return "None" }
    if diets.count == 1 { return diets[0].title }
    return "\(diets.count) set"
  }

  private var peopleValue: String {
    let named = profile.members.filter {
      !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }.count
    return named == 0 ? "Add names" : "\(named) named"
  }

  private var allergiesValue: String {
    let allergens = profile.allAllergens
    if allergens.isEmpty { return "None" }
    if allergens.count == 1 { return allergens.first?.title ?? "1" }
    return "\(allergens.count) set"
  }
}

// MARK: - Pushed editors

/// The diet editor, on its own screen.
///
/// Off the main list because it is a grid of seven toggles, and because the one
/// sentence that genuinely needs saying — what a diet actually does to what you
/// are shown — belongs next to the control rather than three rows below it.
struct DietSettingsView: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        DietPicker(profile: profile)
        Text("Recipes that clash with a diet are flagged, not hidden. Allergies are the ones that remove a dish.")
          .font(.footnote)
          .foregroundStyle(Theme.ink.opacity(0.5))
          .padding(.horizontal, 4)
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Diets")
    .navigationBarTitleDisplayMode(.inline)
    // Settings hides the bar on the stack root and that visibility is
    // inherited; without this there is no title and no back chevron.
    .toolbar(.visible, for: .navigationBar)
  }
}

struct AllergySettingsView: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HouseholdAllergyEditor(profile: profile)
        // Says what each of the three surfaces really does, because they
        // differ: Recipes and the picker drop the dish outright, the grocery
        // list stops deriving its ingredients, but a dish already on the plan
        // is flagged rather than deleted — a planned dinner vanishing without
        // a word is its own kind of unsafe.
        Text(
          "A recipe containing anyone's allergen is kept out of Recipes and the grocery list. "
            + "A dish already on your plan is flagged in red rather than removed."
        )
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.5))
        .padding(.horizontal, 4)
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Allergies")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
  }
}

/// The per-person roster, for households of three or more: every seat gets
/// a name, their diets and their allergies.
struct HouseholdPeopleView: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HouseholdAllergyEditor(profile: profile, includeDiets: true)
        Text(
          "A person's diets flag clashing dishes; their allergies remove them everywhere. "
            + "Signed in, this list is saved to your Cookery account, so a new phone remembers everyone."
        )
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.5))
        .padding(.horizontal, 4)
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Your table")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    // One row per seat: the People stepper is the authority on how many.
    .onAppear { profile.ensureMemberCount(HouseholdSettings.shared.householdSize) }
  }
}

struct PlanningStyleSettingsView: View {
  @Bindable var profile: HouseholdProfile

  var body: some View {
    ScrollView {
      PlanningStylePicker(profile: profile)
        .pantryPage()
        .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Planning")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
  }
}
