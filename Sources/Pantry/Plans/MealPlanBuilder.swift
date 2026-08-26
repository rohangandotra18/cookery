import Foundation

struct MealSlot: Identifiable, Hashable {
  let id: String
  let day: String
  let recipe: RankedRecipe
  let people: Int
}

enum MealPlanBuilder {
  static let days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

  static func week(from ranked: [RankedRecipe], people: Int) -> [MealSlot] {
    let ready = ranked.filter(\.canMake)
    let almost = ranked.filter { $0.tier == 1 }
    var pool = ready + almost
    if pool.isEmpty { pool = ranked }
    guard !pool.isEmpty else { return [] }
    var used = Set<String>()
    var slots: [MealSlot] = []
    for (index, day) in days.enumerated() {
      let pick = pool.first { used.insert($0.id).inserted } ?? pool[index % pool.count]
      slots.append(MealSlot(id: "\(day)-\(pick.id)", day: day, recipe: pick, people: people))
    }
    return slots
  }
}
