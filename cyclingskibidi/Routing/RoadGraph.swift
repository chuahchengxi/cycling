//
//  RoadGraph.swift
//  cyclingskibidi
//
//  The bundled road network (scripts/map/roads.py): every cyclable OSM way in
//  Singapore as a compact directed graph. Fast mode routes on it end to end;
//  Moderate/Leisure use it for the legs that leave the connectors. Offline.
//

import Foundation

nonisolated struct RoadGraph: Sendable {
    enum Profile: Sendable {
        /// Quickest: roads are fine, pavements a little slower.
        case fast
        /// Off-connector legs: paths and quiet streets first, big roads only when forced.
        case quiet
        /// On foot (walk.bin): every class costs the same, covered edges get a small discount even in dry weather.
        case walk

        /// Cost per metre by class: cycleway, path, minor, tertiary, secondary, primary, trunk.
        /// ponytail: hand-set weights; tune against real rides.
        var factors: [Float] {
            switch self {
            case .fast:  return [1.0, 1.15, 1.0, 1.0, 1.0, 1.05, 1.2]
            case .quiet: return [1.0, 1.0, 1.15, 1.4, 1.7, 2.0, 3.0]
            case .walk:  return [1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0]
            }
        }
    }

    let lat, lon: [Int32]          // degrees * 1e6
    let first: [UInt32]            // CSR row starts, n + 1
    let to: [UInt32]
    let len: [UInt16]              // half-metres
    let cls: [UInt8]
    let flags: [EdgeFlags]
    private let surfaces: [UInt8]?
    private let cells: [Int64: [Int32]]
    /// Distinct neighbours per node, either direction (one-way streets count once).
    let degree: [UInt8]
    /// Nodes at a busy crossing with no lights (`markCrossings`): crossing the road there by
    /// path (rather than riding along it) costs `PCNGraph.crossingExtraMeters`.
    var crossings: Set<Int32> = []

    var nodeCount: Int { lat.count }
    static let cellDeg = 0.002
    /// Pushing a bike: about 5 km/h against ~18 riding.
    static let walkFactor: Float = 4     // ~220 m buckets for nearest-node lookups

    init?(data: Data, walking: Bool = false) {
        if data.prefix(4) == Data("RDG1".utf8) { assertionFailure("roads.bin is RDG1: rebuild it with scripts/map/roads.py") }
        guard data.count >= 12, data.prefix(4) == Data("RDG2".utf8) else { return nil }
        var off = 4
        func read<T>(_ count: Int) -> [T]? {
            let bytes = count * MemoryLayout<T>.stride
            guard off + bytes <= data.count else { return nil }
            defer { off += bytes }
            return [T](unsafeUninitializedCapacity: count) { buf, n in
                data.withUnsafeBytes { raw in
                    if bytes > 0 { memcpy(buf.baseAddress!, raw.baseAddress!.advanced(by: off), bytes) }
                }
                n = count
            }
        }
        guard let header: [UInt32] = read(2) else { return nil }
        let n = Int(header[0]), m = Int(header[1])
        guard let lat: [Int32] = read(n), let lon: [Int32] = read(n), let first: [UInt32] = read(n + 1),
              let to: [UInt32] = read(m), let len: [UInt16] = read(m), let cls: [UInt8] = read(m),
              let flags: [UInt8] = read(m) else { return nil }
        self.lat = lat; self.lon = lon; self.first = first; self.to = to; self.len = len; self.cls = cls
        if data.count - off == m + 4, data[off..<(off + 4)] == Data("SRF1".utf8) {
            off += 4
            surfaces = read(m)
        } else {
            surfaces = nil
        }
        // walk.bin uses bit 5 for roofs, roads.bin for LTA cycling paths.
        self.flags = flags.map { raw in
            var edge = EdgeFlags(rawValue: raw)
            if walking, edge.remove(.ltaCycling) != nil { edge.insert(.covered) }
            return edge
        }
        var cells: [Int64: [Int32]] = [:]
        for i in 0..<n { cells[Self.cell(Double(lat[i]) / 1e6, Double(lon[i]) / 1e6), default: []].append(Int32(i)) }
        self.cells = cells
        var degree = [UInt8](repeating: 0, count: n)
        for u in 0..<n {
            let row = Int(first[u])..<Int(first[u + 1])
            let neighbours = Set(row.map { to[$0] })
            degree[u] = UInt8(clamping: Int(degree[u]) + neighbours.count)
            // u -> v with no v -> u: one-way, so v gains u as a neighbour too.
            for neighbour in neighbours {
                let v = Int(neighbour)
                if degree[v] < .max, !(Int(first[v])..<Int(first[v + 1])).contains(where: { to[$0] == UInt32(u) }) { degree[v] += 1 }
            }
        }
        self.degree = degree
    }

    #if DEBUG
    func checkMaterials() {
        guard let surfaces else { return assertionFailure("roads.bin lacks surface metadata") }
        assert(surfaces.count == to.count && surfaces.contains(1) && surfaces.contains(2))
        assert(flags.contains { $0.contains(.covered) })
        for u in 0..<nodeCount {
            for edge in Int(first[u])..<Int(first[u+1]) where surfaces[edge] == 1 {
                let v = Int(to[edge])
                guard surfaceCode(u, v) == 1 else { continue }
                let line = [coord(u), coord(v)]
                let totals = RoutePathKind.distances(line, connectors: PCNGraph(polylines: []), roads: self)
                let length = Geo.distance(line[0].cl, line[1].cl)
                guard length > 0 else { continue }
                assert(totals.surfaces[.asphalt] == length && totals.paths.values.reduce(0,+) == length)
                return
            }
        }
        assertionFailure("missing asphalt edge")
    }
    #endif

    /// Flags of the edge u -> v, if there is one either way.
    func edgeFlags(_ u: Int, _ v: Int) -> EdgeFlags? {
        func find(_ a: Int, _ b: Int) -> EdgeFlags? {
            (Int(first[a])..<Int(first[a + 1])).first { to[$0] == UInt32(b) }.map { flags[$0] }
        }
        return find(u, v) ?? find(v, u)
    }

    /// Include the unsnapped ends in total distance, but count only known covered edges.
    func coveredShare(_ line: [Coord]) -> Double {
        let nodes = line.map { node(at: $0) }
        var total = 0.0, covered = 0.0
        for i in line.indices.dropFirst() {
            let length = Geo.distance(line[i - 1].cl, line[i].cl)
            total += length
            if let u = nodes[i - 1], let v = nodes[i], edgeFlags(u, v)?.contains(.covered) == true {
                covered += length
            }
        }
        return total > 0 ? covered / total : 0
    }

    /// The stretches of `line` this bike walks (consecutive road-node vertices joined by a walked
    /// edge). Merge runs under `join` metres apart and keep even the shortest footpaths.
    func walkedRuns(_ line: [Coord], bike: BikeType, join: Double = 50) -> [[Coord]] {
        guard bike == .pab, line.count >= 2 else { return [] }
        let nodes = line.map(node(at:))
        var runs: [[Coord]] = []
        for i in 1..<line.count {
            guard let u = nodes[i - 1], let v = nodes[i], let f = edgeFlags(u, v), bike.walks(f) else { continue }
            if let last = runs.last?.last, last == line[i - 1] { runs[runs.count - 1].append(line[i]) }
            else if let last = runs.last?.last, Geo.distance(last.cl, line[i - 1].cl) < join {
                runs[runs.count - 1] += [line[i - 1], line[i]]
            } else { runs.append([line[i - 1], line[i]]) }
        }
        return runs
    }

    /// Class of the edge u -> v (see roads.py), if there is one either way.
    func edgeClass(_ u: Int, _ v: Int) -> UInt8? {
        func find(_ a: Int, _ b: Int) -> UInt8? {
            (Int(first[a])..<Int(first[a + 1])).first { to[$0] == UInt32(b) }.map { cls[$0] }
        }
        return find(u, v) ?? find(v, u)
    }

    func surfaceCode(_ u: Int, _ v: Int) -> UInt8 {
        guard let surfaces else { return 0 }
        func find(_ a: Int, _ b: Int) -> UInt8? {
            (Int(first[a])..<Int(first[a + 1])).first { to[$0] == UInt32(b) }.map { surfaces[$0] }
        }
        return find(u, v) ?? find(v, u) ?? 0
    }

    private static func cell(_ la: Double, _ lo: Double) -> Int64 {
        Int64((la / cellDeg).rounded(.down)) << 32 | Int64((lo / cellDeg).rounded(.down)) & 0xffff_ffff
    }

    func coord(_ i: Int) -> Coord { Coord(lat: Double(lat[i]) / 1e6, lon: Double(lon[i]) / 1e6) }

    /// Nodes in the buckets overlapping a box of `radius` metres round `c`.
    private func candidates(near c: Coord, radius: Double) -> [Int32] {
        let r = radius / PCNGraph.metresPerDegree
        let la0 = Int64(((c.lat - r) / Self.cellDeg).rounded(.down)), la1 = Int64(((c.lat + r) / Self.cellDeg).rounded(.down))
        let lo0 = Int64(((c.lon - r) / Self.cellDeg).rounded(.down)), lo1 = Int64(((c.lon + r) / Self.cellDeg).rounded(.down))
        var out: [Int32] = []
        for a in la0...la1 { for b in lo0...lo1 { out += cells[a << 32 | b & 0xffff_ffff] ?? [] } }
        return out
    }

    /// The node at exactly this vertex (route vertices are node coords), if any.
    func node(at c: Coord) -> Int? {
        let la = Int32((c.lat * 1e6).rounded()), lo = Int32((c.lon * 1e6).rounded())
        return candidates(near: c, radius: 1).first { lat[Int($0)] == la && lon[Int($0)] == lo }.map(Int.init)
    }

    /// The nearest node within `radius` metres that this bike can leave by, if any.
    func nearest(_ c: Coord, radius: Double = 500, bike: BikeType = .regular) -> Int? {
        candidates(near: c, radius: radius)
            .filter { i in bike == .regular || (Int(first[Int(i)])..<Int(first[Int(i) + 1])).contains { allows(bike, $0) } }
            .map { (Int($0), Geo.distance(c.cl, coord(Int($0)).cl)) }
            .filter { $0.1 <= radius }
            .min { $0.1 < $1.1 }?.0
    }

    /// Mark the nodes within `radius` m of each crossing node (Hazards.crossingNodes).
    mutating func markCrossings(_ points: [Coord], radius: Double = 10) {
        for p in points {
            for i in candidates(near: p, radius: radius) where Geo.distance(p.cl, coord(Int(i)).cl) <= radius { crossings.insert(i) }
        }
    }

    /// Lit routing: an `unlit` way costs 3x, an untagged path 1.3x. Only ~10 % of ways carry `lit`, so
    /// untagged streets (cls >= 2) count as lit: Singapore's public roads are street-lit.
    /// ponytail: tag coverage is thin; a bundled streetlight layer would beat guessing by class.
    static func darkFactor(_ f: EdgeFlags, cls: UInt8) -> Float {
        f.contains(.unlit) ? 3 : f.contains(.lit) || cls >= 2 ? 1 : 1.3
    }

    private func allows(_ bike: BikeType, _ e: Int) -> Bool { bike.allowed(flags[e], cls: cls[e]) }

    /// Extra cost on entering a node inside a closure / walk-only zone (metres).
    private func penalties(closed: [NoGoCircle], walk: [NoGoCircle]) -> [Int32: Float] {
        var out: [Int32: Float] = [:]
        for (circles, cost) in [(walk, Float(PCNGraph.walkExtraMeters)), (closed, Float(PCNGraph.closedExtraMeters))] {
            for n in circles {
                for i in candidates(near: n.coord, radius: n.radiusMeters)
                where Geo.distance(n.coord.cl, coord(Int(i)).cl) <= n.radiusMeters {
                    out[i] = max(out[i] ?? 0, cost)
                }
            }
        }
        return out
    }

    /// A* from the node nearest `a` to the node nearest `b`; the line runs from
    /// `a` itself to `b` itself. nil when either end is off the network or the
    /// two aren't connected on ways `bike` may legally use.
    /// `scenic` nodes (with `scenicStrength` 0…1) make edges between two of them cheaper,
    /// as `PCNGraph.scenic` does; the heuristic is scaled to match.
    func route(_ a: Coord, _ b: Coord, profile: Profile, closed: [NoGoCircle] = [], walk: [NoGoCircle] = [],
               scenic: Set<Int32> = [], scenicStrength: Double = 0, bike: BikeType = .regular, lit: Bool = false,
               preferShelter: Bool = ShelterPreference.enabled) -> [Coord]? {
        guard let s = nearest(a, bike: bike), let t = nearest(b, bike: bike) else { return nil }
        if s == t { return [a, coord(s), b] }
        let pretty = scenic.isEmpty ? Float(1) : Float(1 - PCNGraph.maxScenicDiscount * min(max(scenicStrength, 0), 1))
        // PABs mostly ride on roads: paths cost a little more than any road below trunk.
        let factors = bike.prefersRoads ? [1.25, 1.3, 1.0, 1.0, 1.0, 1.05, 1.2] : profile.factors
        let coverFactor: Float = preferShelter ? 0.70 : (profile == .walk ? 0.85 : 1)
        let minFactor = (factors.min() ?? 1) * pretty * coverFactor
        let extra = penalties(closed: closed, walk: walk)
        let tl = Float(lat[t]) / 1e6, to0 = Float(lon[t]) / 1e6
        let kx = Float(cos(Double(tl) * .pi / 180) * PCNGraph.metresPerDegree), ky = Float(PCNGraph.metresPerDegree)
        func h(_ i: Int) -> Float {
            let dx = (Float(lon[i]) / 1e6 - to0) * kx, dy = (Float(lat[i]) / 1e6 - tl) * ky
            return (dx * dx + dy * dy).squareRoot() * minFactor
        }
        var g = [Float](repeating: .infinity, count: nodeCount)
        var prev = [Int32](repeating: -1, count: nodeCount)
        var heap = Heap()
        g[s] = 0
        heap.push(h(s), Int32(s))
        while let (f, u32) = heap.pop() {
            let u = Int(u32)
            if u == t { break }
            if f - h(u) > g[u] + 0.01 { continue }   // stale entry
            for e in Int(first[u])..<Int(first[u + 1]) where bike == .regular || allows(bike, e) {
                let v = Int(to[e])
                var w = Float(len[e]) / 2 * factors[Int(cls[e])]
                if coverFactor < 1 && flags[e].contains(.covered) { w *= coverFactor }
                if bike.walks(flags[e]) { w *= Self.walkFactor }
                if lit { w *= Self.darkFactor(flags[e], cls: cls[e]) }
                if pretty < 1, scenic.contains(u32), scenic.contains(Int32(v)) { w *= pretty }
                w += extra[Int32(v)] ?? 0
                // A path on or off a crossing node: half each way, so going straight over pays it all
                // and riding along the road pays nothing.
                if cls[e] <= 1, crossings.contains(u32) || crossings.contains(Int32(v)) { w += Float(PCNGraph.crossingExtraMeters) / 2 }
                if g[u] + w < g[v] {
                    g[v] = g[u] + w
                    prev[v] = u32
                    heap.push(g[v] + h(v), Int32(v))
                }
            }
        }
        guard g[t].isFinite else { return nil }
        var path: [Coord] = []
        var k = t
        while k != -1 { path.append(coord(k)); k = Int(prev[k]) }
        path.reverse()
        return [a] + path + [b]
    }

    /// Binary min-heap on (priority, node), lazy deletion.
    private struct Heap {
        private var items: [(Float, Int32)] = []
        mutating func push(_ p: Float, _ n: Int32) {
            items.append((p, n))
            var i = items.count - 1
            while i > 0 { let up = (i - 1) / 2; if items[up].0 <= items[i].0 { break }; items.swapAt(up, i); i = up }
        }
        mutating func pop() -> (Float, Int32)? {
            guard let top = items.first else { return nil }
            let last = items.removeLast()
            if !items.isEmpty {
                items[0] = last
                var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var m = i
                    if l < items.count, items[l].0 < items[m].0 { m = l }
                    if r < items.count, items[r].0 < items[m].0 { m = r }
                    if m == i { break }
                    items.swapAt(i, m); i = m
                }
            }
            return top
        }
    }
}

extension RoadGraph {
    /// A hand-built triangle: A–B is a footpath, A–C–B a road. A bicycle takes the footpath,
    /// a PAB goes round by road; with the road shut, the PAB walks the footpath.
    static func selfCheckBikes() {
        let pts: [(Int32, Int32)] = [(1_300_000, 103_800_000), (1_300_000, 103_801_000), (1_300_500, 103_800_500)]
        // (from, to, half-metres, cls, flags), sorted by from
        let edges: [(UInt32, UInt32, UInt16, UInt8, UInt8)] = [
            (0, 1, 222, 1, EdgeFlags.footway.rawValue), (0, 2, 157, 2, 0),
            (1, 0, 222, 1, EdgeFlags.footway.rawValue), (1, 2, 157, 2, 0),
            (2, 0, 157, 2, 0), (2, 1, 157, 2, 0)]
        var d = Data("RDG2".utf8)
        func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
        put([UInt32(3), UInt32(edges.count)])
        put(pts.map(\.0)); put(pts.map(\.1)); put([UInt32(0), 2, 4, 6])
        put(edges.map(\.1)); put(edges.map(\.2)); put(edges.map(\.3)); put(edges.map(\.4))
        guard let g = RoadGraph(data: d) else { return assertionFailure("toy RDG2 graph did not load") }
        let a = g.coord(0), b = g.coord(1), c = g.coord(2)
        assert(g.route(a, b, profile: .fast) == [a, a, b, b], "a bicycle takes the footpath")
        assert(g.route(a, b, profile: .fast, bike: .pab)?.contains(c) == true, "a PAB goes round the footpath by road")
        // A sheltered detour wins at 15% longer, but loses at 20%.
        func detour(_ half: UInt16) -> RoadGraph {
            var data = Data(d.dropLast(edges.count * 4))
            [UInt16(280), half, 280, half, half, half].withUnsafeBytes { data.append(contentsOf: $0) }
            data.append(contentsOf: edges.map { $0.3 })
            let roof = EdgeFlags.covered.rawValue
            data.append(contentsOf: [0, roof, 0, roof, roof, roof])
            return RoadGraph(data: data)!
        }
        let short = detour(161)
        assert(short.route(a, b, profile: .walk, preferShelter: false)?.contains(c) == true)
        let longer = detour(168)
        for profile in [Profile.fast, .quiet, .walk] {
            assert(longer.route(a, b, profile: profile, preferShelter: false)?.contains(c) == false)
            assert(longer.route(a, b, profile: profile, preferShelter: true)?.contains(c) == true)
        }
        assert(abs(short.coveredShare([a, c, Coord(lat: 1.301, lon: 103.801)]) - 0.5) < 0.001)
        let shut = NoGoCircle(coord: c, radiusMeters: 5)
        guard let pushed = g.route(a, b, profile: .fast, closed: [shut], bike: .pab) else { return assertionFailure("a PAB can push along a footpath") }
        assert(!pushed.contains(c) && g.walkedRuns(pushed, bike: .pab).count == 1, "the footpath is one walked stretch")
        assert(g.walkedRuns(pushed, bike: .regular).isEmpty, "a bicycle rides footpaths")
        assert(g.flags[0] == .footway && g.flags[1].isEmpty, "flags read back per edge")
    }

    /// A–B is an unlit path; A–C–B a lit one ~12 % longer. Lit routing takes the detour.
    static func selfCheckLit() {
        let pts: [(Int32, Int32)] = [(1_300_000, 103_800_000), (1_300_000, 103_801_000), (1_300_250, 103_800_500)]
        let c = pts.map { Coord(lat: Double($0.0) / 1e6, lon: Double($0.1) / 1e6) }
        let ways: [(Int, Int, EdgeFlags)] = [(0, 1, .unlit), (0, 2, .lit), (2, 1, .lit)]
        let edges = ways.flatMap { [($0.0, $0.1, $0.2), ($0.1, $0.0, $0.2)] }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        var first = [UInt32](repeating: 0, count: pts.count + 1)
        for e in edges { first[e.0 + 1] += 1 }
        for i in 0..<pts.count { first[i + 1] += first[i] }
        var d = Data("RDG2".utf8)
        func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
        put([UInt32(pts.count), UInt32(edges.count)])
        put(pts.map(\.0)); put(pts.map(\.1)); put(first)
        put(edges.map { UInt32($0.1) })
        put(edges.map { UInt16((Geo.distance(c[$0.0].cl, c[$0.1].cl) * 2).rounded()) })
        put(edges.map { _ in UInt8(1) }); put(edges.map(\.2.rawValue))
        guard let g = RoadGraph(data: d) else { return assertionFailure("toy lit graph did not load") }
        assert(g.route(c[0], c[1], profile: .fast)?.contains(c[2]) == false, "by day, the unlit shortcut")
        assert(g.route(c[0], c[1], profile: .fast, lit: true)?.contains(c[2]) == true, "lit routing takes the lit detour")
        assert(darkFactor([], cls: 3) == 1 && darkFactor([], cls: 1) > 1, "untagged streets count as lit, untagged paths don't")
    }

    /// Sidewalks south (A, A2) and north (B, B2) of a primary road (X–Y). A–X–B crosses at X with
    /// no lights; A–A2–Y–B2–B crosses at Y, a signalled crossing ~45 m east. With X marked, the
    /// planner takes the ~90 m detour; unmarked, it goes straight over.
    static func selfCheckCrossings() {
        let pts: [(Int32, Int32)] = [(1_300_000, 103_800_000), (1_300_130, 103_800_000), (1_300_260, 103_800_000),
                                     (1_300_000, 103_800_400), (1_300_130, 103_800_400), (1_300_260, 103_800_400)]
        let A = 0, X = 1, B = 2, A2 = 3, Y = 4, B2 = 5
        let ways: [(Int, Int, UInt8)] = [(A, X, 1), (X, B, 1), (A, A2, 1), (B, B2, 1), (A2, Y, 1), (Y, B2, 1), (X, Y, 5)]
        func toy(oneWay: Bool = false) -> RoadGraph? {
            let c = pts.map { Coord(lat: Double($0.0) / 1e6, lon: Double($0.1) / 1e6) }
            var edges = ways.flatMap { [($0.0, $0.1, $0.2), ($0.1, $0.0, $0.2)] }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            if oneWay { edges.removeAll { $0.0 == X && $0.1 == A } }
            var first = [UInt32](repeating: 0, count: pts.count + 1)
            for e in edges { first[e.0 + 1] += 1 }
            for i in 0..<pts.count { first[i + 1] += first[i] }
            var d = Data("RDG2".utf8)
            func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
            put([UInt32(pts.count), UInt32(edges.count)])
            put(pts.map(\.0)); put(pts.map(\.1)); put(first)
            put(edges.map { UInt32($0.1) })
            put(edges.map { UInt16((Geo.distance(c[$0.0].cl, c[$0.1].cl) * 2).rounded()) })
            put(edges.map(\.2)); put(edges.map { _ in UInt8(0) })
            return RoadGraph(data: d)
        }
        assert(toy(oneWay: true)?.degree[X] == 3, "incoming A → X must count at the junction")
        guard var g = toy() else { return assertionFailure("toy crossing graph did not load") }
        let a = g.coord(A), b = g.coord(B)
        assert(g.route(a, b, profile: .fast)?.contains(g.coord(X)) == true, "with no hazard data, straight over")
        g.markCrossings([g.coord(X)])
        assert(g.crossings == [Int32(X)], "only the crossing node is marked")
        guard let r = g.route(a, b, profile: .fast) else { return assertionFailure("no route round the crossing") }
        assert(!r.contains(g.coord(X)) && r.contains(g.coord(Y)), "the planner walks ~90 m to the lights")
        // Riding along the road through X is not crossing it: no extra.
        assert(g.route(g.coord(Y), g.coord(X), profile: .fast)?.count == 4, "along the road to X costs nothing extra")
    }
}

/// The bundled road graph, loaded once off the main actor (an 11 MB read plus
/// a bucket index), shared by every plan.
enum RoadNetwork {
    private static var cached: RoadGraph?
    private static var scenicCache: Task<Set<Int32>, Never>?

    /// Road nodes near scenery, for Leisure's scenic legs. Lazy and single-flight, like the graph.
    static func scenicNodes() async -> Set<Int32> {
        if let scenicCache { return await scenicCache.value }
        let task = Task.detached(priority: .userInitiated) { () -> Set<Int32> in
            guard let g = await graph() else { return [] }
            return PCNGraph.nearScenery((0..<g.nodeCount).lazy.map { (Int32($0), g.coord($0)) }, places: Discovery.places, facts: Discovery.facts)
        }
        scenicCache = task
        return await task.value
    }
    private static var building: Task<RoadGraph?, Never>?

    static func graph() async -> RoadGraph? {
        if let cached { return cached }
        if let building { return await building.value }
        let task = Task.detached(priority: .userInitiated) { () -> RoadGraph? in
            guard let url = Bundle.main.url(forResource: "roads", withExtension: "bin"),
                  let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
            var g = RoadGraph(data: data)
            g?.markCrossings(Hazards.crossingNodes)
            return g
        }
        building = task
        let g = await task.value
        cached = g
        building = nil
        return g
    }

    private static var walkCached: RoadGraph?
    private static var walkBuilding: Task<RoadGraph?, Never>?

    /// The bundled walking graph (walk.bin, ~14 MB): every way a person may walk, steps
    /// included, both directions. Lazy and single-flight like `graph()`; no crossing marks.
    static func walkGraph() async -> RoadGraph? {
        if let walkCached { return walkCached }
        if let walkBuilding { return await walkBuilding.value }
        let task = Task.detached(priority: .userInitiated) { () -> RoadGraph? in
            guard let url = Bundle.main.url(forResource: "walk", withExtension: "bin"),
                  let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
            return RoadGraph(data: data, walking: true)
        }
        walkBuilding = task
        let g = await task.value
        walkCached = g
        walkBuilding = nil
        return g
    }

    /// A walking line from `a` to `b`, or nil if they aren't connected on foot.
    static func walk(_ a: Coord, _ b: Coord) async -> [Coord]? {
        guard let g = await walkGraph() else { return nil }
        return await Task.detached(priority: .userInitiated) { g.route(a, b, profile: .walk) }.value
    }

    static func selfCheckWalk() async {
        assert(RoadGraph.Profile.walk.factors.count == 7 && Set(RoadGraph.Profile.walk.factors) == [1.0], "walking has no class preference")
        guard let g = await walkGraph() else { return assertionFailure("walk.bin missing or unreadable") }
        if let roads = await graph() { assert(g.nodeCount > roads.nodeCount, "walk.bin should cover more ways than roads.bin") }
        let start = Coord(lat: 1.344381, lon: 103.950670)
        let end = Coord(lat: 1.344791, lon: 103.950323)
        let sheltered = g.route(start, end, profile: .walk) ?? []
        assert(g.coveredShare(sheltered) >= 0.8, "Expected a covered Tampines linkway")
        // Merlion → Raffles Place: a real walk, close to the crow-flies distance.
        let a = Coord(lat: 1.2868, lon: 103.8545), b = Coord(lat: 1.2897, lon: 103.8501)
        let crow = Geo.distance(a.cl, b.cl), t0 = Date.now
        guard let r = await walk(a, b) else { return assertionFailure("no walk from the Merlion to Raffles Place") }
        let len = Geo.cumulative(r.coordinates).last ?? 0
        assert(len >= crow && len < crow * 1.6, "Merlion walk odd: \(Int(len)) m vs \(Int(crow)) m crow")
        print("Walk check: \(Int(len)) m Merlion → Raffles Place (\(Int(crow)) m crow), \(Int(Date.now.timeIntervalSince(t0) * 1000)) ms")
    }

    /// Real edges roads.py changed from LTA's layers (datamall/review/paths.geojson).
    static func selfCheckLTAPaths() async {
        guard let g = await graph() else { return assertionFailure("roads.bin missing or unreadable") }
        func flags(_ a: Coord, _ b: Coord) -> EdgeFlags? { g.node(at: a).flatMap { u in g.node(at: b).flatMap { g.edgeFlags(u, $0) } } }
        #if DEBUG
        g.checkMaterials()
        #endif
        // An OSM footway on LTA's cycling path (Rochor Canal): a PAB rides it.
        let cyc = flags(Coord(lat: 1.312002, lon: 103.853208), Coord(lat: 1.311962, lon: 103.853259))
        assert(cyc?.contains(.ltaCycling) == true && cyc?.contains(.footway) == false, "LTA cycling path edge: \(String(describing: cyc))")
        assert(cyc.map { !BikeType.pab.walks($0) } == true, "a PAB rides an LTA cycling path")
        // An OSM path on LTA's footpath (Punggol): a PAB pushes.
        let foot = flags(Coord(lat: 1.39023, lon: 103.89647), Coord(lat: 1.390199, lon: 103.896404))
        assert(foot?.contains(.footway) == true, "LTA footpath edge: \(String(describing: foot))")
        let n = (0..<g.flags.count).filter { g.flags[$0].contains(.ltaCycling) }.count
        assert(n > 5_000, "only \(n) LTA cycling edges: was roads.bin built with --datamall?")
        print("LTA paths check: \(n) LTA cycling edges")
    }

    static func selfCheck() async {
        guard let g = await graph() else { return assertionFailure("roads.bin missing or unreadable") }
        assert(g.nodeCount > 100_000, "road graph too small: \(g.nodeCount)")
        // Along Orchard Road: a real route, not much longer than the crow flies.
        let a = Coord(lat: 1.3040, lon: 103.8318), b = Coord(lat: 1.3005, lon: 103.8390)
        let crow = Geo.distance(a.cl, b.cl)
        let t0 = Date.now
        guard let r = g.route(a, b, profile: .fast) else { return assertionFailure("no road route along Orchard Road") }
        let len = Geo.cumulative(r.coordinates).last ?? 0
        assert(r.count > 3 && len >= crow && len < crow * 1.8, "Orchard route odd: \(Int(len)) m vs \(Int(crow)) m crow")
        // Close the middle of it: the new route keeps out of the circle.
        let mid = r[r.count / 2]
        let shut = NoGoCircle(coord: mid, radiusMeters: 30)
        guard let round = g.route(a, b, profile: .fast, closed: [shut]) else { return assertionFailure("no way round the closure") }
        assert(!round.contains { Geo.distance($0.cl, mid.cl) <= 30 }, "road route rode through a closure")
        // Off the island: no node to snap to, so no route.
        assert(g.route(Coord(lat: 1.0, lon: 103.0), b, profile: .fast) == nil, "a point at sea must not route")
        print("Road check: \(Int(len)) m along Orchard, \(Int(Date.now.timeIntervalSince(t0) * 1000)) ms for two routes")
    }
}
