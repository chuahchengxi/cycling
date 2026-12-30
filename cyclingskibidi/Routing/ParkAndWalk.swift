//
//  ParkAndWalk.swift
//  cyclingskibidi
//
//  A Ride-tab trip ends at the bike parking with the shortest walk to the place,
//  then walks to the door. Parking from BikeParking (LTA), walks on walk.bin. Offline.
//

import Foundation

/// The walk from the parking to the place, saved on the Route (`walkLegData`).
struct WalkLeg: Codable, Sendable {
    let parking: ParkingSpot
    let destination: Coord
    let destinationName: String
    let polyline: [Coord]
    let steps: [StoredStep]
    let distance: Double
    /// At 5 km/h, never under a minute.
    var minutes: Int { Self.minutes(distance) }
    static func minutes(_ metres: Double) -> Int { max(1, Int((metres / (5000 / 60)).rounded())) }

    /// "Park here: Hillview MRT A1 · 28 racks · covered", leaving out what DataMall doesn't say.
    var parkLine: String {
        var parts = ["Park here: \(parking.name)"]
        if let r = parking.racks, r > 0 { parts.append("\(r) rack\(r == 1 ? "" : "s")") }
        if parking.sheltered == true { parts.append("covered") }
        return parts.joined(separator: " · ")
    }
    var walkLine: String { "Lock up, then walk \(minutes) min to \(destinationName)." }
}

enum ParkAndWalk {
    /// Parking counts only this close to the place, straight line.
    static let searchRadius = 400.0
    /// Longer walks (a river or expressway between) mean riding to the door instead.
    static let maxWalk = 500.0
    static let maxCandidates = 8
    /// A walk this short means the place *is* the parking: ride straight to it.
    static let minWalk = 20.0
    /// Walks this close in length count as equal, so shelter then racks decide.
    static let tieMetres = 10.0

    /// The parking with the shortest walk to `destination`, or nil to ride to the door.
    /// `walk` is passed in so the checks can stub it; the app passes `RoadNetwork.walk`.
    static func choose(for destination: Coord, name: String, spots: [ParkingSpot]? = nil,
                       walk: (Coord, Coord) async -> [Coord]?) async -> WalkLeg? {
        // The bundle's first load is ~100 ms: never on the main actor.
        let all: [ParkingSpot]
        if let spots { all = spots } else { all = await Task.detached { BikeParking.bundled() }.value }
        let candidates = BikeParking.near(destination, within: searchRadius, in: all).prefix(maxCandidates)
        var best: (spot: ParkingSpot, line: [Coord], metres: Double)?
        for spot in candidates {
            guard let line = await walk(spot.coord, destination) else { continue }
            let metres = Geo.cumulative(line.coordinates).last ?? 0
            if metres < minWalk { return nil }
            guard metres <= maxWalk else { continue }
            if best == nil || better((spot, metres), than: (best!.spot, best!.metres)) { best = (spot, line, metres) }
        }
        guard let best else { return nil }
        var graph: RoadGraph?
        if spots == nil { graph = await RoadNetwork.walkGraph() }
        let steps = PCNRouting.steps(from: best.line, roads: graph)
        return WalkLeg(parking: best.spot, destination: destination, destinationName: name,
                       polyline: best.line, steps: steps, distance: best.metres)
    }

    /// Shorter walk first; within `tieMetres`, sheltered, then more racks.
    static func better(_ a: (spot: ParkingSpot, metres: Double), than b: (spot: ParkingSpot, metres: Double)) -> Bool {
        if abs(a.metres - b.metres) > tieMetres { return a.metres < b.metres }
        let sa = a.spot.sheltered == true, sb = b.spot.sheltered == true
        if sa != sb { return sa }
        return (a.spot.racks ?? 0) > (b.spot.racks ?? 0)
    }

    static func selfCheck() async {
        let m = 1 / PCNGraph.metresPerDegree, dest = Coord(lat: 1.30, lon: 103.80)
        func spot(_ name: String, north: Double, racks: Int? = nil, sheltered: Bool? = nil) -> ParkingSpot {
            ParkingSpot(name: name, lat: 1.30 + north * m, lon: 103.80, racks: racks, sheltered: sheltered)
        }
        /// A straight walk, stretched by `factor[name]` (a river in the way).
        func stub(_ factor: [String: Double] = [:], spots: [ParkingSpot]) -> (Coord, Coord) async -> [Coord]? {
            { a, b in
                let name = spots.first { $0.coord == a }?.name ?? ""
                let f = factor[name] ?? 1
                // Out past `a` and back: (f - 1)/2 of the gap each way, so the total is f × the gap.
                return [a, Coord(lat: a.lat + (a.lat - b.lat) * (f - 1) / 2, lon: a.lon), b]
            }
        }
        // Equal walks: shelter wins over racks.
        let three = [spot("open", north: 100, racks: 10, sheltered: false), spot("covered", north: 100, racks: 4, sheltered: true), spot("far", north: 300)]
        let leg = await choose(for: dest, name: "Cafe", spots: three, walk: stub(spots: three))
        assert(leg?.parking.name == "covered", "tie goes to shelter: \(String(describing: leg?.parking.name))")
        assert(leg?.parkLine == "Park here: covered · 4 racks · covered" && leg?.destinationName == "Cafe")
        // Across a river: 350 m away, a 900 m walk → ride to the door. (Review Focus 2)
        let river = [spot("across", north: 350)]
        let crossed = await choose(for: dest, name: "x", spots: river, walk: stub(["across": 900.0 / 350], spots: river))
        assert(crossed == nil, "a long walk round must lose to riding to the door")
        // The place is the parking. (Review Focus 1)
        let here = [spot("here", north: 2), spot("next", north: 60)]
        let atIt = await choose(for: dest, name: "x", spots: here, walk: stub(spots: here))
        assert(atIt == nil, "a 2 m walk means ride to it")
        // Too far to count at all.
        let outside = [spot("outside", north: 450)]
        let far = await choose(for: dest, name: "x", spots: outside, walk: stub(spots: outside))
        assert(far == nil, "450 m is outside the search")
        // No walk found (not connected) → next spot.
        let cut = [spot("island", north: 50), spot("ok", north: 150)]
        let viaOk = await choose(for: dest, name: "x", spots: cut, walk: { a, b in a == cut[0].coord ? nil : [a, b] })
        assert(viaOk?.parking.name == "ok")
        assert(WalkLeg.minutes(400) == 5 && WalkLeg.minutes(5) == 1)
        assert(WalkLeg(parking: spot("p", north: 0), destination: dest, destinationName: "x", polyline: [], steps: [], distance: 0).parkLine == "Park here: p",
               "missing racks and cover are left out")

        // Saved on the Route: old saves have none, and a re-plan keeps it. (Review Focus 5, 3)
        let route = Route(name: "t")
        assert(route.walkLeg == nil, "an old route has no walk leg")
        var plan = RoutePlan(); plan.polyline = [dest, dest]; plan.walk = leg
        let made = Route.make(name: "t", mode: .fast, waypoints: [dest, dest], plan: plan)
        assert(made.walkLeg?.parking.name == "covered", "the leg round-trips through walkLegData")
        made.apply(RoutePlan())
        assert(made.walkLeg?.parking.name == "covered", "apply leaves the walk leg alone")

        // Real data: something sensible near a busy place (Chinatown MRT).
        let t0 = Date.now
        if let real = await choose(for: Coord(lat: 1.2847, lon: 103.8443), name: "Chinatown", walk: RoadNetwork.walk) {
            assert(real.distance <= maxWalk && !real.steps.isEmpty)
            print("ParkAndWalk: \(real.parkLine), \(Int(real.distance)) m walk, \(Int(Date.now.timeIntervalSince(t0) * 1000)) ms")
        } else {
            assertionFailure("no parking with a walk near Chinatown MRT")
        }
    }
}
