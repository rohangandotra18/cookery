import Foundation
import Testing

@testable import Cookery

// MARK: - Per-person diets

@MainActor
struct PerPersonDietTests {
  @Test func activeDietsUnionsHouseholdAndMembers() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.diets = [.halal]
    profile.addMember(name: "Sam", allergens: [])
    profile.toggle(.vegetarian, forMemberID: profile.members[0].id)

    // The union carries both, ordered by the canonical case order so two
    // routes to the same set render the same badges.
    #expect(profile.activeDiets == [.vegetarian, .halal])
    // The stored household list is untouched by a member's own diet.
    #expect(profile.diets == [.halal])
    profile.reset()
  }

  @Test func togglingAMemberDietTwiceRemovesIt() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.addMember(name: "Riya")
    let id = profile.members[0].id
    profile.toggle(.glutenFree, forMemberID: id)
    #expect(profile.members[0].diets == [.glutenFree])
    profile.toggle(.glutenFree, forMemberID: id)
    #expect(profile.members[0].diets.isEmpty)
    profile.reset()
  }

  /// The roster is the head count, in both directions.
  ///
  /// It only ever grew before, so the two drifted apart and stayed apart: a
  /// household stepped from five back to two kept five rows, and those rows
  /// went on screening recipes against people the user thought they had
  /// removed — from a screen that was hidden at that household size.
  @Test func setMemberCountResizesBothWays() {
    let profile = HouseholdProfile.shared
    profile.reset()
    #expect(profile.setMemberCount(4).isEmpty)
    #expect(profile.members.count == 4)
    // Blank seats are nobody, so they go without a word.
    #expect(profile.setMemberCount(2).isEmpty)
    #expect(profile.members.count == 2)
    profile.reset()
  }

  /// A seat with a name or a restriction on it is handed back rather than
  /// deleted quietly, so the screen can ask first.
  @Test func shrinkingReportsThePeopleItWouldDelete() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.setMemberCount(3)
    profile.members[0].name = "Sam"
    profile.members[2].name = "Alex"
    profile.members[2].allergens = [.peanuts]

    let dropped = profile.setMemberCount(1)
    #expect(dropped.map(\.name) == ["Alex"])
    // Sam is first and stays; the blank middle seat went silently.
    #expect(profile.members.map(\.name) == ["Sam"])
    profile.reset()
  }

  @Test func blankSeatsAreNotPeople() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.setMemberCount(3)
    profile.members[1].name = "Sam"
    #expect(profile.namedMembers.map(\.name) == ["Sam"])
    #expect(profile.members.filter(\.isBlank).count == 2)
    profile.reset()
  }

  /// The cap is the account endpoint's: a thirteenth person makes every
  /// profile push fail with a 400 no screen surfaces.
  @Test func theRosterStopsAtTwelve() {
    let profile = HouseholdProfile.shared
    profile.reset()
    profile.setMemberCount(40)
    #expect(profile.members.count == HouseholdProfile.maxMembers)
    profile.reset()
  }

  @Test func restrictionFlagSeesMemberDiets() {
    let profile = HouseholdProfile.shared
    profile.reset()
    #expect(!profile.hasAnyRestriction)
    profile.addMember(name: "Jo")
    profile.toggle(.vegan, forMemberID: profile.members[0].id)
    #expect(profile.hasAnyRestriction)
    profile.reset()
  }
}

// MARK: - Member decoding

struct HouseholdMemberCodableTests {
  @Test func aSnapshotWrittenBeforeDietsExistedStillDecodes() throws {
    // The exact shape the previous build wrote: no `diets` key at all.
    let old = Data(#"{"id":"6F1E4B58-0000-0000-0000-000000000001","name":"Sam","allergens":["peanuts"]}"#.utf8)
    let member = try JSONDecoder().decode(HouseholdMember.self, from: old)
    #expect(member.name == "Sam")
    #expect(member.allergens == [.peanuts])
    #expect(member.diets.isEmpty)
  }

  @Test func unknownDietSlugsAreDroppedNotFatal() throws {
    // A newer build's diet this one does not know about must not erase the
    // member — same tolerance rule the allergens established.
    let futuristic = Data(#"{"name":"Alex","allergens":["dairy"],"diets":["vegan","keto-carnivore"]}"#.utf8)
    let member = try JSONDecoder().decode(HouseholdMember.self, from: futuristic)
    #expect(member.diets == [.vegan])
    #expect(member.allergens == [.dairy])
  }

  @Test func dietsSurviveARoundTrip() throws {
    let member = HouseholdMember(name: "Riya", allergens: [.sesame], diets: [.glutenFree, .halal])
    let data = try JSONEncoder().encode(member)
    let back = try JSONDecoder().decode(HouseholdMember.self, from: data)
    #expect(back == member)
  }
}

// MARK: - Aisle classification cache

struct GroceryAisleCacheTests {
  @Test func repeatedClassifationIsStable() {
    // The memoized path and the computed path must agree — the first call
    // computes, the second answers from the cache.
    for name in ["chicken breast", "fish sauce", "butternut squash", "peanut butter"] {
      let first = GroceryAisle.classify(name)
      let second = GroceryAisle.classify(name)
      #expect(first == second)
    }
    #expect(GroceryAisle.classify("fish sauce") == .pantry)
    #expect(GroceryAisle.classify("chicken breast") == .meatSeafood)
    #expect(GroceryAisle.classify("butternut squash") == .produce)
  }
}
