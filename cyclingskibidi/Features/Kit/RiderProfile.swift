//
//  RiderProfile.swift
//  cyclingskibidi
//
//  What the rider likes, how they're riding today, how fit they are, and what Kit
//  has learned. One small JSON value in AppStorage (spec section 2).
//

import Foundation

/// "What I like". Persona tags match the overlay's `persona`; categories match places.json.
nonisolated enum Interest: String, Codable, CaseIterable, Sendable {
    case nature, food, architecture, heritage, wildlife, art, cafes

    var label: String {
        switch self {
        case .nature: "Nature & photos"
        case .food: "Food"
        case .architecture: "Architecture"
        case .heritage: "Heritage"
        case .wildlife: "Wildlife & birds"
        case .art: "Art & murals"
        case .cafes: "Cafés"
        }
    }

    var symbol: String {
        switch self {
        case .nature: "camera"
        case .food: "fork.knife"
        case .architecture: "building.2"
        case .heritage: "building.columns"
        case .wildlife: "bird"
        case .art: "photo.artframe"
        case .cafes: "cup.and.saucer"
        }
    }

    var personaTags: Set<String> {
        switch self {
        case .nature, .food, .architecture, .heritage, .wildlife: [rawValue]
        case .art, .cafes: []
        }
    }

    var categories: Set<String> {
        switch self {
        case .nature: ["park", "nationalPark", "beach", "reservoir", "waterway", "bridge", "viewpoint"]
        case .food: ["hawker"]
        case .architecture: []   // hand-curated in the overlay only
        case .heritage: ["heritage", "museum", "worship"]
        case .wildlife: ["nationalPark", "zoo", "aquarium"]
        case .art: ["artwork"]
        case .cafes: ["cafe"]
        }
    }
}

/// "How I'm riding today": shapes the route itself.
nonisolated enum RideContext: String, Codable, CaseIterable, Sendable {
    case kids, visiting, quiet

    var label: String {
        switch self {
        case .kids: "With kids"
        case .visiting: "Visiting Singapore"
        case .quiet: "Keep it quiet"
        }
    }

    var symbol: String {
        switch self {
        case .kids: "figure.2.and.child.holdinghands"
        case .visiting: "mappin.and.ellipse"
        case .quiet: "moon"
        }
    }
}

/// Per-edge flags in roads.bin (RDG2), see scripts/map/roads.py.
nonisolated struct EdgeFlags: OptionSet, Sendable {
    let rawValue: UInt8
    static let footway = EdgeFlags(rawValue: 1 << 0)   // footpath (not a shared or cycling path)
    static let barrier = EdgeFlags(rawValue: 1 << 1)   // cycle barrier, bollard or kissing gate on it
    static let narrow  = EdgeFlags(rawValue: 1 << 2)   // tagged narrower than 1.2 m
    static let lit     = EdgeFlags(rawValue: 1 << 3)
    static let unlit   = EdgeFlags(rawValue: 1 << 4)
    /// On LTA's map of cycling paths (DataMall): never a footpath, whatever OSM says.
    static let ltaCycling = EdgeFlags(rawValue: 1 << 5)
    /// Under an LTA shelter. RoadGraph translates walk.bin's bit 5 on load.
    static let covered = EdgeFlags(rawValue: 1 << 6)
}

nonisolated enum ShelterPreference {
    static let storageKey = "preferShelter"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: storageKey) }
}

/// "What do you ride?" Sets the legal ways a route may use (LTA rules) and the pace.
nonisolated enum BikeType: String, Codable, CaseIterable, Sendable {
    case regular, rental, road, folding, pab, tricycle, kids

    var label: String {
        switch self {
        case .regular: "Bicycle"
        case .rental: "Rental bike"
        case .road: "Road bike"
        case .folding: "Folding bike"
        case .pab: "Power-assisted bike"
        case .tricycle: "Tricycle or adaptive bike"
        case .kids: "Kids' bike"
        }
    }

    /// Lower case, for "Re-planned for your folding bike".
    var phrase: String {
        switch self {
        case .regular: "bicycle"
        case .rental: "rental bike"
        case .road: "road bike"
        case .folding: "folding bike"
        case .pab: "power-assisted bike"
        case .tricycle: "tricycle"
        case .kids: "kids' bike"
        }
    }

    var kitIcon: String {
        switch self {
        case .pab, .road: "kit-icon-bolt"
        case .kids: "kit-icon-kids"
        default: "kit-icon-bike"
        }
    }

    /// Allow once per trip, outside the time spent riding.
    var findBikeSeconds: TimeInterval { self == .rental ? 5 * 60 : 0 }
    var parkBikeSeconds: TimeInterval { self == .rental ? 3 * 60 : 0 }
    var rentalBufferSeconds: TimeInterval { findBikeSeconds + parkBikeSeconds }

    /// Pace against the mode's planning speed.
    /// ponytail: hand-set; tune from real rides per bike type.
    var speedFactor: Double {
        switch self {
        case .regular, .rental: 1.0
        case .road: 1.15
        case .folding: 0.9
        case .pab: 1.1
        case .tricycle: 0.75
        case .kids: 0.6
        }
    }

    /// The legal top speed (PAB: the motor cuts out at 25 km/h).
    var maxKmh: Double { self == .pab ? 25 : .infinity }

    /// May go on trains and buses folded.
    var foldable: Bool { self == .folding }

    /// Whether this bike may use a road-graph edge of class `cls` (roads.py: 0 cycleway,
    /// 1 path/footway, 2+ roads). Park connector edges are always allowed.
    func allowed(_ flags: EdgeFlags, cls: UInt8) -> Bool {
        switch self {
        case .tricycle: flags.isDisjoint(with: [.barrier, .narrow])
        default: true
        }
    }

    /// PABs may not ride on footpaths (LTA): they push the bike over them, so a footpath
    /// edge is walked, costed at walking pace and warned about like a walk-your-bike zone.
    func walks(_ flags: EdgeFlags) -> Bool { self == .pab && flags.contains(.footway) }

    /// PABs mostly ride on roads: road legs prefer roads over paths.
    var prefersRoads: Bool { self == .pab }

    /// Bikes with rules beyond a bicycle's never get a straight "ride across it" fallback leg.
    var restricted: Bool { self == .pab || self == .tricycle }

    /// Why no route exists, in Kit's voice.
    var noWayText: String {
        switch self {
        case .pab: "No way there by road or cycling path. Power-assisted bikes can't ride on footpaths."
        default: "No way there without steps, barriers or narrow paths."
        }
    }
}

nonisolated enum RiderLevel: String, Codable, CaseIterable, Sendable {
    case beginner, regular, strong

    var label: String { rawValue.capitalized }

    var restDistance: String {
        switch self {
        case .beginner: "5–7 km"
        case .regular: "10–15 km"
        case .strong: "15–20 km"
        }
    }

    /// The line under the level picker (Figma v3 · 01).
    var detail: String {
        "\(label): a rest stop every \(restDistance). After 5 rides I'll tune this from your real pace."
    }
}

extension RiderLevel {
    /// Pace from the last five real rides, both arrays newest first. A ride
    /// with no distance or no moving time is a paused/failed recording: skip
    /// it rather than let it skew the mean or divide by zero.
    nonisolated static func estimated(distances: [Double], movingSeconds: [Double]) -> RiderLevel? {
        let usable = zip(distances, movingSeconds).filter { distance, seconds in
            distance > 0 && seconds > 0
        }
        guard usable.count >= 5 else { return nil }
        let recent = usable.prefix(5)
        let d = recent.reduce(0) { $0 + $1.0 / 1000 } / 5                  // km per ride
        let v = recent.reduce(0) { $0 + ($1.0 / 1000) / ($1.1 / 3600) } / 5 // km/h per ride
        // ponytail: 30 km / 22 km/h for strong and 12 km / 15 km/h for beginner
        // are calibration constants for casual city rides, not a fitness model;
        // swap them if the estimate ever feels wrong for a real rider.
        if d >= 30 || v >= 22 { return .strong }
        if d < 12 && v < 15 { return .beginner }
        return .regular
    }

    /// The level Kit plans with: the rider's own pace once five finished rides
    /// exist, otherwise the level they picked in the profile.
    static func effective(profile: RiderProfile, rides: [Ride]) -> RiderLevel {
        let newestFirst = rides.sorted { $0.startedAt > $1.startedAt }
        return estimated(distances: newestFirst.map(\.distanceMeters),
                         movingSeconds: newestFirst.map(\.movingSeconds)) ?? profile.level
    }
}

nonisolated struct RiderProfile: Codable, Equatable, Sendable {
    var likes: Set<Interest> = []
    var today: Set<RideContext> = []
    var level: RiderLevel = .regular
    var weights: [String: Double] = [:]   // learned, per category (Kit learning)
    var fallSensitivity: FallSensitivity = .normal
    var bike: BikeType = .regular

    static let storageKey = "riderProfile"

    /// The saved profile, for code outside a view's @AppStorage.
    static var stored: RiderProfile {
        UserDefaults.standard.string(forKey: storageKey).flatMap(decode) ?? RiderProfile()
    }

    static func decode(_ raw: String) -> RiderProfile? {
        try? JSONDecoder().decode(RiderProfile.self, from: Data(raw.utf8))
    }

    var encoded: String {
        String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self)
    }
}

extension RiderProfile {
    /// Old profiles have no fall sensitivity: decode it with a default rather
    /// than failing the whole profile.
    enum CodingKeys: String, CodingKey {
        case likes, today, level, weights, fallSensitivity, bike
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        likes = try c.decodeIfPresent(Set<Interest>.self, forKey: .likes) ?? []
        today = try c.decodeIfPresent(Set<RideContext>.self, forKey: .today) ?? []
        level = try c.decodeIfPresent(RiderLevel.self, forKey: .level) ?? .regular
        weights = try c.decodeIfPresent([String: Double].self, forKey: .weights) ?? [:]
        fallSensitivity = try c.decodeIfPresent(FallSensitivity.self, forKey: .fallSensitivity) ?? .normal
        // A bike type this version doesn't know (e-scooters were dropped) reads as a bicycle.
        bike = (try? c.decodeIfPresent(BikeType.self, forKey: .bike)) ?? .regular
    }

    static func selfCheck() {
        let p = RiderProfile(likes: [.food, .nature], today: [.kids], level: .strong, weights: ["hawker": 0.5])
        assert(decode(p.encoded) == p, "profile round-trips through its JSON")
        assert(decode("") == nil && decode("garbage") == nil, "bad JSON gives nil")
        assert(decode(#"{"likes":["food"],"level":"strong"}"#)?.bike == .regular, "an old profile without a bike decodes as a bicycle")
        var folder = p; folder.bike = .folding
        assert(decode(folder.encoded)?.bike == .folding, "the bike round-trips")
        assert(decode(#"{"likes":["food"],"bike":"pmd"}"#)?.likes == [.food], "an unknown bike keeps the rest of the profile")
        // LTA rules: PABs ride roads and paths, and push over footpaths.
        assert(BikeType.pab.walks(.footway) && !BikeType.pab.walks([]) && !BikeType.regular.walks(.footway), "only a PAB walks footpaths")
        assert(!BikeType.tricycle.allowed(.barrier, cls: 0) && !BikeType.tricycle.allowed(.narrow, cls: 1), "tricycle: no barriers or narrow paths")
        assert(BikeType.regular.allowed([.footway, .barrier, .narrow], cls: 6), "a bicycle may use everything in the graph")
        assert(Interest.food.personaTags == ["food"] && Interest.food.categories == ["hawker"], "food maps to hawker")
        let named = Interest.allCases.reduce(into: Set<String>()) { $0.formUnion($1.categories) }
        assert(named.isSubset(of: Discovery.leisureCategories), "every interest category is a leisure category")
        for tag in ["nature", "food", "architecture", "heritage", "wildlife"] {
            assert(Interest.allCases.filter { $0.personaTags.contains(tag) }.count == 1, "\(tag) maps from one interest")
        }

        // Level from real rides: five usable rides re-estimate the chosen level.
        func sample(_ km: Double, _ kmh: Double, count: Int) -> ([Double], [Double]) {
            let seconds = km * 1000 * 3.6 / kmh
            return (Array(repeating: km * 1000, count: count),
                    Array(repeating: seconds, count: count))
        }
        let four = sample(8, 12, count: 4)
        assert(RiderLevel.estimated(distances: four.0, movingSeconds: four.1) == nil,
               "fewer than five rides keeps the chosen level")
        let beginner = sample(8, 12, count: 5)
        assert(RiderLevel.estimated(distances: beginner.0, movingSeconds: beginner.1) == .beginner,
               "five short, slow rides estimate beginner")
        let strong = sample(35, 18, count: 5)
        assert(RiderLevel.estimated(distances: strong.0, movingSeconds: strong.1) == .strong,
               "five long rides estimate strong even at a moderate speed")
        let regular = sample(15, 18, count: 5)
        assert(RiderLevel.estimated(distances: regular.0, movingSeconds: regular.1) == .regular,
               "five mid-distance, mid-pace rides estimate regular")
        let paused = RiderLevel.estimated(distances: [8_000] + beginner.0,
                                          movingSeconds: [0] + beginner.1)
        assert(paused == .beginner, "a ride with zero moving seconds is skipped, not divided by")
    }
}
