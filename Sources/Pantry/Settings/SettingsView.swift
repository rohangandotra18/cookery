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
                icon: "hand.thumbsup.fill", tint: Theme.fig, title: "Your taste",
                value: account.isSignedIn ? nil : "Sign in", chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { PlanTierView() } label: {
              valueRow(
                icon: "checkmark.shield.fill", tint: Theme.denim, title: "Who can plan",
                value: planTierValue, chevron: true)
            }
            .buttonStyle(.plain)
          }

          group("Household") {
            // One row, not two. The head count and the roster are the same
            // fact — a household of five has five people in it — and splitting
            // them across a stepper here and a list two rows down let them
            // drift: stepping five back to two left five rows of allergies
            // still screening recipes, invisibly.
            NavigationLink { HouseholdPeopleView(profile: profile, settings: settings) } label: {
              valueRow(
                icon: "person.3.fill", tint: Theme.clay, title: "People",
                value: peopleValue, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { HouseholdShareView() } label: {
              valueRow(
                icon: "icloud.fill", tint: Theme.denim, title: "Sharing",
                value: sharingValue, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { StorePickerView(settings: settings) } label: {
              valueRow(
                icon: "storefront.fill", tint: Theme.juniper, title: "Store",
                value: settings.storeLabel.isEmpty ? "Any" : settings.storeLabel, chevron: true)
            }
            .buttonStyle(.plain)
          }

          group("Eating") {
            NavigationLink { DietSettingsView(profile: profile) } label: {
              valueRow(
                icon: "leaf.fill", tint: Theme.olive, title: "Diets",
                value: dietsValue, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { AllergySettingsView(profile: profile) } label: {
              valueRow(
                icon: "exclamationmark.triangle.fill", tint: Theme.amber,
                title: "Allergies", value: allergiesValue, chevron: true)
            }
            .buttonStyle(.plain)
          }

          group("Cooking") {
            NavigationLink { PlanningStyleSettingsView(profile: profile) } label: {
              valueRow(
                icon: profile.planningStyle.icon, tint: Theme.denim, title: "Planning",
                value: profile.planningStyle.title, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            NavigationLink { UtensilSettingsView() } label: {
              valueRow(
                icon: "frying.pan", tint: Theme.clay, title: "Your kitchen",
                value: nil, chevron: true)
            }
            .buttonStyle(.plain)
            Divider().overlay(Theme.rule)
            // The same setting as the one on the recipe screen, because it is
            // the same setting. It never hides the recipe's own amounts —
            // both are shown; this decides which is the big one, and in which
            // units.
            NavigationLink { MeasureSystemSettingsView() } label: {
              valueRow(
                icon: settings.measureSystem.icon, tint: Theme.juniper,
                title: "Measurements", value: settings.measureSystem.title, chevron: true)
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
    }
  }

  // MARK: - Rows

  /// Icon, title, current value, chevron. The whole row is the tap target —
  /// `contentShape` rather than trusting the `HStack`'s content bounds, which
  /// leave the gaps between the icon, the title and the chevron dead.
  private func valueRow(
    icon: String, tint: Color, title: String, value: String?,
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
          IconBadge(systemImage: "person.crop.circle.fill", tint: Theme.olive)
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
          icon: "person.crop.circle.badge.plus", tint: Theme.olive, title: "Sign in",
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

  /// The one row states both halves of what it now owns: how many people, and
  /// how far through naming them you are.
  private var peopleValue: String {
    let count = settings.householdSize
    let people = count == 1 ? "1 person" : "\(count) people"
    let named = profile.namedMembers.count
    if named == 0 { return people }
    if named >= count { return "\(people) · named" }
    return "\(people) · \(named) named"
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
  @Bindable var settings: HouseholdSettings

  /// Held while the confirmation is up: stepping the count down would delete
  /// these, and they are people somebody typed in rather than empty seats.
  @State private var pendingRemoval: [HouseholdMember] = []
  @State private var pendingCount: Int?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        countCard
        HouseholdAllergyEditor(profile: profile, includeDiets: true, tracksCount: true)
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
    .navigationTitle("People")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    // The count and the roster are one fact, so the screen that owns both
    // makes them agree on the way in. This only ever *adds* seats — an
    // existing install whose roster drifted above its count keeps everyone,
    // and the count moves up to match rather than people being deleted by a
    // screen the user only opened to look at.
    .onAppear { normalize() }
    .confirmationDialog(
      removalQuestion, isPresented: showingRemoval, titleVisibility: .visible
    ) {
      Button("Remove \(removalNames)", role: .destructive) { commitRemoval() }
      Button("Cancel", role: .cancel) { cancelRemoval() }
    } message: {
      Text("Their allergies and diets stop being applied to your recipes.")
    }
  }

  /// The head count, at the top of the screen that shows what it produces.
  private var countCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("How many")
      HouseholdSizeRow(count: countBinding, title: "People", boxed: false)
          .pantryCard()
    }
  }

  /// Writes through rather than binding straight at `householdSize`, which is
  /// what makes the question possible: a step down has to be answered before
  /// anything is deleted.
  private var countBinding: Binding<Int> {
    Binding(
      get: { pendingCount ?? settings.householdSize },
      set: { requested in
        let target = max(1, min(HouseholdProfile.maxMembers, requested))
        guard target < settings.householdSize else {
          settings.householdSize = target
          profile.setMemberCount(target)
          return
        }
        // Going down. Blank seats go without asking; real people do not.
        let doomed = profile.members.suffix(from: min(target, profile.members.count))
        let real = doomed.filter { !$0.isBlank }
        if real.isEmpty {
          settings.householdSize = target
          profile.setMemberCount(target)
        } else {
          pendingCount = target
          pendingRemoval = Array(real)
        }
      })
  }

  private var showingRemoval: Binding<Bool> {
    Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { cancelRemoval() } })
  }

  private var removalQuestion: String {
    pendingRemoval.count == 1 ? "Remove \(pendingRemoval[0].displayName)?" : "Remove \(pendingRemoval.count) people?"
  }

  private var removalNames: String {
    pendingRemoval.count == 1 ? pendingRemoval[0].displayName : "\(pendingRemoval.count) people"
  }

  private func commitRemoval() {
    guard let target = pendingCount else { return }
    settings.householdSize = target
    profile.setMemberCount(target)
    cancelRemoval()
  }

  private func cancelRemoval() {
    pendingRemoval = []
    pendingCount = nil
  }

  /// Grow-only reconciliation, run when the screen opens.
  private func normalize() {
    if profile.members.count > settings.householdSize {
      settings.householdSize = min(HouseholdProfile.maxMembers, profile.members.count)
    }
    if profile.members.count < settings.householdSize {
      profile.setMemberCount(settings.householdSize)
    }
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


/// The measurement setting, on its own screen.
///
/// Three radio rows rather than a toggle, because there are three answers and
/// one of them — leave the recipe alone — is not the absence of the other two.
struct MeasureSystemSettingsView: View {
  @Bindable private var settings = HouseholdSettings.shared

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        VStack(spacing: 0) {
          ForEach(Array(MeasureSystem.allCases.enumerated()), id: \.element) { index, system in
            Button {
              settings.measureSystem = system
            } label: {
              HStack(spacing: 12) {
                IconBadge(
                  systemImage: system.icon,
                  tint: settings.measureSystem == system ? Theme.juniper : Theme.ink.opacity(0.3))
                VStack(alignment: .leading, spacing: 2) {
                  Text(system.title)
                    .font(.body)
                    .foregroundStyle(Theme.ink)
                  Text(system.blurb)
                    .font(.caption)
                    .foregroundStyle(Theme.ink.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 12)
                Image(systemName: settings.measureSystem == system ? "checkmark.circle.fill" : "circle")
                  .font(.title3)
                  .foregroundStyle(
                    settings.measureSystem == system ? Theme.juniper : Theme.ink.opacity(0.25))
              }
              .padding(.vertical, 12)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if index < MeasureSystem.allCases.count - 1 {
              Divider().overlay(Theme.rule)
            }
          }
        }
        .pantryCard(vertical: 4)

        Text(
          "This applies to every recipe: the ingredient list, the method, and the guided cook. "
            + "Both figures are always shown — the choice decides which one is the big one."
        )
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.5))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)

        // Said plainly rather than discovered in a kitchen. Oven temperatures,
        // tin sizes and "a pinch" are left exactly as the recipe wrote them:
        // nothing here parses a temperature, a 9-inch tin converts to 22.86 cm
        // which is not a tin anybody sells, and "0.014 oz" is a worse pinch
        // than the word pinch.
        Text("Oven temperatures, tin sizes and vague amounts like \u{201C}a pinch\u{201D} are left as written.")
          .font(.footnote)
          .foregroundStyle(Theme.ink.opacity(0.4))
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 4)
      }
      .pantryPage()
      .padding(.top, 8)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Measurements")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
  }
}
