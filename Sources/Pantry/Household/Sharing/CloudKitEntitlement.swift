import Foundation

/// Whether this build may talk to CloudKit at all.
///
/// This exists because of a trap, in both senses. `CKContainer(identifier:)`
/// does **not** return a container that fails politely when the process has no
/// `com.apple.developer.icloud-services` entitlement — it logs "Significant
/// issue at CKContainer.m" and then raises `EXC_BREAKPOINT`. The whole
/// `.entitlementMissing` state this file's neighbours are careful to model is
/// therefore unreachable by the obvious route: you cannot construct the
/// container to find out that you were not allowed to construct it.
///
/// It is not a theoretical case. Simulator builds are stripped of iCloud
/// entitlements outright — the generated `.xcent` is an empty dict, because no
/// provisioning profile grants them — so *every* simulator run, including the
/// one hosting the test bundle, is an unentitled process. So is any device
/// build made by a developer who has not registered
/// `iCloud.com.aptoswasthy.cookery` on their team. In all of those, a user who had
/// sharing switched on would crash on launch.
///
/// So the entitlement is checked before the container is built, by reading the
/// embedded provisioning profile — a plain file in our own bundle, no private
/// API. No profile means no grant, which is exactly right for the simulator.
enum CloudKitEntitlement {
  /// Cached: the answer is fixed for the life of the process, and the parse
  /// walks a file that can be a couple of hundred kilobytes.
  static let isPresent: Bool = resolve(container: CloudKitHouseholdTransport.containerIdentifier)

  /// Deliberately **fails closed**. An unparseable or unfamiliar profile
  /// reports "no entitlement", which costs a correctly-signed build the
  /// sharing feature and a sentence explaining why. Failing open costs it a
  /// crash on launch. Only one of those is recoverable by the person holding
  /// the phone.
  static func resolve(container identifier: String, bundle: Bundle = .main) -> Bool {
    guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
      let data = try? Data(contentsOf: url)
    else { return false }
    return resolve(container: identifier, profile: data)
  }

  /// Split out from the file read so the parse itself is testable without a
  /// signed bundle to point at.
  static func resolve(container identifier: String, profile data: Data) -> Bool {
    guard let entitlements = entitlements(inProfile: data) else { return false }

    // Two separate grants, and both are required. A profile can carry the
    // CloudKit service while listing a different set of containers — that
    // combination traps just the same, because the trap is about *this*
    // identifier not being in the process's entitlements.
    guard grantsCloudKit(entitlements["com.apple.developer.icloud-services"]) else {
      return false
    }
    let containers =
      entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] ?? []
    return containers.contains { grant in
      // Wildcard app IDs carry a trailing `*` ("iCloud.com.aptoswasthy.*"), which
      // does grant the concrete container beneath it.
      if grant.hasSuffix("*") { return identifier.hasPrefix(grant.dropLast()) }
      return grant == identifier
    }
  }

  /// Whether the services grant covers CloudKit, in either shape Apple writes.
  ///
  /// This is the bug that made sharing dead on real hardware, and it is worth
  /// being exact about. The check used to be `as? [String]`, which reads the
  /// shape a hand-written entitlements file has:
  ///
  ///     <key>com.apple.developer.icloud-services</key>
  ///     <array><string>CloudKit</string></array>
  ///
  /// An **Xcode-managed** development profile does not write that. It writes a
  /// bare wildcard string:
  ///
  ///     <key>com.apple.developer.icloud-services</key>
  ///     <string>*</string>
  ///
  /// which is what "iOS Team Provisioning Profile: com.aptoswasthy.cookery"
  /// on this team actually contains. The array cast returned nil, the grant
  /// read as empty, and `isPresent` was false on a correctly signed device
  /// build — so the sharing screen reported "not available in this build"
  /// forever and the switch could never be turned on. The container list is
  /// an array in the same profile, which is why only this half failed.
  ///
  /// Still fails closed: nil, a number, a dictionary and an unrelated string
  /// all report no grant. The wildcard is trusted because the OS treats it as
  /// one — it is Apple's own spelling of "every service on this app id" — and
  /// the container check below is the second gate either way.
  static func grantsCloudKit(_ value: Any?) -> Bool {
    func names(_ name: String) -> Bool {
      name == "*" || name == "CloudKit" || name == "CloudKit-Anonymous"
    }
    if let list = value as? [String] { return list.contains(where: names) }
    if let single = value as? String { return names(single) }
    return false
  }

  /// A `.mobileprovision` is a CMS blob with an XML plist buried in it. Rather
  /// than decode PKCS#7, find the plist by its own delimiters — which is what
  /// makes this safe to do with nothing but Foundation. The signature is not
  /// verified because it is not being trusted for anything: the OS is the one
  /// enforcing entitlements, and this is only asking what it will permit so we
  /// can avoid asking for something it will kill us over.
  private static func entitlements(inProfile data: Data) -> [String: Any]? {
    guard let open = data.range(of: Data("<?xml".utf8)),
      let close = data.range(of: Data("</plist>".utf8), in: open.upperBound..<data.endIndex)
    else { return nil }
    let plistData = data[open.lowerBound..<close.upperBound]
    guard
      let plist = try? PropertyListSerialization.propertyList(
        from: plistData, options: [], format: nil) as? [String: Any]
    else { return nil }
    return plist["Entitlements"] as? [String: Any]
  }
}

/// The transport an unentitled build gets instead of a `CloudKitHouseholdTransport`.
///
/// Every call reports `.entitlementMissing`, which the sharing screen already
/// knows how to render as a sentence. The point is that the store's normal
/// lifecycle runs unchanged — it starts, reads a state, sits in it — rather
/// than the app special-casing its way around a missing feature.
struct UnentitledHouseholdTransport: HouseholdTransport {
  private var error: HouseholdTransportError { HouseholdTransportError(issue: .entitlementMissing) }

  func state() async -> HouseholdTransportState { .unavailable(.entitlementMissing) }
  func push(_ snapshot: HouseholdSnapshot) async throws -> HouseholdSnapshot { throw error }
  func pull() async throws -> HouseholdSnapshot { throw error }
  func participants() async throws -> [HouseholdParticipant] { throw error }
  func makeShare() async throws -> HouseholdShareTicket { throw error }
  func join(_ ticket: HouseholdShareTicket) async throws { throw error }
  func leave() async throws { throw error }
  /// Finishes immediately: there is nothing to wait for, and a stream that
  /// never ends would keep the store's observation task alive forever.
  func remoteChanges() -> AsyncStream<HouseholdSnapshot> {
    AsyncStream { $0.finish() }
  }
}
