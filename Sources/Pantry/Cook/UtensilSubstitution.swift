import Foundation

/// One entry in the knowledge base: "if you have not got X, Y will do, and here
/// is what it costs you."
struct Substitution: Equatable, Sendable, Hashable {
  var required: Utensil
  var stand: Utensil
  /// How much of the original's capacity the stand-in has. 0.6 means you will
  /// be cooking in roughly twice as many batches.
  var capacityFactor: Double
  /// How much longer the job takes with the stand-in. 3.0 means three times.
  var timeFactor: Double
  /// Said plainly, in the second person, without hedging.
  var consequence: String
  /// Lower is closer. Used to rank, and summed along a chain so a two-hop
  /// substitution always loses to a one-hop one of the same quality.
  var closeness: Int
}

/// A substitution resolved against something the user actually owns.
///
/// The knowledge base is about kinds of equipment; this is about *your* 10"
/// skillet, which is what the batching maths needs.
struct AppliedSubstitution: Equatable, Sendable, Hashable, Identifiable {
  var required: Utensil
  var stand: OwnedUtensil
  var capacityFactor: Double
  var timeFactor: Double
  var consequence: String
  /// Summed closeness along the chain, plus a hop penalty.
  var cost: Int
  var hops: Int

  var id: String { "\(required.rawValue)>\(stand.utensil.rawValue)" }

  var headline: String { "\(stand.title) instead of a \(required.title.lowercased())" }
}

/// What the user can do about one requirement.
enum UtensilResolution: Equatable, Sendable {
  case have(OwnedUtensil)
  case substitute(AppliedSubstitution)
  case missing(advice: String)
}

/// The utensil substitution knowledge base.
///
/// Pure and static. The entries are opinions about cooking, so they are written
/// down once, here, with honest consequences rather than reassuring ones — a
/// whisk really will stand in for a stand mixer, and it really is fifteen
/// minutes of your arm.
///
/// Two properties the search has to hold on to:
///
/// - **Transitive-safe.** Substitution is a graph, not a list: a pressure cooker
///   falls back to a dutch oven, which falls back to any heavy lidded pot. The
///   search composes factors multiplicatively along the path and refuses to
///   revisit a node, so the skillet ↔ nonstick-skillet pair cannot loop and a
///   chain cannot quietly claim to be free.
/// - **Ranked, and never wishful.** Only equipment in the passed inventory is
///   ever returned. Suggesting a food processor to someone who does not own one
///   is worse than saying plainly that there is no good answer.
enum UtensilSubstitution {

  /// How many substitutions deep the search will go. Three is already a stretch
  /// ("no pressure cooker, so a dutch oven, so any heavy pot"); past that the
  /// composed advice stops describing anything a person would recognise.
  static let maxHops = 3

  // MARK: - Resolution

  static func resolve(_ required: RequiredUtensil, inventory: [OwnedUtensil]) -> UtensilResolution {
    if let owned = bestOwned(for: required, inventory: inventory) {
      return .have(owned)
    }
    if let best = candidates(for: required, inventory: inventory).first {
      return .substitute(best)
    }
    return .missing(advice: advice(for: required.utensil))
  }

  /// The owned item that satisfies the requirement outright, if any.
  ///
  /// The roomiest wins, and it wins *across* the equivalents rather than only
  /// within one kind. Equivalents are the same job by definition — an implied
  /// "boiling needs a pot" is satisfied equally by a saucepan or a stockpot —
  /// so stopping at the first kind that has any match would hand a stew to the
  /// 2 L saucepan while a 6 L stockpot sat in the cupboard, and then invent
  /// batching and an extra forty minutes to go with it. A 12" skillet beating
  /// the 8" one is the same decision, one level down.
  ///
  /// Order in `acceptable` still decides ties, which is what keeps the primary
  /// ahead of its equivalents among items that have no capacity at all.
  static func bestOwned(for required: RequiredUtensil, inventory: [OwnedUtensil]) -> OwnedUtensil? {
    var best: (rank: Int, grams: Double, owned: OwnedUtensil)?
    for (rank, candidate) in required.acceptable.enumerated() {
      for owned in inventory where owned.utensil == candidate {
        let grams = workingGrams(owned)
        guard let current = best else {
          best = (rank, grams, owned)
          continue
        }
        if grams > current.grams || (grams == current.grams && rank < current.rank) {
          best = (rank, grams, owned)
        }
      }
    }
    return best?.owned
  }

  /// Every stand-in the user actually owns, best first.
  static func candidates(for required: RequiredUtensil, inventory: [OwnedUtensil])
    -> [AppliedSubstitution]
  {
    var best: [Utensil: AppliedSubstitution] = [:]
    // Search from the primary first so its (cheaper) paths win ties; the
    // equivalents are only there because the need was inferred loosely.
    for (offset, origin) in required.acceptable.enumerated() {
      for found in search(from: origin, inventory: inventory) {
        // Never propose the requirement back to itself through a cycle.
        guard found.stand.utensil != origin else { continue }
        var applied = found
        applied.required = required.utensil
        // Paths that started from an equivalent rather than the real
        // requirement are one notch less trustworthy.
        applied.cost += offset
        if let existing = best[applied.stand.utensil], rank(existing) <= rank(applied) { continue }
        best[applied.stand.utensil] = applied
      }
    }
    return best.values.sorted { rank($0) < rank($1) }
  }

  private static func rank(_ applied: AppliedSubstitution) -> Double {
    // Cost dominates; among equal-cost options prefer the one that keeps more
    // capacity, then the one that costs less time.
    Double(applied.cost) * 100 - applied.capacityFactor * 10 + applied.timeFactor
  }

  /// Dijkstra over the substitution graph, stopping at anything owned.
  private static func search(from origin: Utensil, inventory: [OwnedUtensil])
    -> [AppliedSubstitution]
  {
    struct Node {
      var utensil: Utensil
      var capacityFactor: Double
      var timeFactor: Double
      var consequences: [String]
      var cost: Int
      var hops: Int
    }

    var results: [AppliedSubstitution] = []
    var visited: Set<Utensil> = [origin]
    var frontier = [Node(
      utensil: origin, capacityFactor: 1, timeFactor: 1, consequences: [], cost: 0, hops: 0)]

    while !frontier.isEmpty {
      // Small graph — a linear scan for the cheapest node beats a heap here,
      // and keeps the ordering obvious.
      guard let index = frontier.indices.min(by: { frontier[$0].cost < frontier[$1].cost })
      else { break }
      let node = frontier.remove(at: index)
      guard node.hops < maxHops else { continue }

      for edge in edges(from: node.utensil) where !visited.contains(edge.stand) {
        visited.insert(edge.stand)
        let next = Node(
          utensil: edge.stand,
          capacityFactor: node.capacityFactor * edge.capacityFactor,
          timeFactor: node.timeFactor * edge.timeFactor,
          consequences: node.consequences + [edge.consequence],
          cost: node.cost + edge.closeness,
          hops: node.hops + 1
        )
        if let owned = inventory.filter({ $0.utensil == edge.stand })
          .max(by: { workingGrams($0) < workingGrams($1) })
        {
          results.append(
            AppliedSubstitution(
              required: origin,
              stand: owned,
              capacityFactor: next.capacityFactor,
              timeFactor: next.timeFactor,
              // A two-hop chain reads as one sentence, not two disconnected
              // ones, so the consequences are joined rather than listed.
              consequence: next.consequences.joined(separator: " — "),
              cost: next.cost + (next.hops - 1) * 2,
              hops: next.hops
            ))
        }
        frontier.append(next)
      }
    }
    return results
  }

  private static func edges(from utensil: Utensil) -> [Substitution] {
    table.filter { $0.required == utensil }
  }

  private static func workingGrams(_ owned: OwnedUtensil) -> Double {
    owned.capacity?.workingGrams ?? 0
  }

  // MARK: - Knowledge base

  static let table: [Substitution] = [
    // Pots
    Substitution(required: .dutchOven, stand: .heavyLiddedPot, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Same job.", closeness: 0),
    Substitution(required: .dutchOven, stand: .stockpot, capacityFactor: 0.9, timeFactor: 1.1,
      consequence: "Thinner walls, so it reduces faster — keep a splash of liquid handy.",
      closeness: 2),
    Substitution(required: .heavyLiddedPot, stand: .dutchOven, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Same job.", closeness: 0),
    Substitution(required: .heavyLiddedPot, stand: .stockpot, capacityFactor: 1.0, timeFactor: 1.1,
      consequence: "Lighter base, so keep the heat lower or the bottom catches.", closeness: 2),
    Substitution(required: .stockpot, stand: .dutchOven, capacityFactor: 0.7, timeFactor: 1.0,
      consequence: "Smaller, so cook it in two goes or halve the batch.", closeness: 1),
    Substitution(required: .saucepan, stand: .stockpot, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Bigger than you need. No harm.", closeness: 1),
    Substitution(required: .saucepan, stand: .dutchOven, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Heavier than you need. No harm.", closeness: 2),
    Substitution(required: .saucepan, stand: .skillet, capacityFactor: 0.5, timeFactor: 1.0,
      consequence: "Shallow, so it will boil over — use less liquid.", closeness: 4),

    // Pans
    Substitution(required: .wok, stand: .skillet, capacityFactor: 0.6, timeFactor: 1.3,
      consequence: "Less surface, so cook in batches or it steams.", closeness: 1),
    Substitution(required: .wok, stand: .nonstickSkillet, capacityFactor: 0.6, timeFactor: 1.35,
      consequence: "Less surface and a lower safe heat, so cook in batches.", closeness: 2),
    Substitution(required: .skillet, stand: .nonstickSkillet, capacityFactor: 1.0, timeFactor: 1.05,
      consequence: "Keep the heat moderate; nonstick does not like a hard sear.", closeness: 1),
    Substitution(required: .skillet, stand: .grillPan, capacityFactor: 0.8, timeFactor: 1.0,
      consequence: "Ridges mean less contact — good marks, less browning.", closeness: 3),
    Substitution(required: .skillet, stand: .wok, capacityFactor: 1.0, timeFactor: 0.95,
      consequence: "More room, and it wants a higher heat.", closeness: 2),
    Substitution(required: .nonstickSkillet, stand: .skillet, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Use a little more fat, and leave it alone until it releases.", closeness: 1),
    Substitution(required: .grillPan, stand: .skillet, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "No bar marks, but it browns better.", closeness: 1),

    // Oven vessels
    Substitution(required: .sheetPan, stand: .roastingPan, capacityFactor: 0.7, timeFactor: 1.0,
      consequence: "Crowding steams instead of browns.", closeness: 1),
    Substitution(required: .sheetPan, stand: .casseroleDish, capacityFactor: 0.5, timeFactor: 1.1,
      consequence: "Deep sides trap steam, so expect less colour.", closeness: 3),
    Substitution(required: .roastingPan, stand: .sheetPan, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Same job, no sides to catch the juices.", closeness: 1),
    Substitution(required: .casseroleDish, stand: .dutchOven, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Oven-safe, and the lid is a bonus.", closeness: 1),
    Substitution(required: .casseroleDish, stand: .roastingPan, capacityFactor: 1.0, timeFactor: 1.05,
      consequence: "No lid, so cover it with foil.", closeness: 2),
    Substitution(required: .cakeTin, stand: .casseroleDish, capacityFactor: 0.8, timeFactor: 1.1,
      consequence: "Different shape, so start checking it ten minutes early.", closeness: 2),

    // Straining and steaming
    Substitution(required: .sieve, stand: .colander, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Line it with a clean cloth or the fine stuff goes straight through.",
      closeness: 1),
    Substitution(required: .colander, stand: .sieve, capacityFactor: 0.6, timeFactor: 1.2,
      consequence: "Smaller, so drain in two goes.", closeness: 1),
    Substitution(required: .steamerBasket, stand: .colander, capacityFactor: 1.0, timeFactor: 1.1,
      consequence: "A colander over a pot with the lid on does the same thing.", closeness: 1),
    Substitution(required: .steamerBasket, stand: .sieve, capacityFactor: 0.6, timeFactor: 1.15,
      consequence: "A metal sieve over a pot works, in smaller loads.", closeness: 2),

    // Blending and mixing
    Substitution(required: .blender, stand: .immersionBlender, capacityFactor: 1.0, timeFactor: 1.15,
      consequence: "You blend in the pot, which is fewer things to wash but more splashes.",
      closeness: 1),
    Substitution(required: .blender, stand: .foodProcessor, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Coarser texture.", closeness: 2),
    Substitution(required: .immersionBlender, stand: .blender, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Blend in batches, and let anything hot cool a little first.", closeness: 1),
    Substitution(required: .foodProcessor, stand: .blender, capacityFactor: 1.0, timeFactor: 1.1,
      consequence: "Add a splash of liquid or it will not move.", closeness: 1),
    Substitution(required: .standMixer, stand: .handMixer, capacityFactor: 0.7, timeFactor: 1.4,
      consequence: "Smaller bowl, and you are holding it.", closeness: 1),
    Substitution(required: .standMixer, stand: .whisk, capacityFactor: 0.5, timeFactor: 3.0,
      consequence: "And it is work.", closeness: 3),
    Substitution(required: .handMixer, stand: .whisk, capacityFactor: 0.6, timeFactor: 2.5,
      consequence: "And it is work.", closeness: 2),
    Substitution(required: .handMixer, stand: .standMixer, capacityFactor: 1.0, timeFactor: 0.8,
      consequence: "Bigger, and it does the holding.", closeness: 1),
    Substitution(required: .whisk, stand: .handMixer, capacityFactor: 1.0, timeFactor: 0.5,
      consequence: "Faster, and easy to overdo — go in bursts.", closeness: 1),
    Substitution(required: .whisk, stand: .woodenSpoon, capacityFactor: 1.0, timeFactor: 1.6,
      consequence: "Fine for batter, hopeless for anything you need to aerate.", closeness: 2),
    Substitution(required: .mixingBowl, stand: .stockpot, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "A clean pot is a bowl.", closeness: 1),
    Substitution(required: .woodenSpoon, stand: .tongs, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Fine for turning, awkward for stirring.", closeness: 2),

    // Cutting and crushing
    Substitution(required: .boxGrater, stand: .foodProcessor, capacityFactor: 1.0, timeFactor: 0.8,
      consequence: "The grating disc is quicker, but the shreds come out shorter.", closeness: 1),
    Substitution(required: .boxGrater, stand: .chefsKnife, capacityFactor: 1.0, timeFactor: 2.0,
      consequence: "Slice as thin as you can. It will not be as fine.", closeness: 2),
    Substitution(required: .mandoline, stand: .chefsKnife, capacityFactor: 1.0, timeFactor: 2.0,
      consequence: "Slower and less even. Also safer.", closeness: 1),
    Substitution(required: .mortarAndPestle, stand: .rollingPin, capacityFactor: 1.0, timeFactor: 1.3,
      consequence: "Put it in a bag and crush it with the pin — a bowl and a pin, same idea.",
      closeness: 1),
    Substitution(required: .mortarAndPestle, stand: .foodProcessor, capacityFactor: 1.0,
      timeFactor: 0.7,
      consequence: "Faster, though it bruises rather than crushes.", closeness: 2),
    Substitution(required: .rollingPin, stand: .stockpot, capacityFactor: 1.0, timeFactor: 1.4,
      consequence: "A straight-sided bottle or the base of a heavy pot will flatten it.",
      closeness: 3),

    // Appliances
    Substitution(required: .pressureCooker, stand: .dutchOven, capacityFactor: 1.0, timeFactor: 3.0,
      consequence: "It is the pressure that was saving you the time.", closeness: 1),
    Substitution(required: .pressureCooker, stand: .heavyLiddedPot, capacityFactor: 1.0,
      timeFactor: 3.0,
      consequence: "It is the pressure that was saving you the time.", closeness: 1),
    Substitution(required: .slowCooker, stand: .dutchOven, capacityFactor: 1.0, timeFactor: 0.6,
      consequence: "A very low oven does the same thing sooner — watch the liquid.", closeness: 1),
    Substitution(required: .riceCooker, stand: .saucepan, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Lid on, lowest heat, and do not lift it to look.", closeness: 1),
    Substitution(required: .airFryer, stand: .sheetPan, capacityFactor: 1.5, timeFactor: 1.4,
      consequence: "A hot oven gets you most of the way. Leave room around each piece.",
      closeness: 1),
    Substitution(required: .kettle, stand: .saucepan, capacityFactor: 1.0, timeFactor: 1.2,
      consequence: "Boil it in a pan instead.", closeness: 1),

    // Measuring
    Substitution(required: .scale, stand: .measuringCups, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Cups measure volume, so baking will be less exact.", closeness: 2),
    Substitution(required: .measuringCups, stand: .scale, capacityFactor: 1.0, timeFactor: 1.0,
      consequence: "Weigh it instead — more accurate, if anything.", closeness: 1),
    Substitution(required: .measuringSpoons, stand: .measuringCups, capacityFactor: 1.0,
      timeFactor: 1.0,
      consequence: "A quarter cup is four tablespoons, if you need the arithmetic.", closeness: 2),
  ]

  // MARK: - Nothing will do

  /// What to say when the user owns nothing that helps.
  ///
  /// Never "buy one". A brief that ends in a shopping trip is useless at seven
  /// in the evening, so each line is the best thing you can do without it, and
  /// where there is no answer it says so.
  static func advice(for utensil: Utensil) -> String {
    switch utensil {
    case .blender, .immersionBlender, .foodProcessor:
      return "No blender: chop it as fine as your patience allows and push it through a sieve. It will be rustic."
    case .standMixer, .handMixer, .whisk:
      return "No whisk: a fork works for small amounts, and two forks work better than one."
    case .thermometer:
      return "No thermometer: go by time and by touch, and cut into the thickest part before you serve it."
    case .scale, .measuringCups, .measuringSpoons:
      return "No measures: a tablespoon is about 15 ml, a teaspoon about 5, and a mug is close enough to a cup for anything that is not baking."
    case .boxGrater, .mandoline:
      return "No grater: slice it as thinly as you can and then chop the slices."
    case .sieve, .colander, .steamerBasket:
      return "No colander: hold the lid slightly off the pot and pour the water out past it."
    case .pressureCooker, .slowCooker, .riceCooker, .airFryer:
      return "No \(utensil.title.lowercased()): an ordinary pot with a lid on a low heat will get there, it will just take longer."
    case .chefsKnife, .cuttingBoard:
      return "This one really does need a knife and something to cut on."
    case .rollingPin:
      return "No rolling pin: a wine bottle, floured."
    case .mortarAndPestle:
      return "No mortar: a bag and something heavy."
    case .cakeTin:
      return "No tin: any oven-safe dish of roughly the same volume, checked earlier."
    default:
      switch utensil.role {
      case .pan:
        return "No pan of this kind: use the widest one you have and cook in batches."
      case .pot:
        return "No pot of this size: cook it in two goes, or halve the recipe."
      case .ovenVessel:
        return "No oven dish: anything oven-safe will do, lined with foil if it is not non-stick."
      default:
        return "Nothing here stands in for a \(utensil.title.lowercased()). Work around the step or pick another recipe."
      }
    }
  }
}
