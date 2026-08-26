import Foundation
import SwiftUI

/// Type-erasing Codable wrapper so we can decode TheMealDB's mixed JSON into [String: Any].
struct AnyCodable: Codable {
  let value: Any?

  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      value = nil
    } else if let b = try? c.decode(Bool.self) {
      value = b
    } else if let i = try? c.decode(Int.self) {
      value = i
    } else if let d = try? c.decode(Double.self) {
      value = d
    } else if let s = try? c.decode(String.self) {
      value = s
    } else {
      value = nil
    }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch value {
    case let s as String: try c.encode(s)
    case let i as Int: try c.encode(i)
    case let d as Double: try c.encode(d)
    case let b as Bool: try c.encode(b)
    default: try c.encodeNil()
    }
  }
}
