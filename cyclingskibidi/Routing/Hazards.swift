//
//  Hazards.swift
//  cyclingskibidi
//
//  Hazards every rider meets, bundled from OSM (scripts/map/hazards.py): dismount
//  points and busy crossings without lights. Looked up live against whatever line
//  is being ridden, so old routes get them too. Offline.
//

import Foundation
import CoreLocation

nonisolated struct Hazard: Sendable, Equatable {
    enum Kind: String, Sendable, Decodable { case dismount, crossing }
    let kind: Kind
    let name: String
    let coord: Coord
    /// Crossings only: the road around each crossing node (back, node, on).
    let roads: [[Coord]]

    /// Stable key for "It's not there".
    var key: String { "bundled:\(kind.rawValue):\(coord.lat),\(coord.lon)" }

    /// Kit's line, roads spelled out as OSM has them.
    var title: String {
        switch kind {
        case .dismount: name.isEmpty ? "Dismount ahead" : "Dismount: \(name)"
        case .crossing: name.isEmpty ? "Busy crossing ahead: no lights" : "Busy crossing ahead: no lights at \(name)"
        }
    }
}

nonisolated enum Hazards {
    /// A dismount point counts within this far of the line.
    static let lateral = 15.0
    /// At most one warning of each kind per this many metres of route (a town centre is full of crossings).
    static let spacing = 300.0

    static func decode(_ data: Data) -> [Hazard] {
        struct File: Decodable {
            struct P: Decodable { let kind: String; let name: String; let lat, lon: Double; let roads: [[[Double]]]? }
            let points: [P]
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.points.compactMap { p in   // a kind a newer file adds drops only itself
            Hazard.Kind(rawValue: p.kind).map {
                Hazard(kind: $0, name: p.name, coord: Coord(lat: p.lat, lon: p.lon),
                       roads: (p.roads ?? []).map { $0.map { Coord(lat: $0[0], lon: $0[1]) } })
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

    /// The hazards this line meets, in route order, with where along it and the point on it:
    /// a dismount point within `lateral` m, a crossing only where the line crosses its road
    /// (riding beside or along the road doesn't count). Thinned to one per kind per `spacing` m.
    static func along(_ line: [CLLocationCoordinate2D], cumulative cum: [Double],
                      in hazards: [Hazard] = bundled()) -> [(hazard: Hazard, along: Double, at: Coord)] {
        guard line.count >= 2, cum.count == line.count,
              let la0 = line.map(\.latitude).min(), let la1 = line.map(\.latitude).max(),
              let lo0 = line.map(\.longitude).min(), let lo1 = line.map(\.longitude).max() else { return [] }
        let pad = 40 / PCNGraph.metresPerDegree
        let pts = line.map { Coord($0) }
        var found: [(hazard: Hazard, along: Double, at: Coord)] = []
        for h in hazards where (la0 - pad...la1 + pad).contains(h.coord.lat) && (lo0 - pad...lo1 + pad).contains(h.coord.lon) {
            switch h.kind {
            case .dismount:
                if let s = Geo.snap(h.coord.cl, to: line, cumulative: cum), s.lateral <= lateral {
                    found.append((h, s.along, Coord(s.coordinate)))
                }
            case .crossing:
                let box = (h.coord.lat - pad...h.coord.lat + pad, h.coord.lon - pad...h.coord.lon + pad)
                first: for i in 0..<(pts.count - 1) {
                    let a = pts[i], b = pts[i + 1]
                    guard box.0.overlaps(min(a.lat, b.lat)...max(a.lat, b.lat)),
                          box.1.overlaps(min(a.lon, b.lon)...max(a.lon, b.lon)) else { continue }
                    for road in h.roads {
                        for (c, d) in zip(road, road.dropFirst()) {
                            if let x = NoBike.intersection(a, b, c, d) {
                                found.append((h, cum[i] + Geo.distance(a.cl, x.cl), x))
                                break first   // the first time the line crosses it
                            }
                        }
                    }
                }
            }
        }
        found.sort { $0.along < $1.along }
        var last: [Hazard.Kind: Double] = [:]
        return found.filter { f in
            if let l = last[f.hazard.kind], f.along - l < spacing { return false }
            last[f.hazard.kind] = f.along
            return true
        }
    }

    /// Kit's brief line: "2 dismount points and 3 busy crossings on this route".
    static func briefLine(_ found: [Hazard]) -> String? {
        let d = found.filter { $0.kind == .dismount }.count, c = found.filter { $0.kind == .crossing }.count
        let parts = [d > 0 ? "\(d) dismount point\(d == 1 ? "" : "s")" : nil, c > 0 ? "\(c) busy crossing\(c == 1 ? "" : "s")" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " and ") + " on this route"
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
    }
}
