import Foundation

struct FillChoice: Identifiable, Hashable {
  let id: String
  let title: String
  let fraction: Double

  static let quarters: [FillChoice] = [
    FillChoice(id: "q1", title: "1/4", fraction: 0.25),
    FillChoice(id: "q2", title: "1/2", fraction: 0.5),
    FillChoice(id: "q3", title: "3/4", fraction: 0.75),
    FillChoice(id: "q4", title: "Full", fraction: 1.0),
  ]

  static let phrases: [FillChoice] = [
    FillChoice(id: "p1", title: "Almost gone", fraction: 0.12),
    FillChoice(id: "p2", title: "A little less than half", fraction: 0.4),
    FillChoice(id: "p3", title: "More than half", fraction: 0.6),
    FillChoice(id: "p4", title: "Almost full", fraction: 0.9),
  ]
}
