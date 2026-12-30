//
//  NoBike.swift
//  cyclingskibidi
//
//  Ways with no bikes at all (spec 6a): expressways and their slip roads, bicycle=no
//  ways and steps, from the bundled nobike.json (scripts/map/nobike.py). The road
//  network never routes on them; this catches the one thing that can: a straight
//  fallback leg drawn across one. Their entrances feed the off-route alarm.
//

import Foundation
import CoreLocation

nonisolated struct NoBikeLine: Sendable {
    let kind: String          // "expressway" | "nobike" | "steps"
    let name: String
    let pts: [Coord]
    /// minLat, maxLat, minLon, maxLon: the bbox prefilter for crossings.
    let box: (Double, Double, Double, Double)

    init(kind: String, name: String, pts: [Coord]) {
        self.kind = kind; self.name = name; self.pts = pts
        box = (pts.map(\.lat).min() ?? 0, pts.map(\.lat).max() ?? 0, pts.map(\.lon).min() ?? 0, pts.map(\.lon).max() ?? 0)
    }
}

nonisolated struct NoBikeEntrance: Sendable {
    let kind: String
    let name: String
    let lat, lon: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    /// Stable key for "It's not there" silencing.
    var key: String { "\(lat)|\(lon)" }
}

nonisolated enum NoBike {
    private static let bundle: (lines: [NoBikeLine], entrances: [NoBikeEntrance]) = {
        struct File: Decodable {
            struct L: Decodable { let kind, name: String; let pts: [[Double]] }
            struct E: Decodable { let kind, name: String; let lat, lon: Double }
            let lines: [L]; let entrances: [E]
        }
        guard let url = Bundle.main.url(forResource: "nobike", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return ([], []) }
        return (file.lines.map { NoBikeLine(kind: $0.kind, name: $0.name, pts: $0.pts.map { Coord(lat: $0[0], lon: $0[1]) }) },
                file.entrances.map { NoBikeEntrance(kind: $0.kind, name: $0.name, lat: $0.lat, lon: $0.lon) })
    }()

    static var lines: [NoBikeLine] { bundle.lines }
    static var entrances: [NoBikeEntrance] { bundle.entrances }

    private static let overlapTolerance = 1.0   // metres

    /// Merge nearby warnings, but retain each distinct expressway crossing for reroutes.
    static func crossings(of leg: [Coord], lines: [NoBikeLine] = NoBike.lines) -> [Coord] {
        var out: [Coord] = []
        for (a, b) in zip(leg, leg.dropFirst()) {
            let pad = overlapTolerance / 111_000   // Singapore, either axis
            let lo = (min(a.lat, b.lat) - pad, max(a.lat, b.lat) + pad, min(a.lon, b.lon) - pad, max(a.lon, b.lon) + pad)
            for line in lines where line.box.0 <= lo.1 && line.box.1 >= lo.0 && line.box.2 <= lo.3 && line.box.3 >= lo.2 {
                for (c, d) in zip(line.pts, line.pts.dropFirst()) {
                    guard let x = intersection(a, b, c, d, includeOverlap: true) else { continue }
                    let merge = line.kind == "expressway" ? 0.01 : 30.0
                    if !out.contains(where: { Geo.distance($0.cl, x.cl) < merge }) { out.append(x) }
                }
            }
        }
        return out
    }

    /// Crossings of the straight pieces only: a 2-point segment is a straight fallback leg;
    /// a longer one is a road leg whose first and last pieces are the straight connectors
    /// from the pins to the network (RoadGraph snaps up to 500 m). Its middle is real network,
    /// which crosses expressways on bridges and in underpasses, and is never tested.
    static func crossings(inOffSegments segments: [[Coord]], lines: [NoBikeLine] = NoBike.lines) -> [Coord] {
        segments.flatMap { seg -> [Coord] in
            guard seg.count > 2 else { return crossings(of: seg, lines: lines) }
            return crossings(of: Array(seg.prefix(2)), lines: lines) + crossings(of: Array(seg.suffix(2)), lines: lines)
        }
    }

    /// One per place, for showing: both carriageways of an expressway are one crossing to a rider.
    static func merged(_ crossings: [Coord]) -> [Coord] {
        crossings.reduce(into: []) { out, x in if !out.contains(where: { Geo.distance($0.cl, x.cl) < 30 }) { out.append(x) } }
    }

    /// A nearby accepted warning only covers an expressway at the same place on that road.
    static func sharedCrossings(_ crossings: [Coord], accepted: [Coord], lines: [NoBikeLine] = NoBike.lines) -> Bool {
        crossings.allSatisfy { point in
            let nearby = accepted.filter { Geo.distance($0.cl, point.cl) <= 30 }
            guard !nearby.isEmpty else { return false }
            let pad = overlapTolerance / 111_000
            for road in lines where road.kind == "expressway" {
                guard road.box.0 - pad <= point.lat, road.box.1 + pad >= point.lat,
                      road.box.2 - pad <= point.lon, road.box.3 + pad >= point.lon else { continue }
                let line = road.pts.map(\.cl), cum = Geo.cumulative(line)
                func onRoad(_ p: Coord) -> Bool {
                    (Geo.snap(p.cl, to: line, cumulative: cum)?.lateral ?? .infinity) <= overlapTolerance
                }
                if onRoad(point), !nearby.contains(where: onRoad) { return false }
            }
            return true
        }
    }

    /// What a crossing on `polyline` is, for the route sheet: the no-bike line it crosses,
    /// how far along the route it is, and the length of the straight leg it's on.
    static func describe(_ crossing: Coord, on line: [CLLocationCoordinate2D], cumulative cum: [Double],
                         lines: [NoBikeLine] = NoBike.lines) -> (line: NoBikeLine?, along: Double, legLength: Double) {
        let pad = 0.0005
        let hit = lines.lazy.filter { $0.box.0 - pad <= crossing.lat && $0.box.1 + pad >= crossing.lat && $0.box.2 - pad <= crossing.lon && $0.box.3 + pad >= crossing.lon }
            .map { l -> (NoBikeLine, Double) in
                let cl = l.pts.map(\.cl)
                return (l, Geo.snap(crossing.cl, to: cl, cumulative: Geo.cumulative(cl))?.lateral ?? .infinity)
            }
            .min { $0.1 < $1.1 }?.0
        guard let s = Geo.snap(crossing.cl, to: line, cumulative: cum), line.indices.contains(s.index + 1) else { return (hit, 0, 0) }
        return (hit, s.along, Geo.distance(line[s.index], line[s.index + 1]))
    }

    /// Singapore's expressways have official short codes; the full names wrap or cut off in cards.
    private static let shortNames: [String: String] = [
        "Ayer Rajah Expressway": "AYE",
        "Pan Island Expressway": "PIE", "Pan-Island Expressway": "PIE",
        "Tampines Expressway": "TPE",
        "Bukit Timah Expressway": "BKE",
        "Central Expressway": "CTE",
        "Kranji Expressway": "KJE",
        "Seletar Expressway": "SLE",
        "Kallang Paya Lebar Expressway": "KPE", "Kallang-Paya Lebar Expressway": "KPE",
        "Marina Coastal Expressway": "MCE", "Marina Costal Expressway": "MCE",
        "East Coast Parkway": "ECP"
    ]
    /// Display name for a no-bike way: an expressway code, or the OSM name unchanged.
    static func shortName(_ name: String) -> String { shortNames[name] ?? name }

    /// The Kit card's line for a crossing (Figma v3 · 13), by what was crossed.
    static func cardText(_ d: (line: NoBikeLine?, along: Double, legLength: Double)) -> String {
        let n = Int(d.legLength.rounded()), name = shortName(d.line?.name ?? "")
        switch d.line?.kind {
        case "steps": return "No bike path for \(n) m, and there are steps on the way. Carry your bike, or move your end point."
        case "nobike": return "No bike path for \(n) m near \(name.isEmpty ? "a way" : name) where bikes aren't allowed. Walk the footpath, or move your end point."
        default: return "No bike path for \(n) m near \(name.isEmpty ? "an expressway" : name), and the road beside it is an expressway. Walk the footpath, or move your end point."
        }
    }

    /// Only no-bike warnings count riding along a way. Hazard crossings require crossing it.
    static func intersection(_ a: Coord, _ b: Coord, _ c: Coord, _ d: Coord, includeOverlap: Bool = false) -> Coord? {
        let k = cos(a.lat * .pi / 180) * 111_195, m = 111_195.0
        func xy(_ p: Coord) -> (Double, Double) { ((p.lon - a.lon) * k, (p.lat - a.lat) * m) }
        let (bx, by) = xy(b), (cx, cy) = xy(c), (dx, dy) = xy(d)
        let den = bx * (dy - cy) - by * (dx - cx)
        if includeOverlap {
            let length = hypot(bx, by)
            // Scale the parallel test by both lengths to allow for coordinate rounding.
            if abs(den) <= 1e-8 * length * hypot(dx - cx, dy - cy) {
                guard length > 0, abs(bx * cy - by * cx) <= overlapTolerance * length else { return nil }
                let s = (bx * cx + by * cy) / length, e = (bx * dx + by * dy) / length
                let start = max(0, min(s, e)), end = min(length, max(s, e))
                guard end - start > 1e-6 else { return nil }   // a shared endpoint alone is fine
                let t = (start + end) / (2 * length)
                return Coord(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t)
            }
        }
        guard abs(den) > 1e-9 else { return nil }
        let t = (cx * (dy - cy) - cy * (dx - cx)) / den
        let u = (cx * by - cy * bx) / den
        guard (0...1).contains(t), (0...1).contains(u) else { return nil }
        return Coord(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t)
    }

    /// The walk-your-bike stretches a line passes through, for the gold rows: the chord
    /// of each circle the line crosses, measured along the line.
    static func walkStretches(on polyline: [Coord], walk: [NoGoCircle], names: [String]) -> [(name: String, along: Double, length: Double)] {
        let line = polyline.map(\.cl), cum = Geo.cumulative(line)
        guard line.count >= 2, let total = cum.last else { return [] }
        return zip(walk, names).compactMap { circle, name in
            guard let s = Geo.snap(circle.coord.cl, to: line, cumulative: cum), s.lateral <= circle.radiusMeters else { return nil }
            let half = (circle.radiusMeters * circle.radiusMeters - s.lateral * s.lateral).squareRoot()
            let start = max(0, s.along - half), end = min(total, s.along + half)
            return (name, start, end - start)
        }
        .sorted { $0.along < $1.along }
    }

    static func selfCheck() {
        // A toy expressway running north-south at lon 103.800.
        let toy = [NoBikeLine(kind: "expressway", name: "Toy Expressway",
                              pts: [Coord(lat: 1.300, lon: 103.800), Coord(lat: 1.310, lon: 103.800)])]
        let across = [Coord(lat: 1.305, lon: 103.798), Coord(lat: 1.305, lon: 103.802)]
        let hit = crossings(of: across, lines: toy)
        assert(hit.count == 1 && Geo.distance(hit[0].cl, .init(latitude: 1.305, longitude: 103.800)) < 1,
               "a straight leg across an expressway must cross it once, at the true point: \(hit)")
        let m20 = 20 / (111_195 * cos(1.305 * .pi / 180))
        assert(crossings(of: [Coord(lat: 1.301, lon: 103.800 + m20), Coord(lat: 1.309, lon: 103.800 + m20)], lines: toy).isEmpty,
               "a leg parallel 20 m away must not cross")
        let m5 = 5 / (111_195 * cos(1.305 * .pi / 180))
        let along = [Coord(lat: 1.311, lon: 103.800), Coord(lat: 1.309, lon: 103.800)]
        let overlap = crossings(of: along, lines: toy)
        assert(overlap.count == 1 && abs(overlap[0].lat - 1.3095) < 1e-8, "mark the middle of a reversed partial overlap")
        assert(intersection(along[0], along[1], toy[0].pts[0], toy[0].pts[1]) == nil, "riding along a road isn't a hazard crossing")
        assert(crossings(of: [toy[0].pts[1], along[0]], lines: toy).isEmpty, "sharing one endpoint is not an overlap")
        let beside = along.map { Coord(lat: $0.lat, lon: $0.lon + m5) }
        assert(intersection(beside[0], beside[1], toy[0].pts[0], toy[0].pts[1], includeOverlap: true) == nil,
               "a parallel path 5 m away is legal")
        assert(crossings(of: [Coord(lat: 1.305, lon: 103.798), Coord(lat: 1.305, lon: 103.800 - m5)], lines: toy).isEmpty,
               "a leg ending 5 m short must not cross")

        // Only straight legs are tested: a 40-point network leg across the same line is a bridge.
        let road = (0..<40).map { Coord(lat: 1.306, lon: 103.798 + Double($0) * 0.0001) }
        assert(crossings(inOffSegments: [across, road], lines: toy).count == 1, "only the 2-point straight leg may be flagged")
        // A road leg whose straight connector from the pin crosses: flagged.
        let connector = [Coord(lat: 1.307, lon: 103.7995), Coord(lat: 1.307, lon: 103.8005)] + (1..<20).map { Coord(lat: 1.307 + Double($0) * 0.0001, lon: 103.8005) }
        assert(crossings(inOffSegments: [connector], lines: toy).count == 1, "a pin-to-network connector across a no-bike way must be flagged")
        // Through a shared vertex of two pieces: one crossing, not two.
        let kinked = [NoBikeLine(kind: "expressway", name: "K", pts: [Coord(lat: 1.300, lon: 103.800), Coord(lat: 1.305, lon: 103.800), Coord(lat: 1.310, lon: 103.800)])]
        assert(crossings(of: across, lines: kinked).count == 1, "a leg through a shared vertex is one crossing")
        assert(cardText((toy[0], 0, 120)).contains("Toy Expressway") && cardText((NoBikeLine(kind: "steps", name: "", pts: toy[0].pts), 0, 80)).contains("steps"),
               "the card names what was crossed")
        assert(shortName("Ayer Rajah Expressway") == "AYE" && shortName("Pan-Island Expressway") == "PIE"
               && shortName("Tampines Expressway") == "TPE" && shortName("Jalan Bahar") == "Jalan Bahar",
               "expressways show their short codes; other ways keep their names")
        assert(crossings(inOffSegments: [], lines: toy).isEmpty)

        // Real data: the bundled lines know the Pan-Island Expressway, and a straight leg
        // across it near Toa Payoh (about 400 m, either side) crosses it.
        assert(lines.contains { $0.name == "Pan-Island Expressway" }, "nobike.json must hold the Pan-Island Expressway")
        let toaPayoh = [Coord(lat: 1.3283, lon: 103.8466), Coord(lat: 1.3318, lon: 103.8466)]
        assert(!crossings(of: toaPayoh).isEmpty, "a straight leg across the PIE at Toa Payoh must be flagged")
        let kedidi = [Coord(lat: 1.421368, lon: 103.692574), Coord(lat: 1.421710, lon: 103.692684)]
        assert(crossings(inOffSegments: [kedidi]).count == 1, "a straight fallback along Jalan Kedidi must be flagged")

        // Walk stretches: a 50 m circle on the line is about 100 m of walking at its offset.
        let east = [Coord(lat: 1.300, lon: 103.800), Coord(lat: 1.300, lon: 103.810)]
        let c = NoGoCircle(coord: Coord(lat: 1.300, lon: 103.805), radiusMeters: 50)
        let w = walkStretches(on: east, walk: [c], names: ["Toy Bridge"])
        let mid = Geo.distance(east[0].cl, c.coord.cl)
        assert(w.count == 1 && abs(w[0].length - 100) < 2 && abs(w[0].along - (mid - 50)) < 2 && w[0].name == "Toy Bridge",
               "a walk circle on the line should be ~100 m at its offset: \(w)")
        let far = NoGoCircle(coord: Coord(lat: 1.300 + 200 / 111_195, lon: 103.805), radiusMeters: 50)
        assert(walkStretches(on: east, walk: [far], names: ["Far"]).isEmpty, "a circle 200 m off the line is no walk stretch")
    }
}
