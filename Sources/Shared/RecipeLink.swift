import Foundation

/// A recipe URL moving between the share extension and the app.
///
/// Compiled into both targets, which is the point: the extension builds the
/// deep link and the app parses it, and one file means the two cannot drift
/// into disagreeing about the shape.
///
/// Two forms arrive at the app and both mean the same thing:
///
///   cookery://share?url=<encoded>   the share extension, and a shortcut
///   https://cookery.app/share?url=  a Universal Link, for a tapped link
struct SharedRecipeLink: Identifiable, Hashable, Sendable {
  let url: String
  var id: String { url }

  /// The deep link the extension hands back.
  static func deepLink(for target: URL) -> URL? {
    var components = URLComponents()
    components.scheme = "cookery"
    components.host = "share"
    components.queryItems = [URLQueryItem(name: "url", value: target.absoluteString)]
    return components.url
  }

  /// Parse an incoming URL, or nil if it is not one of ours.
  ///
  /// The http(s) check is here as well as on the server. A `file://` inside
  /// the query never becomes a request at all this way, rather than being
  /// caught one layer later.
  static func from(_ incoming: URL) -> SharedRecipeLink? {
    guard let components = URLComponents(url: incoming, resolvingAgainstBaseURL: false) else {
      return nil
    }
    let isCookeryScheme = components.scheme == "cookery"
    let isShareLink = components.path.hasSuffix("/share") || components.host == "share"
    guard isCookeryScheme || isShareLink else { return nil }
    guard let value = components.queryItems?.first(where: { $0.name == "url" })?.value,
          let target = URL(string: value),
          target.scheme?.hasPrefix("http") == true
    else { return nil }
    return SharedRecipeLink(url: target.absoluteString)
  }

  /// The first http(s) URL in a block of text.
  ///
  /// Several social apps share a post as a caption with the link buried in
  /// it rather than as a `public.url` attachment, so handling only the
  /// attachment misses about half the shares the extension exists for.
  ///
  /// `NSDataDetector` rather than a regex: captions are full of things that
  /// look like URLs and are not, and the detector is the same one the OS
  /// uses to make links tappable — so what it finds is what the person
  /// would have been able to tap.
  static func firstURL(in text: String) -> URL? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    for match in detector.matches(in: text, range: range) {
      if let url = match.url, url.scheme?.hasPrefix("http") == true { return url }
    }
    return nil
  }

  /// The first http(s) URL an attributed string carries.
  ///
  /// Instagram and a few others put the post's link in an `NSExtensionItem`'s
  /// `attributedContentText` instead of an attachment, and there the link is
  /// often only an attribute hung on display text — "View this post on
  /// Instagram" with the URL underneath it. Scanning the plain string finds
  /// nothing in that case, so the attributes are read first.
  static func firstURL(in attributed: NSAttributedString) -> URL? {
    var found: URL?
    let whole = NSRange(location: 0, length: attributed.length)
    attributed.enumerateAttribute(linkAttribute, in: whole) { value, _, stop in
      let candidate = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
      if let candidate, candidate.scheme?.hasPrefix("http") == true {
        found = candidate
        stop.pointee = true
      }
    }
    return found ?? firstURL(in: attributed.string)
  }
}

/// `NSAttributedString.Key.link`, spelled out.
///
/// The typed constant is declared in UIKit on iOS, and this file is the one
/// thing the app and the extension share — it stays Foundation-only rather
/// than dragging a UI framework into a file about a URL. The raw name is
/// the same string the typed constant wraps.
private let linkAttribute = NSAttributedString.Key(rawValue: "NSLink")
