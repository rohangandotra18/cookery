import SwiftUI

/// Choosing which planning tier a household runs on, and who is which role.
///
/// The choice is deliberately two options and not a permissions matrix. A
/// household is either "everyone plans" or "parents approve"; anything
/// finer is a settings screen nobody finishes reading.
struct PlanTierView: View {
  @State private var plan = HouseholdPlanStore.shared
  @State private var account = AccountStore.shared
  @State private var showingCode = false
  @State private var joinCode = ""
  @State private var newName = "Home"
  @State private var newMode: PlanMode = .flat

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        if let household = plan.household {
          modePicker(household)
          membersSection(household)
          if household.isAdmin { inviteSection(household) }
          if household.planMode == .managed { queueLink(household) }
        } else {
          createOrJoin
        }
        if let error = plan.lastError {
          Text(error).font(.footnote).foregroundStyle(Theme.terracotta)
        }
      }
      .padding(20)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Planning")
    .navigationBarTitleDisplayMode(.inline)
    .task {
      if plan.household == nil, let first = account.households.first {
        await plan.load(first.id)
      }
    }
  }

  // MARK: - The two tiers

  private func modePicker(_ household: Household) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("How planning works")
      ForEach(PlanMode.allCases, id: \.self) { mode in
        Button {
          guard household.isAdmin, mode != household.planMode else { return }
          Task { await plan.setPlanMode(mode) }
        } label: {
          HStack(alignment: .top, spacing: 12) {
            Image(systemName: mode.icon)
              .font(.title3)
              .foregroundStyle(mode == household.planMode ? Theme.sage : Theme.ink.opacity(0.35))
              .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
              Text(mode.title).font(.subheadline.weight(.medium))
              Text(mode.explanation)
                .font(.caption)
                .foregroundStyle(Theme.ink.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if mode == household.planMode {
              Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.sage)
            }
          }
          .padding(14)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Theme.cream, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .stroke(mode == household.planMode ? Theme.sage : Theme.rule, lineWidth: 1))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!household.isAdmin)
      }
      if !household.isAdmin {
        Text("Only an admin can change this.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
      }
      if household.planMode == .managed {
        Text("Switching back to \"Everyone plans\" declines any suggestions still waiting.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
      }
    }
  }

  // MARK: - Members

  private func membersSection(_ household: Household) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("Who's in \(household.name.isEmpty ? "the household" : household.name)")
      ForEach(household.members) { member in
        HStack(spacing: 12) {
          Circle()
            .fill(Theme.sage.opacity(0.18))
            .overlay(Text(initials(member.name)).font(.caption.weight(.semibold)).foregroundStyle(Theme.sage))
            .frame(width: 34, height: 34)
          VStack(alignment: .leading, spacing: 1) {
            Text(member.name).font(.subheadline)
            Text(member.role.title(in: household.planMode))
              .font(.caption)
              .foregroundStyle(Theme.ink.opacity(0.5))
          }
          Spacer()
          if household.isAdmin && household.planMode == .managed {
            // The role picker only appears in a managed household, because
            // in a flat one it changes nothing about the plan and offering
            // it implies otherwise.
            Picker("", selection: roleBinding(member)) {
              ForEach(HouseholdRole.allCases, id: \.self) { role in
                Text(role.title(in: household.planMode)).tag(role)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(Theme.ink.opacity(0.6))
          }
        }
        .padding(.vertical, 4)
      }
    }
  }

  private func roleBinding(_ member: HouseholdMemberRow) -> Binding<HouseholdRole> {
    Binding(
      get: { member.role },
      set: { role in
        guard role != member.role else { return }
        Task { await plan.setRole(role, for: member.userId) }
      })
  }

  private func initials(_ name: String) -> String {
    let parts = name.split(separator: " ").prefix(2)
    let letters = parts.compactMap(\.first)
    return letters.isEmpty ? "?" : String(letters).uppercased()
  }

  // MARK: - Invite

  private func inviteSection(_ household: Household) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("Invite someone")
      HStack(spacing: 12) {
        Text(showingCode ? (household.inviteCode ?? "······") : "······")
          .font(.system(.title3, design: .monospaced).weight(.semibold))
          .tracking(4)
          .foregroundStyle(Theme.ink)
        Spacer()
        Button(showingCode ? "Hide" : "Show") { showingCode.toggle() }
          .font(.footnote)
        Button("New code") { Task { _ = await plan.newInviteCode() } }
          .font(.footnote)
      }
      .padding(14)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      Text(household.planMode == .managed
        ? "Whoever joins with this code starts as a child. You can make them a parent afterwards."
        : "Whoever joins with this code gets the same privileges as you.")
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.5))
    }
  }

  private func queueLink(_ household: Household) -> some View {
    NavigationLink {
      ProposalQueueView()
    } label: {
      HStack {
        Image(systemName: "tray.full")
        Text("Suggestions waiting")
        Spacer()
        if !plan.pending.isEmpty {
          Text("\(plan.pending.count)")
            .font(.caption.weight(.bold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.terracotta, in: Capsule())
            .foregroundStyle(.white)
        }
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.ink.opacity(0.3))
      }
      .padding(14)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
  }

  // MARK: - No household yet

  private var createOrJoin: some View {
    VStack(alignment: .leading, spacing: 18) {
      VStack(alignment: .leading, spacing: 10) {
        SectionLabel("Start a household")
        TextField("Name", text: $newName)
          .padding(12)
          .background(Theme.cream, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        Picker("How planning works", selection: $newMode) {
          ForEach(PlanMode.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        Text(newMode.explanation).font(.caption).foregroundStyle(Theme.ink.opacity(0.55))
        Button("Create") { Task { await plan.createHousehold(name: newName, mode: newMode) } }
          .buttonStyle(.borderedProminent)
          .tint(Theme.sage)
          .disabled(!account.isSignedIn || plan.isLoading)
      }
      Divider()
      VStack(alignment: .leading, spacing: 10) {
        SectionLabel("Or join one")
        HStack {
          TextField("Invite code", text: $joinCode)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .font(.system(.body, design: .monospaced))
          Button("Join") { Task { await plan.join(code: joinCode) } }
            .disabled(joinCode.count < 4)
        }
        .padding(12)
        .background(Theme.cream, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      }
      if !account.isSignedIn {
        Text("Sign in first — a household is people, and people need accounts.")
          .font(.caption)
          .foregroundStyle(Theme.terracotta)
      }
    }
  }
}

/// The admin's queue: what the reviewers have asked for.
struct ProposalQueueView: View {
  @State private var plan = HouseholdPlanStore.shared
  @State private var filter: Filter = .pending

  private enum Filter: String, CaseIterable {
    case pending, decided

    var title: String { self == .pending ? "Waiting" : "Decided" }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Picker("", selection: $filter) {
          ForEach(Filter.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)

        let rows = filter == .pending
          ? plan.allProposals.filter(\.isPending)
          : plan.allProposals.filter { !$0.isPending }

        if rows.isEmpty {
          Text(filter == .pending ? "Nothing waiting." : "Nothing decided yet.")
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.45))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 40)
        }

        ForEach(rows) { proposal in
          proposalCard(proposal)
        }
      }
      .padding(20)
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Suggestions")
    .navigationBarTitleDisplayMode(.inline)
    .task { await plan.loadAllProposals() }
    .refreshable { await plan.loadAllProposals() }
  }

  private func proposalCard(_ proposal: PlanProposal) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        ProductThumbnail(url: proposal.thumbUrl)
        VStack(alignment: .leading, spacing: 2) {
          Text(proposal.isRemoval ? "Take off the plan: \(proposal.title)" : proposal.title)
            .font(.subheadline.weight(.medium))
            .lineLimit(2)
          Text("\(proposal.proposedBy.name) · \(readableDay(proposal.day)) \(proposal.slot)")
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.5))
        }
        Spacer()
      }
      if !proposal.note.isEmpty {
        Text("“\(proposal.note)”")
          .font(.footnote)
          .italic()
          .foregroundStyle(Theme.ink.opacity(0.65))
      }
      if proposal.isPending {
        HStack(spacing: 10) {
          Button("Yes") { Task { await plan.decide(proposal.id, approve: true) } }
            .buttonStyle(.borderedProminent)
            .tint(Theme.sage)
          Button("No") { Task { await plan.decide(proposal.id, approve: false) } }
            .buttonStyle(.bordered)
            .tint(Theme.terracotta)
        }
        .font(.subheadline)
      } else {
        HStack(spacing: 6) {
          Image(systemName: proposal.status == "approved" ? "checkmark.circle.fill" : "xmark.circle.fill")
            .foregroundStyle(proposal.status == "approved" ? Theme.sage : Theme.terracotta)
          Text(proposal.status == "approved" ? "Approved" : "Declined")
          if !proposal.decisionNote.isEmpty {
            Text("· \(proposal.decisionNote)").foregroundStyle(Theme.ink.opacity(0.5))
          }
        }
        .font(.caption)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  // Static: `DateFormatter.init` is expensive, and this used to build two
  // of them per rendered row.
  private static let dayParser: DateFormatter = {
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.calendar = Calendar(identifier: .gregorian)
    parser.dateFormat = "yyyy-MM-dd"
    return parser
  }()

  private static let dayDisplay: DateFormatter = {
    let display = DateFormatter()
    display.dateFormat = "EEE d MMM"
    return display
  }()

  private func readableDay(_ day: String) -> String {
    guard let date = Self.dayParser.date(from: day) else { return day }
    return Self.dayDisplay.string(from: date)
  }
}
