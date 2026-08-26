import UIKit
import UniformTypeIdentifiers

/// The Cookery share extension.
///
/// This is what puts Cookery in the row of apps when somebody taps Share on a
/// reel, a video or a blog post. Without it the flow is: copy the link,
/// leave the app, open Cookery, find the import screen, paste. With it, it is
/// one tap from where the recipe already is — which is the whole feature.
///
/// It does almost nothing itself. The URL is pulled off the attachment and
/// handed to the app through `cookery://share?url=…`, and the app does the
/// import. Extensions get a small memory budget and are killed without
/// ceremony when they exceed it; a network call and a model round trip do
/// not belong here.
final class ShareViewController: UIViewController {

  override func viewDidLoad() {
    super.viewDidLoad()
    // No UI of its own. A sheet that appears for a third of a second and
    // vanishes reads as a glitch; going straight through reads as the tap
    // having worked.
    view.backgroundColor = .clear
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    Task { await handleShare() }
  }

  private func handleShare() async {
    guard let url = await sharedURL() else {
      finish()
      return
    }
    if let deepLink = SharedRecipeLink.deepLink(for: url) {
      open(deepLink)
    }
    finish()
  }

  /// The URL out of whatever the sending app attached.
  ///
  /// Four shapes and all four are common. A real `public.url` is the easy
  /// one. Instagram sends an image attachment with the link only in the
  /// item's `attributedContentText`, and often only as an attribute on the
  /// words "View this post on Instagram" rather than as visible text.
  /// Several others send a `public.plain-text` attachment alongside the
  /// image, with the link inside the caption. And a few hand the URL over
  /// as its own string. Handling only the first shape misses most of the
  /// shares this extension exists for.
  ///
  /// Two passes rather than one, and the order matters: a declared URL
  /// always beats a link found in prose, and the item that carries it is
  /// rarely the first one in the list.
  private func sharedURL() async -> URL? {
    let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []

    for item in items {
      for provider in item.attachments ?? [] {
        if let url = await loadURL(from: provider) { return url }
      }
    }

    for item in items {
      if let attributed = item.attributedContentText,
         let found = SharedRecipeLink.firstURL(in: attributed) {
        return found
      }
      for provider in item.attachments ?? [] {
        if let text = await loadText(from: provider),
           let found = SharedRecipeLink.firstURL(in: text) {
          return found
        }
      }
    }
    return nil
  }

  /// A declared `public.url`, if this attachment has one worth having.
  ///
  /// A shared file declares `public.file-url`, which conforms to
  /// `public.url` and so answers yes here. The scheme check is what stops a
  /// photo from the camera roll being handed to the app as a recipe link.
  private func loadURL(from provider: NSItemProvider) async -> URL? {
    guard provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) else { return nil }
    let value = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
    if let url = value as? URL, url.scheme?.hasPrefix("http") == true { return url }
    if let text = value as? String { return SharedRecipeLink.firstURL(in: text) }
    return nil
  }

  private func loadText(from provider: NSItemProvider) async -> String? {
    guard provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else { return nil }
    let value = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
    if let text = value as? String { return text }
    if let data = value as? Data { return String(data: data, encoding: .utf8) }
    return nil
  }

  /// Open the containing app.
  ///
  /// `UIApplication.shared` is unavailable to an extension, so the URL is
  /// opened by walking up the responder chain to something that can. Ugly,
  /// long-standing, and the only way an extension gets to launch its app.
  private func open(_ url: URL) {
    var responder: UIResponder? = self
    let selector = sel_registerName("openURL:")
    while let current = responder {
      if current.responds(to: selector), current !== self {
        _ = current.perform(selector, with: url)
        return
      }
      responder = current.next
    }
  }

  private func finish() {
    extensionContext?.completeRequest(returningItems: nil)
  }
}
