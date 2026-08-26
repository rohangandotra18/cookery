import SwiftUI
import UniformTypeIdentifiers

/// How much of an imported recipe the cook should check before shopping.
///
/// The three cases are three different things having happened, and saying
/// which is the honest alternative to pretending every import is perfect.
/// A blog that publishes schema.org markup hands over its own ingredient
/// list and there is nothing to get wrong. A reel hands over a caption, and
/// what comes back is a model's reading of it — usually right, sometimes
/// missing the pinch of salt nobody wrote down.
enum ImportQuality: String, Sendable {
  /// Read out of the publisher's own recipe markup.
  case exact
  /// Read out of the post's own words, and it read cleanly.
  case good
  /// Pieced together from a caption. Worth a look before you shop.
  case rough

  static func named(_ raw: String?) -> ImportQuality? {
    guard let raw, !raw.isEmpty else { return nil }
    return ImportQuality(rawValue: raw)
  }

  var title: String {
    switch self {
    case .exact: "Read from the recipe itself"
    case .good: "Read from the post"
    case .rough: "Best effort — check it"
    }
  }

  var icon: String {
    switch self {
    case .exact: "checkmark.seal.fill"
    case .good: "checkmark.circle.fill"
    case .rough: "exclamationmark.triangle.fill"
    }
  }

  var tint: Color {
    switch self {
    case .exact, .good: Theme.sage
    case .rough: Theme.terracotta
    }
  }
}

/// A recipe somebody shared in, and how it went.
struct RecipeImport: Codable, Identifiable, Hashable, Sendable {
  var url: String
  var platform: String
  var status: String
  var error: String
  var recipeId: String?
  var name: String
  var thumbUrl: String?
  /// Which reader produced it — "json-ld", "wprm", "model:llama-3.3-70b…".
  var method: String?
  var quality: String?
  var confidence: Double?
  var createdAt: Int

  var id: String { url }

  var readQuality: ImportQuality? { ImportQuality.named(quality) }

  var platformTitle: String {
    switch platform {
    case "instagram": "Instagram"
    case "tiktok": "TikTok"
    case "youtube": "YouTube"
    case "pinterest": "Pinterest"
    case "facebook": "Facebook"
    case "reddit": "Reddit"
    case "threads": "Threads"
    default: URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "Link"
    }
  }

  var platformIcon: String {
    switch platform {
    case "instagram", "tiktok", "threads": "play.rectangle"
    case "youtube": "play.rectangle.fill"
    case "pinterest": "pin"
    default: "link"
    }
  }
}

/// Sharing a recipe in from a link.
///
/// Paste a URL from Instagram, TikTok, YouTube, Pinterest or any food blog
/// and it becomes a real recipe in the database — with ingredients, a
/// method and the same category facets as everything else, so it browses,
/// filters and gets rated alongside the corpus rather than sitting in a
/// separate pile of links.
///
/// The extraction happens on the server, because that is where the page can
/// be fetched and where the model that reads a caption lives.
@MainActor
@Observable
final class RecipeSharing {
  static let shared = RecipeSharing()
  private init() {}

  private(set) var isImporting = false
  private(set) var history: [RecipeImport] = []
  private(set) var lastError: String?

  private struct ImportBody: Encodable {
    var url: String
    var visibility: String
    var householdId: String?
  }
  private struct VisibilityBody: Encodable {
    var recipeId: String
    var visibility: String
  }
  struct ImportResult: Decodable {
    var recipeId: String
    var name: String
    var ingredientCount: Int?
    var minutes: Int?
    var platform: String
    var method: String?
    /// How much of this the cook should check — see `ImportQuality`.
    var quality: String?
    var confidence: Double?
    /// A sentence to show when the read was not exact. Nil when it was.
    var warning: String?
    /// True when this exact link had already been shared in by somebody.
    var reused: Bool?

    var readQuality: ImportQuality? { ImportQuality.named(quality) }
  }
  private struct HistoryResponse: Decodable { var imports: [RecipeImport] }

  /// Who should be able to see it.
  enum Visibility: String, CaseIterable, Sendable {
    case publicly = "public"
    case household
    case privately = "private"

    var title: String {
      switch self {
      case .publicly: "Everyone"
      case .household: "My household"
      case .privately: "Just me"
      }
    }

    var explanation: String {
      switch self {
      case .publicly: "Anyone using Cookery can find and rate it."
      case .household: "Only people in your household see it."
      case .privately: "Only you see it."
      }
    }
  }

  func importRecipe(from url: String, visibility: Visibility, householdId: String?) async throws -> ImportResult {
    guard let token = AccountStore.shared.sessionToken else { throw PantryAPI.APIError.signedOut }
    isImporting = true
    lastError = nil
    defer { isImporting = false }
    do {
      let result: ImportResult = try await PantryAPI.send(
        "POST", "/v2/recipes/import",
        body: ImportBody(url: url, visibility: visibility.rawValue, householdId: householdId),
        token: token, as: ImportResult.self)
      RecipeCatalog.shared.invalidate()
      await loadHistory(force: true)
      return result
    } catch {
      lastError = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      throw error
    }
  }

  /// Change who can see a recipe this account shared in.
  ///
  /// A link from the iOS share sheet imports the moment the sheet opens,
  /// with the default visibility, so the picker has to keep working after
  /// the import as well as before it. Best effort: the recipe is already
  /// saved either way, and a failure here is not worth an error the person
  /// cannot act on.
  func setVisibility(recipeId: String, to visibility: Visibility) async {
    guard let token = AccountStore.shared.sessionToken else { return }
    _ = try? await PantryAPI.raw(
      "POST", "/v2/recipes/import/visibility",
      body: VisibilityBody(recipeId: recipeId, visibility: visibility.rawValue),
      token: token)
    RecipeCatalog.shared.invalidate()
  }

  func loadHistory(force: Bool = false) async {
    guard force || history.isEmpty, let token = AccountStore.shared.sessionToken else { return }
    if let response = try? await PantryAPI.send(
      "GET", "/v2/recipes/imports", token: token, as: HistoryResponse.self)
    {
      history = response.imports
    }
  }
}

struct ShareRecipeView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var sharing = RecipeSharing.shared
  @State private var account = AccountStore.shared
  @State private var link = ""
  @State private var visibility: RecipeSharing.Visibility = .publicly
  @State private var result: RecipeSharing.ImportResult?
  @State private var errorMessage: String?
  @State private var showingSignIn = false
  /// A link that arrived while signed out, waiting for an account.
  ///
  /// Sharing a link in is the first thing a lot of people do, and the
  /// server will not take one without a confirmed address. Losing the link
  /// at that moment — bouncing to a sign-in sheet and coming back to an
  /// empty field — is the worst version of that. It is held here instead
  /// and imported by itself the moment there is an account.
  @State private var pendingLink: String?
  /// The history row currently being retried, so only its own button spins.
  @State private var retryingURL: String?
  @State private var didAutoStart = false
  /// A visibility chosen while an import was still running.
  ///
  /// The picker is live and undimmed while the spinner is up, and during a
  /// share-sheet import that is the only thing on screen to touch. The
  /// request has already gone with the old value by then, so the choice is
  /// held here and applied the moment the recipe exists. Dropping it left
  /// the picker reading "Just me" over a public recipe, which is a privacy
  /// miss rather than a cosmetic one.
  @State private var pendingVisibility: RecipeSharing.Visibility?

  /// Prefilled when the app was opened from the iOS share sheet.
  var initialLink: String?
  /// Import as soon as the sheet appears, rather than waiting for a tap.
  ///
  /// True for a link that came from the share sheet: that tap already said
  /// "put this in Cookery", and asking for a second one on a screen with
  /// the link already filled in says nothing. Manual paste keeps the
  /// explicit button, because there the link is not chosen yet.
  var autoStart: Bool = false
  var onImported: ((String) -> Void)?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          intro
          linkField
          visibilityPicker
          importButton
          if let result { successCard(result) }
          if let errorMessage {
            Text(errorMessage)
              .font(.footnote)
              .foregroundStyle(Theme.terracotta)
          }
          if !sharing.history.isEmpty { historySection }
        }
        .padding(20)
      }
      .background(Theme.parchment.ignoresSafeArea())
      .navigationTitle("Share a recipe in")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
      }
      .task {
        if let initialLink, link.isEmpty { link = initialLink }
        // Before the history load, not after: the import is what the person
        // is waiting for and the history is furniture underneath it.
        if autoStart { await beginAutoImport() }
        await sharing.loadHistory()
      }
      .onChange(of: visibility) { _, chosen in
        // No recipe yet means the import is still in flight and went with
        // the old value; hold the choice for `applyPendingVisibility`.
        // Reused rows are somebody else's to set.
        guard let result else {
          pendingVisibility = chosen
          return
        }
        guard result.reused != true else { return }
        Task { await sharing.setVisibility(recipeId: result.recipeId, to: chosen) }
      }
      .sheet(isPresented: $showingSignIn) {
        SignInView {
          // Fires once there is an account *and* its address is confirmed,
          // which is exactly when an import can succeed.
          guard let held = pendingLink else { return }
          pendingLink = nil
          link = held
          startImport(url: held)
        }
      }
    }
  }

  private var intro: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        autoStart
          ? "Cookery is reading this link into your cookbook. It keeps the ingredients, the method and the timings."
          : "Paste a link to a recipe — a reel, a video, a blog post — and Cookery reads it into your cookbook."
      )
      .font(.subheadline)
      .foregroundStyle(Theme.ink.opacity(0.75))
      HStack(spacing: 14) {
        ForEach(["Instagram", "TikTok", "YouTube", "Any blog"], id: \.self) { name in
          Text(name)
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.cream, in: Capsule())
            .foregroundStyle(Theme.ink.opacity(0.6))
        }
      }
    }
  }

  private var linkField: some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel("Link")
      HStack(spacing: 8) {
        TextField("https://…", text: $link)
          .textContentType(.URL)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        PasteButton(payloadType: URL.self) { urls in
          // The paste button is the common path: the link is already on the
          // clipboard because they copied it in the other app.
          if let first = urls.first { Task { @MainActor in link = first.absoluteString } }
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.capsule)
      }
      .padding(12)
      .background(Theme.cream, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

  private var visibilityPicker: some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel("Who can see it")
      Picker("Who can see it", selection: $visibility) {
        ForEach(RecipeSharing.Visibility.allCases, id: \.self) { option in
          Text(option.title).tag(option)
        }
      }
      .pickerStyle(.segmented)
      Text(visibility.explanation)
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.5))
    }
  }

  private var importButton: some View {
    Button {
      guard signedInEnough else {
        pendingLink = trimmedLink
        showingSignIn = true
        return
      }
      startImport(url: trimmedLink)
    } label: {
      Group {
        if sharing.isImporting {
          HStack(spacing: 8) {
            ProgressView().tint(.white)
            Text("Reading the page…")
          }
        } else {
          Text(buttonTitle).fontWeight(.semibold)
        }
      }
      .frame(maxWidth: .infinity, minHeight: 50)
    }
    .buttonStyle(.borderedProminent)
    .tint(Theme.sage)
    .disabled(sharing.isImporting || !looksLikeLink)
  }

  private var buttonTitle: String {
    if errorMessage != nil { return "Try again" }
    return result == nil ? "Add to my cookbook" : "Add it again"
  }

  private var trimmedLink: String {
    link.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// An account with a confirmed address, which is what the server needs.
  private var signedInEnough: Bool {
    account.isSignedIn && !account.needsVerification
  }

  private var looksLikeLink: Bool {
    guard let url = URL(string: trimmedLink) else { return false }
    return url.scheme?.hasPrefix("http") == true && (url.host?.contains(".") ?? false)
  }

  private func successCard(_ result: RecipeSharing.ImportResult) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.sage)
        Text(result.reused == true ? "Already in the cookbook" : "Added").font(.headline)
      }
      Text(result.name).font(.subheadline.weight(.medium))
      if let count = result.ingredientCount {
        Text("\(count) ingredients\(result.minutes.map { ", about \($0) min" } ?? "")")
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.55))
      }
      if let quality = result.readQuality {
        Label(quality.title, systemImage: quality.icon)
          .font(.caption.weight(.medium))
          .foregroundStyle(quality.tint)
      }
      // Only ever set when the read was not exact, so it never nags about a
      // recipe that came out of the publisher's own markup.
      if let warning = result.warning, !warning.isEmpty {
        Text(warning)
          .font(.caption)
          .foregroundStyle(Theme.ink.opacity(0.6))
          .fixedSize(horizontal: false, vertical: true)
      }
      Button("Open it") {
        onImported?(result.recipeId)
        dismiss()
      }
      .buttonStyle(.bordered)
      .tint(Theme.sage)
      .font(.subheadline)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
  }

  private var historySection: some View {
    VStack(alignment: .leading, spacing: 10) {
      SectionLabel("Shared in before")
      ForEach(sharing.history.prefix(12)) { entry in
        HStack(spacing: 12) {
          Image(systemName: entry.platformIcon)
            .foregroundStyle(Theme.ink.opacity(0.4))
            .frame(width: 22)
          VStack(alignment: .leading, spacing: 2) {
            Text(entry.name.isEmpty ? entry.url : entry.name)
              .font(.subheadline)
              .lineLimit(1)
            historyDetail(entry)
          }
          Spacer()
          if entry.status == "failed" {
            // Retried in place. A link that failed once — the page was slow,
            // the model was busy — usually works on the second go, and
            // making the person find the URL again to try it is asking them
            // to do the work the history is there to save.
            Button {
              retry(entry)
            } label: {
              if retryingURL == entry.url {
                ProgressView()
              } else {
                Text("Retry")
              }
            }
            .font(.caption)
            .buttonStyle(.bordered)
            .disabled(sharing.isImporting)
          } else if let recipeId = entry.recipeId {
            Button("Open") {
              onImported?(recipeId)
              dismiss()
            }
            .font(.caption)
            .buttonStyle(.bordered)
          }
        }
        .padding(.vertical, 6)
        Divider().opacity(0.4)
      }
    }
  }

  @ViewBuilder
  private func historyDetail(_ entry: RecipeImport) -> some View {
    if entry.status == "failed" {
      Text(entry.error.isEmpty ? "That link could not be read." : entry.error)
        .font(.caption)
        .foregroundStyle(Theme.terracotta)
        .lineLimit(1)
    } else if let quality = entry.readQuality {
      HStack(spacing: 5) {
        Image(systemName: quality.icon).font(.caption2)
        Text("\(entry.platformTitle) · \(quality.title)")
      }
      .font(.caption)
      .foregroundStyle(quality == .rough ? Theme.terracotta : Theme.ink.opacity(0.45))
      .lineLimit(1)
    } else {
      Text(entry.platformTitle)
        .font(.caption)
        .foregroundStyle(Theme.ink.opacity(0.45))
        .lineLimit(1)
    }
  }

  /// The share sheet's path: one tap in the other app, and that is all.
  private func beginAutoImport() async {
    guard !didAutoStart, looksLikeLink else { return }
    didAutoStart = true
    guard signedInEnough else {
      pendingLink = trimmedLink
      // A beat before the sign-in sheet. This screen is itself a sheet and
      // is still animating in when `.task` runs; a second sheet asked for
      // in the same frame is sometimes dropped without a word.
      try? await Task.sleep(for: .milliseconds(350))
      showingSignIn = true
      return
    }
    startImport(url: trimmedLink)
  }

  private func startImport(url: String) {
    errorMessage = nil
    result = nil
    pendingVisibility = nil
    let sent = visibility
    Task {
      do {
        let imported = try await sharing.importRecipe(
          from: url,
          visibility: sent,
          householdId: account.households.first?.id)
        result = imported
        await applyPendingVisibility(to: imported, sent: sent)
      } catch {
        pendingVisibility = nil
        errorMessage = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      }
    }
  }

  /// Honour a visibility the person chose while the import was running.
  ///
  /// The request went with `sent`, so anything else they landed on is a
  /// second request now the recipe has an id. Reused rows belong to
  /// whoever imported them first and are not this person's to change.
  private func applyPendingVisibility(to imported: RecipeSharing.ImportResult, sent: RecipeSharing.Visibility) async {
    guard let chosen = pendingVisibility else { return }
    pendingVisibility = nil
    guard chosen != sent, imported.reused != true else { return }
    await sharing.setVisibility(recipeId: imported.recipeId, to: chosen)
  }

  private func retry(_ entry: RecipeImport) {
    guard signedInEnough else {
      pendingLink = entry.url
      showingSignIn = true
      return
    }
    link = entry.url
    errorMessage = nil
    result = nil
    pendingVisibility = nil
    retryingURL = entry.url
    let sent = visibility
    Task {
      defer { retryingURL = nil }
      do {
        let imported = try await sharing.importRecipe(
          from: entry.url,
          visibility: sent,
          householdId: account.households.first?.id)
        result = imported
        await applyPendingVisibility(to: imported, sent: sent)
      } catch {
        pendingVisibility = nil
        errorMessage = (error as? PantryAPI.APIError)?.errorDescription ?? error.localizedDescription
      }
    }
  }
}
