//
//  Hazards.swift
//  cyclingskibidi
//
//  Hazards every rider meets, bundled (scripts/map/hazards.py): dismount points and
//  busy crossings without lights (OSM), overhead bridges, underpasses, school and silver
//  zones (LTA DataMall). Looked up live against whatever line is being ridden, so old
//  routes get them too. Offline.
//

import Foundation
import CoreLocation

nonisolated struct Hazard: Sendable, Equatable {
    enum Kind: String, Sendable, Decodable, CaseIterable { case dismount, crossing, bridge, underpass, schoolZone, silverZone }
    let kind: Kind
    let name: String
    let coord: Coord
    /// Crossings only: the road around each crossing node (back, node, on).
    let roads: [[Coord]]
    /// Bridges, underpasses and zones: their outline (rings, even-odd), which a route must run inside.
    var outline: [[Coord]] = []
    /// Bridges and underpasses: a wheel ramp on the stairs, a lift.
    var ramp = false, lift = false

    var isArea: Bool { !outline.isEmpty }
    /// Stairs with no ramp or lift: the rider carries the bike, so it's a dismount.
    var mustWalk: Bool { kind == .dismount || ((kind == .bridge || kind == .underpass) && !ramp && !lift) }
    /// How far inside an outline a route must run to meet it: a road under a bridge crosses only its width.
    var minInside: Double { kind == .schoolZone || kind == .silverZone ? 20 : 10 }

    /// Stable key for "It's not there".
    var key: String { "bundled:\(kind.rawValue):\(coord.lat),\(coord.lon)" }

    /// Kit's line, roads spelled out as OSM has them.
    var title: String {
        switch kind {
        case .dismount: name.isEmpty ? "Dismount ahead" : "Dismount: \(name)"
        case .crossing: name.isEmpty ? "Busy crossing ahead: no lights" : "Busy crossing ahead: no lights at \(name)"
        case .bridge, .underpass:
            "\(kind == .bridge ? "Overhead bridge" : "Underpass") ahead: " + (lift ? "lift" : ramp ? "wheel ramp on the stairs" : "stairs, carry your bike")
        case .schoolZone: "School zone: \(name). Slow down, children crossing."
        case .silverZone: "Silver zone: \(name). Slow down, elderly pedestrians."
        }
    }

    /// The line under the title when it's on screen.
    var rideDetail: String {
        switch kind {
        case .crossing: "Slow down and look both ways."
        case .schoolZone, .silverZone: "Watch for people crossing."
        default: mustWalk ? "Get off and walk your bike here." : "Wheel your bike through."
        }
    }

    /// "busy crossing", "school zone": for Kit's brief line.
    var noun: String {
        switch kind {
        case .dismount: "dismount point"
        case .crossing: "busy crossing"
        case .bridge: "overhead bridge"
        case .underpass: "underpass"
        case .schoolZone: "school zone"
        case .silverZone: "silver zone"
        }
    }

    /// Even-odd: inside an odd number of rings (a hole is a ring inside the outer one).
    func contains(_ p: Coord) -> Bool {
        var inside = false
        for ring in outline {
            for (a, b) in zip(ring, ring.dropFirst() + ring.prefix(1)) where (a.lat > p.lat) != (b.lat > p.lat)
                && p.lon < (b.lon - a.lon) * (p.lat - a.lat) / (b.lat - a.lat) + a.lon { inside.toggle() }
        }
        return inside
    }
}

nonisolated enum Hazards {
    /// A dismount point counts within this far of the line.
    static let lateral = 15.0
    /// At most one warning of each kind per this many metres of route (a town centre is full of crossings).
    static let spacing = 300.0
    /// Meeting the same hazard again within this much riding is still the same pass (both sides of a
    /// wide road, a wiggle in the path, a turnaround right beside it).
    static let samePass = 50.0

    /// One distance per pass: matches less than `gap` after the one before join it, the nearest to the hazard winning.
    static func merged(_ passes: [Geo.Snap], gap: Double = samePass) -> [Geo.Snap] {
        var out: [Geo.Snap] = [], last = -Double.infinity
        for s in passes {
            if s.along - last >= gap { out.append(s) } else if s.lateral < out[out.count - 1].lateral { out[out.count - 1] = s }
            last = s.along
        }
        return out
    }

    static func decode(_ data: Data) -> [Hazard] {
        struct File: Decodable {
            struct P: Decodable { let kind: String; let name: String; let lat, lon: Double; let roads: [[[Double]]]?
                                  let outline: [[[Double]]]?; let ramp: Bool?; let lift: Bool? }
            let points: [P]
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.points.compactMap { p in   // a kind a newer file adds drops only itself
            Hazard.Kind(rawValue: p.kind).map {
                Hazard(kind: $0, name: p.name, coord: Coord(lat: p.lat, lon: p.lon),
                       roads: (p.roads ?? []).map { $0.map { Coord(lat: $0[0], lon: $0[1]) } },
                       outline: (p.outline ?? []).map { $0.map { Coord(lat: $0[0], lon: $0[1]) } },
                       ramp: p.ramp ?? false, lift: p.lift ?? false)
            }
        }
    }

    private static let cached: [Hazard] = {
        guard let url = Bundle.main.url(forResource: "hazards", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }()
    static func bundled() -> [Hazard] { cached }

    /// Every unsignalled crossing node (the middle of each road line), for routing's crossing extra.
    static let crossingNodes: [Coord] = cached.filter { $0.kind == .crossing }.flatMap { $0.roads.compactMap { $0.count == 3 ? $0[1] : nil } }
    /// The same as 10 m circles, for the connector graph's endpoint test.
    static let crossingCircles: [NoGoCircle] = crossingNodes.map { NoGoCircle(coord: $0, radiusMeters: 10) }

    /// The hazards this line meets, once per pass (an out-and-back meets each one twice), in route order, with where along it and the point on it:
    /// a dismount point within `lateral` m, a crossing only where the line crosses its road
    /// (riding beside or along the road doesn't count), an area only where the line runs
    /// `minInside` m inside its outline (at the point it enters). Thinned to one per kind per `spacing` m.
    static func along(_ line: [CLLocationCoordinate2D], cumulative cum: [Double],
                      in hazards: [Hazard] = bundled()) -> [(hazard: Hazard, along: Double, at: Coord)] {
        guard line.count >= 2, cum.count == line.count,
              let la0 = line.map(\.latitude).min(), let la1 = line.map(\.latitude).max(),
              let lo0 = line.map(\.longitude).min(), let lo1 = line.map(\.longitude).max() else { return [] }
        let pad = 40 / PCNGraph.metresPerDegree
        let pts = line.map { Coord($0) }
        var found: [(hazard: Hazard, along: Double, at: Coord)] = []
        for h in hazards where h.isArea {
            let ring = h.outline.flatMap { $0 }
            guard let a0 = ring.map(\.lat).min(), let a1 = ring.map(\.lat).max(),
                  let o0 = ring.map(\.lon).min(), let o1 = ring.map(\.lon).max(),
                  (la0...la1).overlaps(a0...a1), (lo0...lo1).overlaps(o0...o1) else { continue }
            // Walk the line in ~2 m steps through the outline's box, adding up the length inside.
            // A zone's edge weaves along its streets, so leaving one briefly isn't a new visit.
            let gap = h.kind == .schoolZone || h.kind == .silverZone ? spacing : samePass
            var inside = 0.0, entry: (along: Double, at: Coord)?, lastInside = 0.0
            func close() {
                if inside >= h.minInside, let entry { found.append((h, entry.along, entry.at)) }
                inside = 0; entry = nil
            }
            for i in 0..<(pts.count - 1) {
                let a = pts[i], b = pts[i + 1], seg = cum[i + 1] - cum[i]
                guard (min(a.lat, b.lat)...max(a.lat, b.lat)).overlaps(a0...a1),
                      (min(a.lon, b.lon)...max(a.lon, b.lon)).overlaps(o0...o1), seg > 0 else { continue }
                let n = max(1, Int(seg / 2))
                for k in 0..<n {
                    let f = (Double(k) + 0.5) / Double(n)
                    let p = Coord(lat: a.lat + (b.lat - a.lat) * f, lon: a.lon + (b.lon - a.lon) * f)
                    guard h.contains(p) else { continue }
                    if entry != nil, cum[i] + seg * f - lastInside >= gap { close() }
                    lastInside = cum[i] + seg * f
                    inside += seg / Double(n)
                    if entry == nil { entry = (cum[i] + seg * f, p) }
                }
            }
            close()
        }
        for h in hazards where !h.isArea && (la0 - pad...la1 + pad).contains(h.coord.lat) && (lo0 - pad...lo1 + pad).contains(h.coord.lon) {
            switch h.kind {
            case .dismount:
                for s in merged(Geo.passes(h.coord.cl, of: line, cumulative: cum, lateral: lateral)) {
                    found.append((h, s.along, Coord(s.coordinate)))
                }
            case .crossing:
                let box = (h.coord.lat - pad...h.coord.lat + pad, h.coord.lon - pad...h.coord.lon + pad)
                var last = -Double.infinity
                for i in 0..<(pts.count - 1) {
                    let a = pts[i], b = pts[i + 1]
                    guard box.0.overlaps(min(a.lat, b.lat)...max(a.lat, b.lat)),
                          box.1.overlaps(min(a.lon, b.lon)...max(a.lon, b.lon)) else { continue }
                    let crossed = h.roads.flatMap { zip($0, $0.dropFirst()).compactMap { NoBike.intersection(a, b, $0, $1) } }
                    for (along, x) in crossed.map({ (cum[i] + Geo.distance(a.cl, $0.cl), $0) }).sorted(by: { $0.0 < $1.0 }) {
                        if along - last >= samePass { found.append((h, along, x)) }   // the first time each pass crosses it
                        last = along
                    }
                }
            default: break   // areas, above
            }
        }
        found.sort { $0.along < $1.along }
        var last: [Hazard.Kind: (along: Double, key: String)] = [:]
        return found.filter { f in
            // The way back past the one just warned about isn't a crowd of hazards: keep it.
            if let l = last[f.hazard.kind], f.along - l.along < spacing, l.key != f.hazard.key { return false }
            last[f.hazard.kind] = (f.along, f.hazard.key)
            return true
        }
    }

    /// Kit's brief line: "2 dismount points, 1 overhead bridge and 3 busy crossings on this route".
    static func briefLine(_ found: [Hazard]) -> String? {
        let parts = Hazard.Kind.allCases.compactMap { kind -> String? in
            let n = found.filter { $0.kind == kind }.count
            guard n > 0, let noun = found.first(where: { $0.kind == kind })?.noun else { return nil }
            return "\(n) \(noun)\(n == 1 ? "" : noun.hasSuffix("s") ? "es" : "s")"
        }
        guard let last = parts.last else { return nil }
        return (parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last) + " on this route"
    }

    static func selfCheck() {
        let m = 1 / PCNGraph.metresPerDegree
        // A line heading east along lat 1.300.
        let line = (0...20).map { CLLocationCoordinate2D(latitude: 1.300, longitude: 103.800 + Double($0) * 50 * m) }
        let cum = Geo.cumulative(line)
        func dismount(_ east: Double, _ north: Double, _ name: String = "") -> Hazard {
            Hazard(kind: .dismount, name: name, coord: Coord(lat: 1.300 + north * m, lon: 103.800 + east * m), roads: [])
        }
        // A road running north-south through `east`, or (parallel) east-west `north` metres off the line.
        func crossing(_ east: Double, northSouth: Bool = true, north: Double = 0) -> Hazard {
            let c = Coord(lat: 1.300 + north * m, lon: 103.800 + east * m)
            let road = northSouth ? [Coord(lat: c.lat - 25 * m, lon: c.lon), c, Coord(lat: c.lat + 25 * m, lon: c.lon)]
                                  : [Coord(lat: c.lat, lon: c.lon - 25 * m), c, Coord(lat: c.lat, lon: c.lon + 25 * m)]
            return Hazard(kind: .crossing, name: "Toy Road", coord: c, roads: [road])
        }
        let near = dismount(500, 10, "Toy Bridge"), far = dismount(100, 40)
        let a = along(line, cumulative: cum, in: [near, far])
        assert(a.count == 1 && a[0].hazard == near && abs(a[0].along - 500) < 2, "10 m off is kept, 40 m off dropped: \(a)")

        let across = crossing(800), beside = crossing(300, northSouth: false, north: 12)
        let b = along(line, cumulative: cum, in: [across, beside, near])
        assert(b.map(\.hazard) == [near, across] && abs(b[1].along - 800) < 2, "in route order; a parallel road beside the line isn't crossed: \(b.map(\.hazard.title))")
        // Two crossings 100 m apart warn once; 350 m apart, twice.
        assert(along(line, cumulative: cum, in: [crossing(200), crossing(300)]).count == 1, "one crossing warning per 300 m")
        assert(along(line, cumulative: cum, in: [crossing(200), crossing(550)]).count == 2)

        assert(briefLine([near, across, crossing(1)]) == "1 dismount point and 2 busy crossings on this route")
        assert(briefLine([]) == nil)
        assert(across.title == "Busy crossing ahead: no lights at Toy Road" && near.title == "Dismount: Toy Bridge")
        assert(bundled().contains { $0.kind == .crossing } && bundled().contains { $0.kind == .dismount }, "hazards.json missing or empty")

        // Areas: a bridge deck 40 m along the line (east-west), 4 m wide. Riding over it counts;
        // a road passing under it (north-south) is only 4 m inside, so it doesn't.
        func box(_ e0: Double, _ e1: Double, _ n0: Double, _ n1: Double) -> [[Coord]] {
            [[Coord(lat: 1.300 + n0 * m, lon: 103.800 + e0 * m), Coord(lat: 1.300 + n0 * m, lon: 103.800 + e1 * m),
              Coord(lat: 1.300 + n1 * m, lon: 103.800 + e1 * m), Coord(lat: 1.300 + n1 * m, lon: 103.800 + e0 * m)]]
        }
        let deck = Hazard(kind: .bridge, name: "", coord: Coord(lat: 1.3, lon: 103.8), roads: [], outline: box(600, 640, -2, 2))
        let over = along(line, cumulative: cum, in: [deck])
        assert(over.count == 1 && abs(over[0].along - 600) < 3 && over[0].hazard.mustWalk, "riding over a stairs-only bridge: \(over)")
        let under = Hazard(kind: .bridge, name: "", coord: Coord(lat: 1.3, lon: 103.8), roads: [], outline: box(700, 704, -20, 20))
        assert(along(line, cumulative: cum, in: [under]).isEmpty, "passing under a bridge isn't using it")
        var ramped = deck; ramped.ramp = true
        assert(!ramped.mustWalk && ramped.title == "Overhead bridge ahead: wheel ramp on the stairs")
        assert(deck.title == "Overhead bridge ahead: stairs, carry your bike")
        // A zone with a hole: inside the ring, not in the hole.
        let zone = Hazard(kind: .schoolZone, name: "Toy Primary School", coord: Coord(lat: 1.3, lon: 103.8), roads: [],
                          outline: box(0, 100, -50, 50) + box(40, 60, -10, 10))
        assert(zone.contains(Coord(lat: 1.3 + 30 * m, lon: 103.8 + 50 * m)) && !zone.contains(Coord(lat: 1.3, lon: 103.8 + 50 * m)))
        assert(along(line, cumulative: cum, in: [zone]).count == 1 && zone.title == "School zone: Toy Primary School. Slow down, children crossing.")
        assert(briefLine([near, deck, across, zone, zone]) == "1 dismount point, 1 busy crossing, 1 overhead bridge and 2 school zones on this route",
               briefLine([near, deck, across, zone, zone]) ?? "")
        assert(briefLine([Hazard(kind: .underpass, name: "", coord: deck.coord, roads: []), Hazard(kind: .underpass, name: "", coord: deck.coord, roads: [])]) == "2 underpasses on this route")

        // Out 1 km and back: each kind is met on the way out and again on the way back, the bridge 370 m before the turn.
        let back = line + line.reversed().dropFirst(), backCum = Geo.cumulative(back)
        for (h, want) in [(near, [500.0, 1500]), (across, [800, 1200]), (deck, [600, 1360]), (zone, [0, 1900])] {
            let got = along(back, cumulative: backCum, in: [h]).map(\.along)
            assert(got.count == 2 && abs(got[0] - want[0]) < 3 && abs(got[1] - want[1]) < 3, "\(h.title) out and back: \(got)")
        }
        assert(along(back, cumulative: backCum, in: [dismount(985, 5)]).count == 1, "right by the turnaround is one pass")
        assert(along(back, cumulative: backCum, in: [dismount(900, 5)]).count == 2, "100 m before the turnaround is two")
        let kinds = Set(bundled().map(\.kind))
        assert(kinds.isSuperset(of: [.bridge, .underpass, .schoolZone, .silverZone]), "hazards.json has no LTA areas: built without --datamall? \(kinds)")
    }
}
