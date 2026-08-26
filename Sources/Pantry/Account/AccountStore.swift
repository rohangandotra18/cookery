import AuthenticationServices
import Foundation
import Security
import UIKit

/// A Cookery account, as the app sees it.
struct PantryAccount: Codable, Equatable, Sendable, Identifiable {
  var id: String
  var email: String
  var emailVerified: Bool
  var name: String
  var avatarUrl: String?
  var hasPassword: Bool
  var createdAt: Int

  var displayName: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? String(email.prefix(while: { $0 != "@" })) : trimmed
  }
}

/// A household this account belongs to, as the account endpoint reports it.
struct AccountHousehold: Codable, Equatable, Sendable, Identifiable {
  var id: String
  var name: String
  var planMode: String
  var role: String

  var isAdmin: Bool { role == "admin" }
}

/// Signing in, staying signed in, and signing out.
///
/// Four ways in, one account behind them: Sign in with Apple, Sign in with
/// Google, an email and password, and whichever of those a person adds
/// later. The server keys accounts on the email address and links the rest,
/// so tapping "Continue with Google" in June lands in the account somebody
/// made with a password in March — with their ratings, their households and
/// their shared recipes still attached.
///
/// Every account confirms its address, whichever way it was made. An
/// unconfirmed account can browse and cook; it cannot rate a recipe, share
/// one in, or invite anybody, because those are the things other people
/// see and an address nobody can reach is not an identity.
@MainActor
@Observable
final class AccountStore: NSObject {
  static let shared = AccountStore()

  private(set) var account: PantryAccount?
  private(set) var households: [AccountHousehold] = []
  private(set) var isWorking = false
  /// The last failure, for the sign-in screen to show. Cleared on any new attempt.
  private(set) var errorMessage: String?
  /// Set when the server has just sent a confirmation mail, so the UI can say so.
  private(set) var verificationSent = false

  /// Which sign-in buttons this deployment can actually honour. Google needs
  /// a client id configured on the Worker; showing a button that always
  /// fails is worse than not showing it.
  private(set) var providers = Providers(apple: true, google: false, password: true)

  struct Providers: Codable, Equatable, Sendable {
    var apple: Bool
    var google: Bool
    var password: Bool
  }

  var isSignedIn: Bool { account != nil }
  var needsVerification: Bool { account?.emailVerified == false }

  /// Called after any successful sign-in or sign-up, once the account is
  /// set. `ProfileSync` hangs its first pull/push off this; a closure
  /// rather than an import so this type stays testable on its own.
  var onSignedIn: (() -> Void)?

  /// The session token, in the keychain rather than `UserDefaults`.
  ///
  /// `UserDefaults` is readable from a device backup and from any process
  /// with the container; a bearer token that grants the account belongs
  /// behind the keychain's access control. `ThisDeviceOnly` because a
  /// restored backup on a second phone should re-authenticate, not inherit
  /// a live session.
  private var token: String? {
    didSet { Keychain.set(token, for: Self.tokenKey) }
  }
  private static let tokenKey = "cookery.session.token"

  private var appleContinuation: CheckedContinuation<ASAuthorizationAppleIDCredential, Error>?

  private override init() {
    super.init()
    token = Keychain.get(Self.tokenKey)
  }

  // MARK: - Session

  /// Called at launch. Refreshes the account behind whatever token is in the
  /// keychain, and quietly signs out if the server no longer honours it.
  func restore() async {
    await loadProviders()
    guard let token else { return }
    do {
      let me: MeResponse = try await PantryAPI.send("GET", "/auth/me", token: token, as: MeResponse.self)
      account = me.user
      households = me.households
    } catch PantryAPI.APIError.signedOut {
      // The token is dead. Clear it rather than leaving a signed-in-looking
      // UI that 401s on the first thing the user taps.
      signOutLocally()
    } catch {
      // Offline, or the server is having a moment. Keep the token: the app
      // works from its caches and the next launch will try again.
    }
  }

  private func loadProviders() async {
    if let config = try? await PantryAPI.send("GET", "/auth/config", as: Providers.self) {
      providers = config
    }
  }

  func signOut() async {
    if let token { _ = try? await PantryAPI.raw("POST", "/auth/logout", token: token) }
    signOutLocally()
  }

  private func signOutLocally() {
    token = nil
    account = nil
    households = []
  }

  /// The token, for the stores that make their own authenticated calls.
  /// `nil` reads as "signed out" at every call site, which is what makes the
  /// signed-out path explicit rather than a crash.
  var sessionToken: String? { token }

  // MARK: - Email and password

  func signUp(email: String, password: String, name: String) async {
    await perform {
      let body = SignUpBody(email: email, password: password, name: name)
      let response: AuthResponse = try await PantryAPI.send(
        "POST", "/auth/signup", body: body, as: AuthResponse.self)
      self.adopt(response)
      self.verificationSent = true
    }
  }

  func signIn(email: String, password: String) async {
    await perform {
      let response: AuthResponse = try await PantryAPI.send(
        "POST", "/auth/login", body: LoginBody(email: email, password: password),
        as: AuthResponse.self)
      self.adopt(response)
    }
  }

  func sendPasswordReset(email: String) async {
    await perform {
      _ = try await PantryAPI.raw("POST", "/auth/password/forgot", body: LoginBody(email: email, password: ""))
      self.verificationSent = true
    }
  }

  func setPassword(_ newPassword: String, current: String?) async {
    guard let token else { return }
    await perform {
      _ = try await PantryAPI.raw(
        "POST", "/auth/password/set",
        body: SetPasswordBody(password: newPassword, currentPassword: current), token: token)
      await self.refresh()
    }
  }

  // MARK: - Email confirmation

  func resendVerification() async {
    await perform {
      _ = try await PantryAPI.raw(
        "POST", "/auth/verify/resend",
        body: EmailBody(email: self.account?.email ?? ""), token: self.token)
      self.verificationSent = true
    }
  }

  /// Re-reads the account. The confirmation happens in a browser, so the app
  /// only learns about it by asking — on foreground, and when the user taps
  /// "I've confirmed it".
  func refresh() async {
    guard let token else { return }
    if let me = try? await PantryAPI.send("GET", "/auth/me", token: token, as: MeResponse.self) {
      account = me.user
      households = me.households
    }
  }

  // MARK: - Apple

  /// Sign in with Apple.
  ///
  /// The identity token goes to the Worker, which verifies it against
  /// Apple's public keys before it will make or find an account — the app
  /// asserting "this is user X" would be trivially forgeable.
  ///
  /// The full name arrives **only on the very first authorisation** for this
  /// app, ever, on this Apple account. It is forwarded on that one occasion
  /// and the server keeps it if the account has no name yet; there is no
  /// second chance to ask Apple for it.
  func signInWithApple() async {
    await perform {
      let credential = try await self.requestAppleCredential()
      guard let data = credential.identityToken,
            let identityToken = String(data: data, encoding: .utf8)
      else { throw PantryAPI.APIError.decoding("Apple returned no identity token") }
      let name = [credential.fullName?.givenName, credential.fullName?.familyName]
        .compactMap { $0 }.joined(separator: " ")
      let response: AuthResponse = try await PantryAPI.send(
        "POST", "/auth/apple",
        body: AppleBody(identityToken: identityToken, name: name.isEmpty ? nil : name),
        as: AuthResponse.self)
      self.adopt(response)
    }
  }

  private func requestAppleCredential() async throws -> ASAuthorizationAppleIDCredential {
    try await withCheckedThrowingContinuation { continuation in
      appleContinuation = continuation
      let request = ASAuthorizationAppleIDProvider().createRequest()
      request.requestedScopes = [.fullName, .email]
      let controller = ASAuthorizationController(authorizationRequests: [request])
      controller.delegate = self
      controller.presentationContextProvider = self
      controller.performRequests()
    }
  }

  // MARK: - Google

  /// Sign in with Google.
  ///
  /// Takes the ID token from whatever presented Google's sheet — the app
  /// does not embed Google's SDK, so `GoogleSignInBridge` is where a host
  /// app plugs one in. The server verifies the token against Google's
  /// public keys and its own configured client ids, so an unverified or
  /// wrong-audience token cannot make an account.
  func signInWithGoogle(idToken: String) async {
    await perform {
      let response: AuthResponse = try await PantryAPI.send(
        "POST", "/auth/google", body: GoogleBody(idToken: idToken), as: AuthResponse.self)
      self.adopt(response)
    }
  }

  // MARK: - Plumbing

  private func adopt(_ response: AuthResponse) {
    token = response.token
    account = response.user
    verificationSent = response.verification?.sent ?? false
    // A deployment with no mail provider returns the confirmation token in
    // the response instead of sending it anywhere. Spend it immediately:
    // the address is as confirmed as an emailed link would make it, and
    // without this nobody on such a deployment could ever verify.
    if let verifyToken = response.verification?.verifyToken, let token {
      Task {
        _ = try? await PantryAPI.raw(
          "POST", "/auth/verify", body: VerifyBody(token: verifyToken), token: token)
        await self.refresh()
      }
    } else {
      Task { await self.refresh() }
    }
    onSignedIn?()
  }

  /// One place for "clear the error, show the spinner, catch the failure".
  /// Without it every entry point above grows the same six lines and one of
  /// them eventually forgets to lower `isWorking` on the throwing path.
  private func perform(_ work: @escaping () async throws -> Void) async {
    errorMessage = nil
    verificationSent = false
    isWorking = true
    defer { isWorking = false }
    do {
      try await work()
    } catch let error as PantryAPI.APIError {
      errorMessage = error.errorDescription
    } catch let error as ASAuthorizationError where error.code == .canceled {
      // Tapping "Cancel" on Apple's sheet is not an error to report back.
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  // MARK: - Wire shapes

  private struct SignUpBody: Encodable { var email: String; var password: String; var name: String }
  private struct LoginBody: Encodable { var email: String; var password: String }
  private struct EmailBody: Encodable { var email: String }
  private struct SetPasswordBody: Encodable { var password: String; var currentPassword: String? }
  private struct AppleBody: Encodable { var identityToken: String; var name: String? }
  private struct GoogleBody: Encodable { var idToken: String }
  private struct VerifyBody: Encodable { var token: String }

  private struct Verification: Decodable {
    var sent: Bool
    /// Present only when the deployment has no mail provider ("log" mode).
    var verifyToken: String?
  }
  private struct AuthResponse: Decodable {
    var user: PantryAccount
    var token: String
    var verification: Verification?
  }
  private struct MeResponse: Decodable {
    var user: PantryAccount
    var households: [AccountHousehold]
  }
}

// MARK: - Apple's delegates

extension AccountStore: ASAuthorizationControllerDelegate {
  nonisolated func authorizationController(
    controller: ASAuthorizationController,
    didCompleteWithAuthorization authorization: ASAuthorization
  ) {
    Task { @MainActor in
      guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
        appleContinuation?.resume(throwing: PantryAPI.APIError.decoding("unexpected Apple credential"))
        appleContinuation = nil
        return
      }
      appleContinuation?.resume(returning: credential)
      appleContinuation = nil
    }
  }

  nonisolated func authorizationController(
    controller: ASAuthorizationController, didCompleteWithError error: Error
  ) {
    Task { @MainActor in
      appleContinuation?.resume(throwing: error)
      appleContinuation = nil
    }
  }
}

extension AccountStore: ASAuthorizationControllerPresentationContextProviding {
  nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
    MainActor.assumeIsolated {
      // The key window, or a fresh one. Returning a detached window is what
      // AuthenticationServices does with an anchor it cannot place, and it
      // is preferable to a crash on a device whose window has gone away
      // mid-flight.
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      return scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        ?? scenes.first?.windows.first
        ?? UIWindow()
    }
  }
}

// MARK: - Keychain

/// The smallest keychain wrapper that does the job.
///
/// One generic-password item per key, `WhenUnlockedThisDeviceOnly`, and a
/// delete-then-add write so an existing item is replaced rather than
/// producing `errSecDuplicateItem` on the second sign-in.
enum Keychain {
  private static let service = "com.aptoswasthy.cookery"

  static func set(_ value: String?, for key: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(query as CFDictionary)
    guard let value, let data = value.data(using: .utf8) else { return }
    var insert = query
    insert[kSecValueData as String] = data
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    SecItemAdd(insert as CFDictionary, nil)
  }

  static func get(_ key: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}
