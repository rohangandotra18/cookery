import CloudKit
import SwiftUI
import UIKit

/// Settings screen for household sharing.
///
/// The privacy card is not decoration. Cookery's standing claim is that its
/// rows stay on the user's devices, and this screen is the one place that
/// claim gets qualified — so it names exactly what leaves the phone and
/// exactly what does not, in the same words the code enforces
/// (`HouseholdSnapshot` carries the grocery list, the plan, the pantry, and
/// one name — and pointedly not allergies, which `HouseholdRosterEntry` is
/// stripped down to exclude).
struct HouseholdShareView: View {
  @State private var store = HouseholdShareStore.shared
  @State private var profile = HouseholdProfile.shared
  @State private var sharing: SharePresentation?
  @State private var joinLink = ""
  @State private var busy = false
  @State private var meID: UUID?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        PageHeader("Household", subtitle: subtitle)
        switchCard
        if store.isEnabled {
          statusCard
          identityCard
          peopleCard
          joinCard
        }
        sharingScopeCard
      }
      .pantryPage()
    }
    .background(Theme.parchment.ignoresSafeArea())
    .navigationTitle("Household")
    .navigationBarTitleDisplayMode(.inline)
    // SettingsView hides the bar on the stack root, and that visibility
    // persists onto pushed screens — without this there is no title and no
    // back chevron. Same line every sibling pushed from a bar-hidden root
    // carries; see `UtensilSettingsView`.
    .toolbar(.visible, for: .navigationBar)
    .task {
      meID = HouseholdIdentity.currentMemberID
      await store.refreshStatus()
    }
    .sheet(item: $sharing) { presentation in
      CloudSharingSheet(share: presentation.share, container: presentation.container) {
        Task { await store.refreshStatus() }
      }
      .ignoresSafeArea()
    }
  }

  private var subtitle: String {
    guard CloudKitEntitlement.isPresent else {
      return "Not available in this build."
    }
    guard store.isEnabled else {
      return "Share the shopping list and the week's meals with the people you cook for."
    }
    if let synced = store.lastSyncedAt {
      return "Last synced \(synced.formatted(.relative(presentation: .named)))."
    }
    return "Setting up…"
  }

  // MARK: - Switch

  private var switchCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Toggle(isOn: sharingBinding) {
        Text("Share with my household")
          .font(.body.weight(.semibold))
          .foregroundStyle(Theme.ink)
      }
      .tint(Theme.sage)
      // Disabled rather than left live: without the entitlement the switch
      // flipped on, every call failed, and it flipped itself back — which
      // reads as a bug in the switch rather than a build that cannot do it.
      .disabled(!CloudKitEntitlement.isPresent)
      .opacity(CloudKitEntitlement.isPresent ? 1 : 0.5)
      if !CloudKitEntitlement.isPresent {
        Text(HouseholdSyncIssue.entitlementMissing.message)
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .pantryCard()
  }

  private var sharingBinding: Binding<Bool> {
    Binding(get: { store.isEnabled }, set: { store.isEnabled = $0 })
  }

  // MARK: - Status

  @ViewBuilder
  private var statusCard: some View {
    if let issue = store.state.issue ?? store.lastIssue {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
          IconBadge(
            systemImage: issue.isTransient ? "wifi.exclamationmark" : "icloud.slash",
            tint: issue.isTransient ? Theme.terracotta : Theme.ink.opacity(0.5))
          Text(issue.title)
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
        }
        Text(issue.message)
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
          .fixedSize(horizontal: false, vertical: true)
        if issue.isTransient {
          Button("Try again") { Task { await store.sync() } }
            .buttonStyle(.pantryPill)
            .padding(.top, 2)
            .disabled(store.isSyncing)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .pantryCard()
    } else {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
          IconBadge(systemImage: "checkmark.icloud", tint: Theme.sage)
          VStack(alignment: .leading, spacing: 2) {
            Text(store.state.isSharing ? "Sharing is on" : "Ready to invite")
              .font(.body.weight(.semibold))
              .foregroundStyle(Theme.ink)
            Text(
              store.lastSyncedAt.map {
                "Last synced \($0.formatted(date: .omitted, time: .shortened))."
              } ?? "Not synced yet."
            )
            .font(.caption)
            .foregroundStyle(Theme.ink.opacity(0.55))
          }
          Spacer(minLength: 0)
          if store.isSyncing { ProgressView().tint(Theme.terracotta) }
        }
        Button {
          Task { await presentInvite() }
        } label: {
          Label(
            store.state.isSharing ? "Manage who's in this household" : "Invite someone",
            systemImage: "person.badge.plus")
        }
        .buttonStyle(PrimaryButtonStyle(tint: Theme.sage))
        .disabled(busy)
        .padding(.top, 4)
      }
      .pantryCard()
    }
  }

  // MARK: - Who this phone is

  /// Attribution needs a name to hang on a row, and the household profile is
  /// a list of people with no notion of which one is holding this phone.
  private var identityCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("This phone belongs to", color: Theme.sage)
      if profile.members.isEmpty {
        Text("Add the people in your household under Dietary needs, then come back to say which one is you.")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
          .fixedSize(horizontal: false, vertical: true)
          .pantryCard()
      } else {
        VStack(spacing: 0) {
          ForEach(Array(profile.members.enumerated()), id: \.element.id) { index, member in
            CardRow(isLast: index == profile.members.count - 1, showsChevron: false) {
              Button {
                meID = member.id
                HouseholdIdentity.currentMemberID = member.id
              } label: {
                HStack(spacing: 12) {
                  Image(systemName: meID == member.id ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(meID == member.id ? Theme.sage : Theme.ink.opacity(0.25))
                  Text(member.displayName)
                    .font(.body)
                    .foregroundStyle(Theme.ink)
                  Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          }
        }
        .pantryCard(vertical: 2)
        Text("Only this name is shared, so rows can say who added them.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
          .padding(.leading, 4)
      }
    }
  }

  // MARK: - People

  @ViewBuilder
  private var peopleCard: some View {
    if store.participants.isEmpty {
      EmptyView()
    } else {
      VStack(alignment: .leading, spacing: 8) {
        SectionLabel("In this household", color: Theme.sage)
        VStack(spacing: 0) {
          ForEach(Array(store.participants.enumerated()), id: \.element.id) { index, person in
            CardRow(isLast: index == store.participants.count - 1, showsChevron: false) {
              HStack(spacing: 12) {
                IconBadge(
                  systemImage: person.hasAccepted ? "person.fill" : "clock",
                  tint: person.hasAccepted ? Theme.sage : Theme.ink.opacity(0.4))
                VStack(alignment: .leading, spacing: 2) {
                  Text(person.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.ink)
                  Text(person.caption)
                    .font(.caption)
                    .foregroundStyle(Theme.ink.opacity(0.5))
                }
                Spacer(minLength: 0)
              }
            }
          }
        }
        .pantryCard(vertical: 2)

        Button(role: .destructive) {
          Task {
            busy = true
            await store.leave()
            busy = false
          }
        } label: {
          Text("Leave this household")
            .font(.subheadline.weight(.medium))
        }
        .disabled(busy)
        .padding(.leading, 4)
        Text("Leaving keeps everything already on this phone. Nothing is deleted.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.45))
          .padding(.leading, 4)
      }
    }
  }

  // MARK: - Joining

  /// Tapping an invitation in Messages is the normal way in; this is the
  /// fallback for a link that arrived somewhere the system handoff does not
  /// reach, like a note to yourself.
  private var joinCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Joining someone else's", color: Theme.sage)
      VStack(alignment: .leading, spacing: 10) {
        Text("Open the invitation they sent you and Cookery takes it from there. If you only have the link, paste it here.")
          .font(.subheadline)
          .foregroundStyle(Theme.ink.opacity(0.6))
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 10) {
          TextField("Invitation link", text: $joinLink)
            .textFieldStyle(.pantry)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
          Button("Join") {
            guard let url = URL(string: joinLink.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return }
            Task {
              busy = true
              await store.join(HouseholdShareTicket(url: url, householdID: "Household"))
              joinLink = ""
              busy = false
            }
          }
          .buttonStyle(.pantryPill)
          .disabled(busy || joinLink.trimmingCharacters(in: .whitespaces).isEmpty)
        }
      }
      .pantryCard()
    }
  }

  // MARK: - What the share covers

  private var sharingScopeCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("What's shared", color: Theme.sage)
      VStack(alignment: .leading, spacing: 14) {
        bullets(
          tint: Theme.sage, symbol: "checkmark",
          title: "In the share",
          items: [
            "Your grocery list, including what's ticked off",
            "Your planned meals and how many they serve",
            "Everything in your pantry, including what's running low",
            "Snacks you've starred, so whoever shops knows to grab them",
            "Anything anyone asks for urgently, and who's said they'll get it",
            "The name you picked above, so rows can say who added them",
          ])
        bullets(
          tint: Theme.ink.opacity(0.45), symbol: "xmark",
          title: "Not in the share",
          items: [
            "Allergies and diets — never shared with the household. Signed in, they back up privately to your own Cookery account.",
            "Your grocery store, household size and other settings",
          ])
        Text("The share lives in your own iCloud account and opens for the people you invite.")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.5))
          .fixedSize(horizontal: false, vertical: true)
      }
      .pantryCard()
    }
  }

  private func bullets(tint: Color, symbol: String, title: String, items: [String]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Theme.ink)
      ForEach(items, id: \.self) { item in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Image(systemName: symbol)
            .font(.caption2.weight(.bold))
            .foregroundStyle(tint)
            .frame(width: 14)
          Text(item)
            .font(.subheadline)
            .foregroundStyle(Theme.ink.opacity(0.7))
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  // MARK: - Actions

  private func presentInvite() async {
    busy = true
    defer { busy = false }
    // Creating the share is what makes a `CKShare` exist to hand to the
    // system sheet; if it already exists this is a no-op fetch.
    _ = try? await store.invite()
    guard let handle = await store.cloudShare() else { return }
    sharing = SharePresentation(share: handle.share, container: handle.container)
  }
}

/// `CKShare` is not `Identifiable`, and `.sheet(item:)` wants an identity that
/// changes when the share does.
private struct SharePresentation: Identifiable {
  let share: CKShare
  let container: CKContainer
  var id: String { share.recordID.recordName + (share.url?.absoluteString ?? "") }
}

/// The system invitation sheet. Deliberately the system one: it handles
/// Messages/Mail hand-off, permissions, revocation and "stop sharing" in a way
/// nobody should reimplement, and it is the only path that produces an
/// invitation another phone will accept.
private struct CloudSharingSheet: UIViewControllerRepresentable {
  let share: CKShare
  let container: CKContainer
  var onEnd: () -> Void

  func makeUIViewController(context: Context) -> UICloudSharingController {
    let controller = UICloudSharingController(share: share, container: container)
    controller.delegate = context.coordinator
    // A shopping list only two people can edit is not a shopping list.
    controller.availablePermissions = [.allowPrivate, .allowReadWrite]
    return controller
  }

  func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}

  func makeCoordinator() -> Coordinator { Coordinator(onEnd: onEnd) }

  @MainActor
  final class Coordinator: NSObject, UICloudSharingControllerDelegate {
    private let onEnd: () -> Void

    init(onEnd: @escaping () -> Void) {
      self.onEnd = onEnd
    }

    func itemTitle(for csc: UICloudSharingController) -> String? { "Our Cookery list" }

    func cloudSharingController(
      _ csc: UICloudSharingController, failedToSaveShareWithError error: Error
    ) {
      // The sheet shows its own alert; ours is to stop pretending the share
      // succeeded so the screen re-reads the real state.
      onEnd()
    }

    func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) { onEnd() }

    func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) { onEnd() }
  }
}

#Preview {
  NavigationStack {
    HouseholdShareView()
  }
}
