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

    /// ponytail: starting estimates, to be tuned from recorded rides.
    var paceFactor: Double {
        switch self {
        case .beginner: 0.85
        case .regular: 1
        case .strong: 1.15
        }
    }

    var restDistance: String {
        switch self {
        case .beginner: "5–7 km"
        case .regular: "10–15 km"
        case .strong: "15–20 km"
        }
    }

    /// The line under the level picker (Figma v3 · 01).
    var detail: String {
        "\(label): On longer rides outside Fast mode, I’ll look for a rest stop every \(restDistance). After 5 rides I’ll adjust for your pace."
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

    /// Use the rider’s answer until five usable rides after it establish a new pace.
    @MainActor
    static func effective(profile: RiderProfile, rides: [Ride]) -> RiderLevel {
        let cutoff = profile.levelAnsweredAt ?? .distantPast
        let newestFirst = rides.filter { $0.startedAt > cutoff }.sorted { $0.startedAt > $1.startedAt }
        return estimated(distances: newestFirst.map(\.distanceMeters),
                         movingSeconds: newestFirst.map(\.movingSeconds)) ?? profile.level
    }
}

nonisolated struct RiderProfile: Codable, Equatable, Sendable {
    var likes: Set<Interest> = []
    private var contextsByDay: [String: Set<RideContext>] = [:]
    var level: RiderLevel = .regular
    var levelAnsweredAt: Date?
    var weights: [String: Double] = [:]   // learned, per category (Kit learning)
    var fallSensitivity: FallSensitivity = .normal
    var bike: BikeType = .regular

    init(likes: Set<Interest> = [], today: Set<RideContext> = [], level: RiderLevel = .regular,
         weights: [String: Double] = [:]) {
        self.likes = likes
        self.level = level
        self.weights = weights
        if !today.isEmpty { self.today = today }
    }

    var today: Set<RideContext> {
        get { contexts(on: Closures.now) }
        set { setToday(newValue, now: Closures.now) }
    }

    private mutating func setToday(_ answer: Set<RideContext>, now: Date) {
        contextsByDay[Closures.dayString(now)] = answer.isEmpty ? nil : answer
    }

    private func contexts(on date: Date) -> Set<RideContext> {
        contextsByDay[Closures.dayString(date)] ?? []
    }

    func contextSummary(on date: Date) -> String? {
        let answer = contexts(on: date)
        return answer.isEmpty ? nil : RideContext.allCases.filter(answer.contains).map(\.label).joined(separator: ", ")
    }

    func hasEarlierDays(before date: Date) -> Bool {
        let day = Closures.dayString(date)
        return contextsByDay.keys.contains { $0 < day }
    }

    func earlierDays(before date: Date) -> [String] {
        let day = Closures.dayString(date)
        return contextsByDay.keys.filter { $0 < day }.sorted(by: >)
    }

    static let storageKey = "riderProfile"

    /// The saved profile, for code outside a view's @AppStorage.
    static var stored: RiderProfile {
        UserDefaults.standard.string(forKey: storageKey).flatMap(decode) ?? RiderProfile()
    }

    static func decode(_ raw: String) -> RiderProfile? {
        try? JSONDecoder().decode(RiderProfile.self, from: Data(raw.utf8))
    }

    var encoded: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }
}

nonisolated extension RiderProfile {
    /// Old profiles have no fall sensitivity: decode it with a default rather
    /// than failing the whole profile.
    enum CodingKeys: String, CodingKey {
        case likes, contextsByDay, level, levelAnsweredAt, weights, fallSensitivity, bike
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(likes.map(\.rawValue).sorted(), forKey: .likes)
        try c.encode(contextsByDay.mapValues { $0.map(\.rawValue).sorted() }, forKey: .contextsByDay)
        try c.encode(level, forKey: .level)
        try c.encodeIfPresent(levelAnsweredAt, forKey: .levelAnsweredAt)
        try c.encode(weights, forKey: .weights)
        try c.encode(fallSensitivity, forKey: .fallSensitivity)
        try c.encode(bike, forKey: .bike)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        likes = try c.decodeIfPresent(Set<Interest>.self, forKey: .likes) ?? []
        // Skip bad entries individually, including values that aren't strings.
        struct Answer: Decodable {
            var values: Set<RideContext> = []
            init(from decoder: Decoder) throws {
                guard var items = try? decoder.unkeyedContainer() else { return }
                while !items.isAtEnd {
                    let item = try items.superDecoder()
                    if let value = try? RideContext(from: item) { values.insert(value) }
                }
            }
        }
        if let days = try? c.decode([String: Answer].self, forKey: .contextsByDay) {
            contextsByDay = days.mapValues(\.values).filter { !$0.value.isEmpty }
        }
        level = try c.decodeIfPresent(RiderLevel.self, forKey: .level) ?? .regular
        levelAnsweredAt = try c.decodeIfPresent(Date.self, forKey: .levelAnsweredAt)
        weights = try c.decodeIfPresent([String: Double].self, forKey: .weights) ?? [:]
        fallSensitivity = try c.decodeIfPresent(FallSensitivity.self, forKey: .fallSensitivity) ?? .normal
        // A bike type this version doesn't know (e-scooters were dropped) reads as a bicycle.
        bike = (try? c.decodeIfPresent(BikeType.self, forKey: .bike)) ?? .regular
    }

    #if DEBUG
    @MainActor
    static func selfCheck() {
        let midnight = Date(timeIntervalSince1970: 1_798_560_000) // 29 Dec 2026, 16:00 UTC
        let before = midnight.addingTimeInterval(-1)
        let tomorrow = midnight.addingTimeInterval(86_400)
        var days = RiderProfile(likes: [.nature, .food])
        days.setToday([.kids, .quiet], now: before)
        assert(!days.hasEarlierDays(before: before) && days.hasEarlierDays(before: midnight))
        assert(days.contexts(on: midnight).isEmpty && days.earlierDays(before: midnight) == ["2026-12-29"])
        days.setToday([.visiting], now: midnight)
        assert(days.contextSummary(on: before) == "With kids, Keep it quiet")
        assert(days.contexts(on: midnight) == [.visiting] && days.earlierDays(before: midnight) == ["2026-12-29"])
        assert(days.earlierDays(before: tomorrow) == ["2026-12-30", "2026-12-29"])
        assert(decode(days.encoded) == days && decode(days.encoded)?.encoded == days.encoded)
        days.setToday([], now: midnight)
        assert(days.contexts(on: midnight).isEmpty && days.earlierDays(before: tomorrow) == ["2026-12-29"])
        assert(days.contexts(on: before) == [.kids, .quiet])
        let mixed = decode(#"{"likes":["food"],"contextsByDay":{"2026-12-29":["kids","unknown",42,null,"quiet"],"2026-12-30":["unknown"]}}"#)
        assert(mixed?.likes == [.food] && mixed?.contexts(on: before) == [.kids, .quiet])
        assert(mixed?.earlierDays(before: tomorrow) == ["2026-12-29"])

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

        let answer = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func ride(_ day: Int, km: Double) -> Ride {
            let ride = Ride(startedAt: answer.addingTimeInterval(Double(day) * 86_400))
            ride.distanceMeters = km * 1000
            ride.movingSeconds = 3600
            return ride
        }
        let old = (1...5).map { ride(-$0, km: 32) }
        var replay = decode(#"{"level":"beginner"}"#)!
        assert(replay.levelAnsweredAt == nil && RiderLevel.effective(profile: replay, rides: old) == .strong,
               "profiles without an answer date still use existing rides")
        replay.levelAnsweredAt = answer
        assert(decode(replay.encoded) == replay, "the answer date survives a restart")
        assert(RiderLevel.effective(profile: replay, rides: old) == .beginner, "a new answer beats five fast rides")
        let later = (1...5).map { ride($0, km: 18) }
        assert(RiderLevel.effective(profile: replay, rides: old + [ride(0, km: 32)] + later.prefix(4)) == .beginner,
               "only rides started strictly after the answer count")
        assert(RiderLevel.effective(profile: replay, rides: old + later) == .regular,
               "five later rides set the pace on their own")
    }
    #endif
}
