import Foundation

/// The shops Cookery knows by name, and how to look something up at each one.
///
/// The Store setting used to be a free-text field that did one invisible thing:
/// it widened the brand catalogue during a receipt scan. Typing "Kroger" into
/// it changed nothing a person could see, which is a fair description of a
/// setting that does not work.
///
/// **What this can honestly do, and what it cannot.** There is no price, stock
/// or per-shop product data anywhere in this app or its server — `grocery_items`
/// holds names and aisles, `grocery_products` holds packages from Open Food
/// Facts, and neither knows what a shop charges or stocks today. So there is no
/// price comparison here and there will not be one until there is a source for
/// it. What there is: the chain's own search page, opened with the item's name
/// in it, which is the thing a person standing in an aisle actually wants.
///
/// The names are the same strings `ScanLexicon.stores` uses, so picking one
/// from the list still feeds the private-label matching that already existed.
enum GroceryStoreDirectory {

  /// How to look an item up at a shop.
  enum Lookup: Equatable, Sendable {
    /// The chain's own search page. `template` carries one `%@` for the
    /// percent-encoded search term.
    case retailer(template: String)
    /// No stable public search page, so the fallback is a web search scoped to
    /// the chain's own domain. Honest about being a search rather than
    /// pretending to be the shop's catalogue.
    case web(site: String)
  }

  struct Store: Identifiable, Equatable, Sendable {
    /// Exactly as spelt in `ScanLexicon.stores`, because that is the key the
    /// private-label matching looks up.
    var name: String
    var lookup: Lookup
    var id: String { name }
  }

  /// The ten chains the lexicon carries private labels for.
  ///
  /// Every retailer URL here is the chain's own **search** page. None of them
  /// names a product: we hold no product ids for any of these shops, so a URL
  /// pointing at one item would be a guess dressed up as a link. A search that
  /// lands on the right aisle is worth more than a link that 404s.
  ///
  /// These are unversioned pages and any of them can change without notice —
  /// which is the reason the fallback exists and the reason nothing else in the
  /// app depends on one resolving.
  static let all: [Store] = [
    // Aldi's US storefront runs on Instacart; /store/aldi/s?k= is the search
    // that survives, and the plain /products/search path redirects away.
    Store(name: "Aldi", lookup: .retailer(template: "https://www.aldi.us/store/aldi/s?k=%@")),
    Store(name: "Costco", lookup: .retailer(template: "https://www.costco.com/CatalogSearch?keyword=%@")),
    Store(name: "H-E-B", lookup: .retailer(template: "https://www.heb.com/search?q=%@")),
    Store(name: "Kroger", lookup: .retailer(template: "https://www.kroger.com/search?query=%@")),
    Store(name: "Publix", lookup: .retailer(template: "https://www.publix.com/search?query=%@")),
    Store(name: "Safeway", lookup: .retailer(template: "https://www.safeway.com/shop/search-results.html?q=%@")),
    Store(name: "Target", lookup: .retailer(template: "https://www.target.com/s?searchTerm=%@")),
    Store(name: "Trader Joe's", lookup: .retailer(template: "https://www.traderjoes.com/home/search?q=%@&section=products")),
    Store(name: "Walmart", lookup: .retailer(template: "https://www.walmart.com/search?q=%@")),
    // Whole Foods redirects /search?text= to this path, so go straight there
    // and save the hop. It asks which shop you are in before it will search,
    // and the browser remembers the answer.
    Store(name: "Whole Foods", lookup: .retailer(template: "https://www.wholefoodsmarket.com/grocery/search?k=%@")),
  ]

  /// The store the user picked, if it is one this table knows.
  ///
  /// Matched the same loose way `ScanLexicon.privateLabels` matches, so the two
  /// always agree about which shop a string means. Loose matching needs a floor
  /// — without one, a two-letter custom entry matches half the table.
  static func store(named raw: String) -> Store? {
    let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard needle.count >= 3 else { return nil }
    if let exact = all.first(where: { $0.name.lowercased() == needle }) { return exact }
    return all.first {
      let name = $0.name.lowercased()
      return needle.contains(name) || name.contains(needle)
    }
  }

  /// Where to send someone looking for `item` at `store`.
  ///
  /// Only the item's name leaves the device, in the query string. Nothing about
  /// the household, the account or the rest of the list goes into one of these
  /// URLs, and nothing should.
  static func searchURL(for item: String, at store: String) -> URL? {
    let term = item.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return nil }
    // `urlQueryAllowed` leaves `&` and `+` alone, and both change what the
    // query means. A literal is the whole point of an escaped term.
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    guard let encoded = term.addingPercentEncoding(withAllowedCharacters: allowed) else {
      return nil
    }
    guard let known = self.store(named: store) else {
      // A shop we do not know by name — one typed in, or read off a receipt.
      // A web search naming both is still a real answer.
      let shop = store.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !shop.isEmpty else { return nil }
      let shopEncoded = shop.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
      return URL(string: "https://duckduckgo.com/?q=\(encoded)+\(shopEncoded)")
    }
    switch known.lookup {
    case .retailer(let template):
      return URL(string: template.replacingOccurrences(of: "%@", with: encoded))
    case .web(let site):
      return URL(string: "https://duckduckgo.com/?q=\(encoded)+site%3A\(site)")
    }
  }

  /// "Find at Target". nil when no store is set, because there is nothing to
  /// offer and a menu item reading "Find at" is worse than no menu item.
  static func lookupTitle(for store: String) -> String? {
    let shop = store.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !shop.isEmpty else { return nil }
    return "Find at \(self.store(named: shop)?.name ?? shop)"
  }
}
