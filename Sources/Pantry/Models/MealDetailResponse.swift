import Foundation
import SwiftUI

struct MealDetailResponse: Decodable {
  let meals: [[String: Any?]]?

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawMeals = try? container.decode([[String: AnyCodable]].self, forKey: .meals)
    meals = rawMeals?.map { dict in
      Dictionary(uniqueKeysWithValues: dict.map { ($0.key, $0.value.value) })
    }
  }

  enum CodingKeys: String, CodingKey { case meals }
}
