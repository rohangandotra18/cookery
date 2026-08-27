import AuthenticationServices
import SwiftUI

/// Sign in, sign up, and the "confirm your email" state that follows both.
///
/// Three ways in, presented in the order people reach for them: Apple and
/// Google as single taps, an email and password underneath for everyone
/// else. They land in the same account when the address matches, so the
/// choice here is a convenience rather than a fork.
struct SignInView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var account = AccountStore.shared
  @State private var mode: Mode = .signIn
  @State private var email = ""
  @State private var password = ""
  @State private var name = ""
  @FocusState private var focus: Field?

  /// Something for the caller to do once there is an account — dismiss a
  /// sheet, advance onboarding. Optional, because the settings screen
  /// presents this with nothing to advance to.
  var onSignedIn: (() -> Void)?

  private enum Mode { case signIn, signUp, forgotPassword }
  private enum Field { case email, password, name }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 22) {
          header
          if account.needsVerification {
            VerifyEmailCard()
          } else {
            providerButtons
            divider
            emailForm
            modeSwitch
          }
          if let message = account.errorMessage {
            Text(message)
              .font(.footnote)
              .foregroundStyle(Theme.amber)
              .frame(maxWidth: .infinity, alignment: .leading)
              .transition(.opacity)
          }
        }
        .padding(20)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle(account.isSignedIn ? "Your account" : "Sign in")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Not now") { dismiss() }
        }
      }
      .onChange(of: account.isSignedIn) { _, signedIn in
        // Stay put while the address is unconfirmed: the whole point of the
        // card above is that the person has something left to do.
        if signedIn && !account.needsVerification {
          onSignedIn?()
          dismiss()
        }
      }
      .onChange(of: account.needsVerification) { _, needs in
        // The other way out: the address confirms *while the card is up* —
        // the in-app auto-confirm on log-mode deployments, or a refresh
        // noticing the emailed link was opened. `isSignedIn` never changes
        // in that moment, so the observer above cannot see it.
        if account.isSignedIn && !needs {
          onSignedIn?()
          dismiss()
        }
      }
    }
  }

  private var header: some View {
    VStack(spacing: 8) {
      PantryMark()
        .frame(width: 64, height: 64)
      Text(mode == .signUp ? "Make a Cookery account" : "Welcome back")
        .font(.title2.weight(.semibold))
      Text(
        mode == .forgotPassword
          ? "We'll email you a link to set a new password."
          : "An account keeps your ratings, your shared recipes and your household in step across your devices."
      )
      .font(.footnote)
      .multilineTextAlignment(.center)
      .foregroundStyle(Theme.ink.opacity(0.6))
    }
    .padding(.bottom, 4)
  }

  // MARK: - Apple and Google

  @ViewBuilder private var providerButtons: some View {
    VStack(spacing: 10) {
      if account.providers.apple {
        SignInWithAppleButton(.continue) { request in
          request.requestedScopes = [.fullName, .email]
        } onCompletion: { _ in
          // The button's own completion is not used: the flow is driven by
          // `AccountStore`, which owns the controller, the continuation and
          // the call to the server. Two completion paths for one sign-in is
          // how you get two accounts.
        }
        .signInWithAppleButtonStyle(.black)
        .frame(height: 50)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .allowsHitTesting(false)
        .overlay {
          Button {
            Task { await account.signInWithApple() }
          } label: {
            Color.clear.contentShape(Rectangle())
          }
          .accessibilityLabel("Continue with Apple")
        }
      }

      if account.providers.google {
        Button {
          Task { await GoogleSignInBridge.shared.signIn() }
        } label: {
          HStack(spacing: 10) {
            Image(systemName: "g.circle.fill")
            Text("Continue with Google").fontWeight(.medium)
          }
          .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.bordered)
        .tint(Theme.ink)
      }
    }
    .disabled(account.isWorking)
  }

  private var divider: some View {
    HStack(spacing: 12) {
      Rectangle().fill(Theme.ink.opacity(0.12)).frame(height: 1)
      Text("or").font(.caption).foregroundStyle(Theme.ink.opacity(0.45))
      Rectangle().fill(Theme.ink.opacity(0.12)).frame(height: 1)
    }
  }

  // MARK: - Email and password

  private var emailForm: some View {
    VStack(spacing: 12) {
      if mode == .signUp {
        LabelledField(title: "Name", text: $name)
          .textContentType(.name)
          .focused($focus, equals: .name)
      }
      LabelledField(title: "Email", text: $email)
        .textContentType(.emailAddress)
        .keyboardType(.emailAddress)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .focused($focus, equals: .email)
      if mode != .forgotPassword {
        LabelledField(title: "Password", text: $password, secure: true)
          // `.newPassword` on sign-up is what makes the OS offer a strong
          // one and save it; `.password` on sign-in is what makes it fill.
          // Getting these the wrong way round silently disables both.
          .textContentType(mode == .signUp ? .newPassword : .password)
          .focused($focus, equals: .password)
      }

      Button(action: submit) {
        Group {
          if account.isWorking {
            ProgressView().tint(.white)
          } else {
            Text(primaryTitle).fontWeight(.semibold)
          }
        }
        .frame(maxWidth: .infinity, minHeight: 50)
      }
      .buttonStyle(.borderedProminent)
      .tint(Theme.olive)
      .disabled(!canSubmit || account.isWorking)

      if account.verificationSent && mode == .forgotPassword {
        Text("If that address has an account, a reset link is on its way.")
          .font(.footnote)
          .foregroundStyle(Theme.ink.opacity(0.6))
      }
    }
  }

  private var modeSwitch: some View {
    VStack(spacing: 6) {
      switch mode {
      case .signIn:
        Button("Make an account") { withAnimation { mode = .signUp } }
        Button("Forgot your password?") { withAnimation { mode = .forgotPassword } }
      case .signUp:
        Button("I already have an account") { withAnimation { mode = .signIn } }
      case .forgotPassword:
        Button("Back to signing in") { withAnimation { mode = .signIn } }
      }
    }
    .font(.footnote)
    .tint(Theme.olive)
  }

  private var primaryTitle: String {
    switch mode {
    case .signIn: "Sign in"
    case .signUp: "Create account"
    case .forgotPassword: "Send reset link"
    }
  }

  private var canSubmit: Bool {
    let hasEmail = email.contains("@") && email.contains(".")
    switch mode {
    case .forgotPassword: return hasEmail
    // Eight characters is the server's floor. Checking it here too means
    // the button is simply disabled rather than the person tapping it and
    // being told off.
    default: return hasEmail && password.count >= 8
    }
  }

  private func submit() {
    focus = nil
    Task {
      switch mode {
      case .signIn: await account.signIn(email: email, password: password)
      case .signUp: await account.signUp(email: email, password: password, name: name)
      case .forgotPassword: await account.sendPasswordReset(email: email)
      }
    }
  }
}

/// The state after any successful sign-up: an account that exists and an
/// address nobody has confirmed yet.
///
/// The confirmation happens in a browser, so the app cannot observe it. It
/// re-checks when it comes back to the foreground, and offers the button
/// for the case where the mail arrived on a laptop.
struct VerifyEmailCard: View {
  @State private var account = AccountStore.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        Image(systemName: "envelope.badge")
          .font(.title2)
          .foregroundStyle(Theme.olive)
        Text("Confirm your email").font(.headline)
      }
      Text("We sent a link to \(account.account?.email ?? "your address"). Open it to finish setting up your account.")
        .font(.footnote)
        .foregroundStyle(Theme.ink.opacity(0.7))
      Text("You can browse and cook now. Rating recipes, sharing them in and inviting people need a confirmed address.")
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.5))
      HStack(spacing: 10) {
        Button("I've confirmed it") { Task { await account.refresh() } }
          .buttonStyle(.borderedProminent)
          .tint(Theme.olive)
        Button("Send it again") { Task { await account.resendVerification() } }
          .buttonStyle(.bordered)
      }
      .font(.subheadline)
      if account.verificationSent {
        Text("Sent.").font(.caption).foregroundStyle(Theme.olive)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .onChange(of: scenePhase) { _, phase in
      // Coming back from the browser is the moment the confirmation is most
      // likely to have just happened.
      if phase == .active { Task { await account.refresh() } }
    }
  }
}

private struct LabelledField: View {
  let title: String
  @Binding var text: String
  var secure = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.caption.weight(.medium))
        .foregroundStyle(Theme.ink.opacity(0.55))
      Group {
        if secure {
          SecureField(title, text: $text)
        } else {
          TextField(title, text: $text)
        }
      }
      .textFieldStyle(.plain)
      .padding(12)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }
}

/// Where a Google sign-in SDK plugs in.
///
/// Cookery does not embed Google's SDK: it is a large dependency for one
/// button, and the Worker only needs the resulting ID token. A host app
/// that wants the button sets `handler` at launch to something that
/// presents Google's sheet and returns the `id_token`; until then the
/// server reports Google as unconfigured and the button is not shown.
@MainActor
final class GoogleSignInBridge {
  static let shared = GoogleSignInBridge()
  private init() {}

  /// Returns the Google ID token, or nil if the person cancelled.
  var handler: (() async throws -> String?)?

  func signIn() async {
    guard let handler else { return }
    guard let idToken = try? await handler(), !idToken.isEmpty else { return }
    await AccountStore.shared.signInWithGoogle(idToken: idToken)
  }
}
