//
//  RoadGraph.swift
//  cyclingskibidi
//
//  The bundled road network (scripts/map/roads.py): every cyclable OSM way in
//  Singapore as a compact directed graph. Fast mode routes on it end to end;
//  Moderate/Leisure use it for the legs that leave the connectors. Offline.
//

import Foundation
import os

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
            case .quiet: return [1.0, 1.0, 1.15, 1.8, 2.2, 2.6, 3.9]   // main roads keep their cost next to a footpath (`footpathFactor`)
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
    private let penaltyCache = OSAllocatedUnfairLock<(closed: [NoGoCircle], walk: [NoGoCircle],
                                                      nodes: [Int32: Float], edges: [Int: Float])?>(initialState: nil)
    private let longEdges: [Int64: [Int32]]
    private let mainNodes = OSAllocatedUnfairLock<[UInt64]?>(initialState: nil)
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
        var longEdges: [Int64: [Int32]] = [:]
        var degree = [UInt8](repeating: 0, count: n)
        for u in 0..<n {
            let row = Int(first[u])..<Int(first[u + 1])
            // Index the source in every cell spanned by an edge longer than 200 m.
            for e in row where len[e] > 400 {
                let v = Int(to[e])
                let a = Self.cell(Double(lat[u]) / 1e6, Double(lon[u]) / 1e6)
                let b = Self.cell(Double(lat[v]) / 1e6, Double(lon[v]) / 1e6)
                for y in min(a >> 32, b >> 32)...max(a >> 32, b >> 32) {
                    for x in min(a & 0xffff_ffff, b & 0xffff_ffff)...max(a & 0xffff_ffff, b & 0xffff_ffff) {
                        longEdges[y << 32 | x, default: []].append(Int32(u))
                    }
                }
            }
            let neighbours = Set(row.map { to[$0] })
            degree[u] = UInt8(clamping: Int(degree[u]) + neighbours.count)
            // u -> v with no v -> u: one-way, so v gains u as a neighbour too.
            for neighbour in neighbours {
                let v = Int(neighbour)
                if degree[v] < .max, !(Int(first[v])..<Int(first[v + 1])).contains(where: { to[$0] == UInt32(u) }) { degree[v] += 1 }
            }
        }
        self.longEdges = longEdges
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

    private func directedFlags(_ u: Int, _ v: Int) -> EdgeFlags? {
        (Int(first[u])..<Int(first[u + 1])).first { to[$0] == UInt32(v) }.map { flags[$0] }
    }

    /// Flags of the edge u -> v, if there is one either way.
    func edgeFlags(_ u: Int, _ v: Int) -> EdgeFlags? {
        directedFlags(u, v) ?? directedFlags(v, u)
    }

    private func reversesOneWay(_ u: Int, _ v: Int, bike: BikeType) -> Bool {
        guard u != v, directedFlags(u, v) == nil, let reverse = directedFlags(v, u) else { return false }
        return !bike.walks(reverse)
    }

    func reversesOneWay(_ a: Coord, _ b: Coord, bike: BikeType) -> Bool {
        reversedEdge(a, b, bike: bike) != nil
    }

    /// Return the legal direction. A pin can lie partway along an edge, including
    /// when neither end of a straight fallback is a graph vertex.
    private func reversedEdge(_ a: Coord, _ b: Coord, bike: BikeType) -> (from: Int, to: Int)? {
        if a.lat == b.lat && a.lon == b.lon { return nil }
        let start = node(at: a), end = node(at: b)
        if let start, let end {
            return reversesOneWay(start, end, bike: bike) ? (end, start) : nil
        }
        // Short edges start within 201 m. Longer ones are indexed along their length.
        let sources = end.map { [Int32($0)] } ?? candidates(near: b, radius: 203, includeLongEdges: true)
        for id in sources {
            let u = Int(id)
            for e in Int(first[u])..<Int(first[u + 1]) {
                let v = Int(to[e])
                if let start, start != v { continue }
                let origin = coord(u).cl
                let edge = Geo.project(coord(v).cl, origin: origin)
                let length = hypot(edge.x, edge.y)
                guard length > 0 else { continue }
                // Allow for rounding both pins and nodes to six decimal places.
                func along(_ pin: Coord) -> Double? {
                    let p = Geo.project(pin.cl, origin: origin)
                    guard abs(p.x * edge.y - p.y * edge.x) <= 0.15 * length else { return nil }
                    let d = (p.x * edge.x + p.y * edge.y) / length
                    return d >= -0.1 && d <= length + 0.1 ? d : nil
                }
                if let x = along(a), let y = along(b), x - y > 0.1,
                   reversesOneWay(v, u, bike: bike) { return (u, v) }
            }
        }
        return nil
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
    private func candidates(near c: Coord, radius: Double, includeLongEdges: Bool = false) -> [Int32] {
        let r = radius / PCNGraph.metresPerDegree
        let la0 = Int64(((c.lat - r) / Self.cellDeg).rounded(.down)), la1 = Int64(((c.lat + r) / Self.cellDeg).rounded(.down))
        let lo0 = Int64(((c.lon - r) / Self.cellDeg).rounded(.down)), lo1 = Int64(((c.lon + r) / Self.cellDeg).rounded(.down))
        var out: [Int32] = []
        for a in la0...la1 { for b in lo0...lo1 {
            let key = a << 32 | b & 0xffff_ffff
            out += cells[key] ?? []
            if includeLongEdges { out += longEdges[key] ?? [] }
        } }
        return out
    }

    /// The node at exactly this vertex (route vertices are node coords), if any.
    func node(at c: Coord) -> Int? {
        let la = Int32((c.lat * 1e6).rounded()), lo = Int32((c.lon * 1e6).rounded())
        return candidates(near: c, radius: 1).first { lat[Int($0)] == la && lon[Int($0)] == lo }.map(Int.init)
    }

    /// Kosaraju's two passes, only on the first failed search. Use an explicit stack
    /// for the city-sized graph and retain only one bit per node afterwards.
    private func largestComponent() -> [UInt64] {
        var seen = [Bool](repeating: false, count: nodeCount)
        var order: [Int] = [], stack: [Int] = []
        var offsets = [Int](repeating: 0, count: nodeCount + 1)
        for v in to { offsets[Int(v)] += 1 }
        for i in 1..<offsets.count { offsets[i] += offsets[i - 1] }
        var reverse = [Int](repeating: 0, count: to.count)
        for u in 0..<nodeCount {
            for e in Int(first[u])..<Int(first[u + 1]) {
                let v = Int(to[e])
                offsets[v] -= 1
                reverse[offsets[v]] = u
            }
            guard !seen[u] else { continue }
            stack.append(u)
            while let v = stack.popLast() {
                if v < 0 { order.append(~v); continue }
                guard !seen[v] else { continue }
                seen[v] = true
                stack.append(~v) // finish after the descendants
                for e in Int(first[v])..<Int(first[v + 1]) where !seen[Int(to[e])] {
                    stack.append(Int(to[e]))
                }
            }
        }
        var largest: [Int] = []
        for u in order.reversed() where seen[u] {
            stack.append(u)
            seen[u] = false
            var i = 0
            while i < stack.count {
                let v = stack[i]
                for e in offsets[v]..<offsets[v + 1] where seen[reverse[e]] {
                    seen[reverse[e]] = false
                    stack.append(reverse[e])
                }
                i += 1
            }
            if stack.count > largest.count { largest = stack }
            if largest.count > nodeCount / 2 { break }
            stack.removeAll(keepingCapacity: true)
        }
        var bits = [UInt64](repeating: 0, count: (nodeCount + 63) / 64)
        for i in largest { bits[i / 64] |= 1 << (i % 64) }
        return bits
    }

    /// Preserve the original bucket order for ties.
    func nearest(_ c: Coord, radius: Double = 500, bike: BikeType = .regular, within bits: [UInt64]? = nil,
                 avoiding closed: [NoGoCircle] = []) -> Int? {
        // The short link from a pin to an open node can itself cross a closure.
        let nearby = closed.filter {
            let pad = (radius + $0.radiusMeters) / 111_000
            return abs($0.coord.lat - c.lat) <= pad && abs($0.coord.lon - c.lon) <= pad
        }
        var best: Int?, distance = Double.infinity, fallback: Int?, inside = Double.infinity
        for id in candidates(near: c, radius: radius) {
            let i = Int(id)
            if let bits, bits[i / 64] & (1 << (i % 64)) == 0 { continue }
            guard bike == .regular || (Int(first[i])..<Int(first[i + 1])).contains(where: { allows(bike, $0) }) else { continue }
            let point = coord(i), d = Geo.distance(c.cl, point.cl)
            guard d <= radius, d < distance else { continue }
            if nearby.contains(where: { zone in
                // A pin inside a closure may leave it.
                zone.intersects(c, c) ? zone.intersects(point, point) : zone.intersects(c, point)
            }) {
                if d < inside { fallback = i; inside = d }
            } else { best = i; distance = d }
        }
        return best ?? fallback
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

    /// Quiet legs: a plain footpath costs a little more than a cycling path, so one close by is used.
    /// At least 1, or the A* estimate stops being a lower bound.
    /// ponytail: tuned on 411 test trips; tune against real rides.
    static let footpathFactor: Float = 1.3

    /// Kids' bikes, and "With kids" or "Keep it quiet": how much dearer a big road gets.
    /// ponytail: tuned on the test trips; tune against real rides.
    static let avoidBigRoads: Float = 2

    private func allows(_ bike: BikeType, _ e: Int) -> Bool { bike.allowed(flags[e], cls: cls[e]) }

    /// Charge entry into a zone, including edges that pass through without a node inside.
    private func penalties(closed: [NoGoCircle], walk: [NoGoCircle]) -> (nodes: [Int32: Float], edges: [Int: Float]) {
        guard !closed.isEmpty || !walk.isEmpty else { return ([:], [:]) }
        // Every gap in a plan uses the same circles. Invalidate on any mark or date change.
        if let last = penaltyCache.withLock({ $0 }), last.closed == closed, last.walk == walk {
            return (last.nodes, last.edges)
        }
        var nodes: [Int32: Float] = [:], edges: [Int: Float] = [:]
        for (circles, cost) in [(walk, Float(PCNGraph.walkExtraMeters)), (closed, Float(PCNGraph.closedExtraMeters))] {
            for n in circles {
                let pad = n.radiusMeters / 111_000
                // Allow for half-metre rounding and longitude scale at Singapore's latitude.
                for id in candidates(near: n.coord, radius: n.radiusMeters + 201, includeLongEdges: true) {
                    let u = Int(id), a = coord(u)
                    if abs(n.coord.lat - a.lat) <= pad, Geo.distance(n.coord.cl, a.cl) <= n.radiusMeters {
                        nodes[id] = cost
                        continue
                    }
                    for e in Int(first[u])..<Int(first[u + 1]) {
                        let b = coord(Int(to[e]))
                        guard n.coord.lon >= min(a.lon, b.lon) - pad, n.coord.lon <= max(a.lon, b.lon) + pad,
                              n.intersects(a, b), Geo.distance(n.coord.cl, b.cl) > n.radiusMeters else { continue }
                        edges[e] = cost
                    }
                }
            }
        }
        penaltyCache.withLock { [nodes, edges] in $0 = (closed, walk, nodes, edges) }
        return (nodes, edges)
    }

    /// A* from the node nearest `a` to the node nearest `b`; the line runs from
    /// `a` itself to `b` itself. nil when either end is off the network or the
    /// two aren't connected on ways `bike` may legally use.
    /// `bigRoads` (at least 1) makes tertiary roads and up that much dearer; they're still used when they're the only way.
    /// `scenic` nodes (with `scenicStrength` 0…1) make edges between two of them cheaper,
    /// as `PCNGraph.scenic` does; the heuristic is scaled to match.
    func route(_ a: Coord, _ b: Coord, profile: Profile, closed: [NoGoCircle] = [], walk: [NoGoCircle] = [],
               scenic: Set<Int32> = [], scenicStrength: Double = 0, bike: BikeType = .regular, lit: Bool = false, bigRoads: Float = 1,
               preferShelter: Bool = ShelterPreference.enabled) -> [Coord]? {
        guard let s = nearest(a, bike: bike, avoiding: closed),
              let t = nearest(b, bike: bike, avoiding: closed) else { return nil }
        let extra = penalties(closed: closed, walk: walk)
        func search(_ start: Int, _ end: Int) -> [Coord]? {
            var start = start, end = end
            if profile != .walk {
                if reversesOneWay(s, start, bike: bike) || reversesOneWay(end, t, bike: bike) { return nil }
                // Use the other end of the same edge only for short, legal pin links.
                func usable(_ pin: Coord, _ edge: (from: Int, to: Int), toward node: Int) -> Bool {
                    let point = coord(node)
                    return self.node(at: pin) == nil && Geo.distance(pin.cl, point.cl) <= 150 &&
                        !closed.contains { $0.intersects(pin, point) } &&
                        (Int(first[edge.from])..<Int(first[edge.from + 1])).contains { to[$0] == edge.to && allows(bike, $0) }
                }
                if let edge = reversedEdge(a, coord(start), bike: bike) {
                    guard usable(a, edge, toward: edge.to) else { return nil }
                    start = edge.to
                }
                if let edge = reversedEdge(coord(end), b, bike: bike) {
                    guard usable(b, edge, toward: edge.from) else { return nil }
                    end = edge.from
                }
            }
            func line(closureCost: Float) -> [Coord]? {
                path(from: start, to: end, profile: profile, extra: extra, scenic: scenic, scenicStrength: scenicStrength,
                     bike: bike, lit: lit, bigRoads: bigRoads, preferShelter: preferShelter, closureCost: closureCost)
            }
            // Compare against the usual ride before per-edge penalties can hide a shorter closed way.
            guard var best = line(closureCost: 0) else { return nil }
            if !closed.isEmpty, zip(best, best.dropFirst()).contains(where: { u, v in closed.contains { $0.intersects(u, v) } }) {
                let links = Geo.distance(a.cl, coord(start).cl) + Geo.distance(coord(end).cl, b.cl)
                func metres(_ line: [Coord]) -> Double {
                    zip(line, line.dropFirst()).reduce(links) { $0 + Geo.distance($1.0.cl, $1.1.cl) }
                }
                // Clear of every closure if that's not far longer; else as little of them as that allows.
                let through = metres(best)
                for cost in [Float.infinity, Float(PCNGraph.closedExtraMeters)] {
                    if let way = line(closureCost: cost), PCNRouting.preferOpen(metres(way), overClosed: through) { best = way; break }
                }
            }
            return [a] + best + [b]
        }
        if let line = search(s, t) { return line }
        // Keep working island routes. Retry both ends just once on the mainland.
        let bits = mainNodes.withLock { cached in
            if let cached { return cached }
            let bits = largestComponent()
            cached = bits
            return bits
        }
        guard let start = nearest(a, bike: bike, within: bits, avoiding: closed),
              let end = nearest(b, bike: bike, within: bits, avoiding: closed),
              start != s || end != t else { return nil }
        return search(start, end)
    }

    private func path(from s: Int, to t: Int, profile: Profile, extra: (nodes: [Int32: Float], edges: [Int: Float]),
                      scenic: Set<Int32>, scenicStrength: Double, bike: BikeType, lit: Bool, bigRoads: Float, preferShelter: Bool,
                      closureCost: Float) -> [Coord]? {
        if s == t { return [coord(s)] }
        let pretty = scenic.isEmpty ? Float(1) : Float(1 - PCNGraph.maxScenicDiscount * min(max(scenicStrength, 0), 1))
        // PABs in a hurry ride on roads: paths cost a little more than any road below trunk.
        var factors = bike.prefersRoads && profile == .fast ? [1.25, 1.3, 1.0, 1.0, 1.0, 1.05, 1.2] : profile.factors
        for big in 3..<factors.count { factors[big] *= bigRoads }
        let coverFactor: Float = preferShelter ? 0.70 : (profile == .walk ? 0.85 : 1)
        let minFactor = (factors.min() ?? 1) * pretty * coverFactor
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
            let cost = g[u]
            if f - h(u) > cost + 0.01 { continue }   // stale entry
            for e in Int(first[u])..<Int(first[u + 1]) where bike == .regular || allows(bike, e) {
                let v = Int(to[e])
                // All edge costs are nonnegative. Skip the weights and lookups for a cheaper neighbour.
                guard cost < g[v] else { continue }
                let edge = flags[e], kind = cls[e]
                var w = Float(len[e]) / 2 * factors[Int(kind)]
                if coverFactor < 1 && edge.contains(.covered) { w *= coverFactor }
                if bike.walks(edge) { w *= Self.walkFactor }
                else if profile == .quiet, edge.contains(.footway), !edge.contains(.ltaCycling) { w *= Self.footpathFactor }
                if lit { w *= Self.darkFactor(edge, cls: kind) }
                if pretty < 1, scenic.contains(u32), scenic.contains(Int32(v)) { w *= pretty }
                let penalty = max(extra.nodes[Int32(v)] ?? 0, extra.edges[e] ?? 0)
                w += penalty == Float(PCNGraph.closedExtraMeters) ? closureCost : penalty
                // A path on or off a crossing node: half each way, so going straight over pays it all
                // and riding along the road pays nothing.
                if kind <= 1, crossings.contains(u32) || crossings.contains(Int32(v)) { w += Float(PCNGraph.crossingExtraMeters) / 2 }
                let next = cost + w
                if next < g[v] {
                    g[v] = next
                    prev[v] = u32
                    heap.push(next + h(v), Int32(v))
                }
            }
        }
        guard g[t].isFinite else { return nil }
        var path: [Coord] = []
        var k = t
        while k != -1 { path.append(coord(k)); k = Int(prev[k]) }
        path.reverse()
        return path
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
    #if DEBUG
    private static func selfCheckSnaps() {
        // 0–1–2 is the mainland. 3 has no exit, 4 has no entrance, 5–6 is an island.
        var d = Data("RDG2".utf8)
        func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
        put([UInt32(7), 8])
        put([Int32](repeating: 1_300_000, count: 7))
        put([Int32(103_800_000), 103_801_000, 103_802_000, 103_799_900, 103_802_100, 103_803_000, 103_804_000])
        put([UInt32(0), 2, 4, 5, 5, 6, 7, 8])
        put([UInt32(1), 3, 0, 2, 1, 2, 6, 5])
        put([UInt16(222), 22, 222, 222, 222, 22, 222, 222])
        put([UInt8](repeating: 0, count: 8))
        put([UInt8(0), 0, 0, 0, 0, EdgeFlags.footway.rawValue, 0, 0])   // 4 -> 2 is a footpath
        guard let g = RoadGraph(data: d) else { return assertionFailure("toy road graph did not load") }
        let p = (0..<7).map(g.coord)
        let nearExit = Coord(lat: p[0].lat, lon: 103.79992)
        let nearEntry = Coord(lat: p[0].lat, lon: 103.80208)
        assert(g.route(p[1], nearExit, profile: .fast)?.dropLast().last == p[0])
        assert(g.route(nearEntry, p[1], profile: .quiet)?[1] == p[2])
        assert(!g.reversesOneWay(p[2], nearEntry, bike: .pab))
        let closed = NoGoCircle(coord: p[3], radiusMeters: 4)
        assert(g.route(p[3], p[2], profile: .fast, closed: [closed]) == nil, "a closure must not force a backward pin link")
        assert(g.route(p[3], p[2], profile: .fast, bike: .pab) == nil, "a PAB cannot ride out against traffic")
        assert(g.route(p[3], p[2], profile: .fast) == nil, "do not leave against a one-way")
        assert(g.route(p[0], p[4], profile: .quiet) == nil, "do not arrive against a one-way")
        assert(g.route(p[2], p[4], profile: .fast) == nil, "retry must not collapse a one-way to one node")
        assert(g.route(p[3], p[2], profile: .walk) != nil, "walking may leave either way")
        assert(g.route(p[4], p[2], profile: .fast) == [p[4], p[4], p[2], p[2]])
        assert(g.route(p[2], p[4], profile: .fast, bike: .pab) != nil, "push either way on a footpath")
        assert(g.route(p[5], p[6], profile: .fast) == [p[5], p[5], p[6], p[6]], "stay on the island")
    }

    private static func selfCheckWeights() {
        // A to B: straight on a big road, or round by a quieter way through C.
        func toy(road: UInt8, metres: UInt16, quiet: UInt8, half: UInt16) -> (big: [Coord], quiet: [Coord], graph: RoadGraph)? {
            var d = Data("RDG2".utf8)
            func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
            put([UInt32(3), 6])
            put([Int32(1_300_000), 1_300_000, 1_301_000])
            put([Int32(103_800_000), 103_804_000, 103_802_000])
            put([UInt32(0), 2, 4, 6]); put([UInt32(1), 2, 0, 2, 0, 1])
            put([metres * 2, half * 2, metres * 2, half * 2, half * 2, half * 2])
            put([road, quiet, road, quiet, quiet, quiet]); put([UInt8](repeating: 0, count: 6))
            guard let g = RoadGraph(data: d) else { return nil }
            let a = g.coord(0), b = g.coord(1)
            return ([a, a, b, b], [a, a, g.coord(2), b, b], g)
        }
        guard let pab = toy(road: 5, metres: 1000, quiet: 0, half: 600), let kids = toy(road: 3, metres: 1000, quiet: 2, half: 1000) else {
            return assertionFailure("toy road graph did not load")
        }
        func way(_ t: (big: [Coord], quiet: [Coord], graph: RoadGraph), _ p: Profile, _ bike: BikeType = .regular, big: Float = 1) -> [Coord]? {
            t.graph.route(t.big[0], t.big[3], profile: p, bike: bike, bigRoads: big)
        }
        assert(way(pab, .fast, .pab) == pab.big, "a power-assisted bike in Fast keeps to the road")
        assert(way(pab, .quiet, .pab) == pab.quiet, "in Moderate it takes the cycling path")
        assert(way(kids, .quiet) == kids.big, "twice as far is too far just to miss a small main road")
        assert(way(kids, .quiet, big: 4) == kids.quiet, "but not when big roads are to be avoided")
        guard let only = toy(road: 6, metres: 1000, quiet: 6, half: 1000) else { return }
        assert(way(only, .quiet, big: 4) == only.big, "a big road is still ridden when it's the only way")
    }

    private static func selfCheckClosures() {
        // A–B is 890 m long. A–C–D–B runs parallel, `side` half-metres away.
        func toy(lat: Int32 = 1_300_500, side: UInt16 = 112, split: Bool = false) -> RoadGraph? {
            var d = Data("RDG2".utf8)
            func put<T>(_ xs: [T]) { xs.withUnsafeBytes { d.append(contentsOf: $0) } }
            if split {
                put([UInt32(5), 5])
                put([Int32(1_300_000), 1_300_000, lat, lat, 1_300_000])
                put([Int32(103_800_000), 103_808_000, 103_800_000, 103_808_000, 103_804_000])
                put([UInt32(0), 2, 2, 3, 4, 5])
                put([UInt32(4), 2, 3, 1, 1])
                put([UInt16(890), side, 1780, side, 890])
                put([UInt8](repeating: 0, count: 10))
                return RoadGraph(data: d)
            }
            put([UInt32(4), 8])
            put([Int32(1_300_000), 1_300_000, lat, lat])
            put([Int32(103_800_000), 103_808_000, 103_800_000, 103_808_000])
            put([UInt32(0), 2, 4, 6, 8])
            put([UInt32(1), 2, 0, 3, 0, 3, 1, 2])
            put([UInt16(1780), side, 1780, side, side, 1780, side, 1780])
            put([UInt8(0), 5, 0, 5, 5, 5, 5, 5])   // cycleway through the closure, primary roads around it
            put([UInt8](repeating: 0, count: 8))
            return RoadGraph(data: d)
        }
        guard let g = toy(), let far = toy(lat: 1_330_000, side: 6670) else { return assertionFailure("toy detour graph did not load") }
        let a = g.coord(0), b = g.coord(1), c = g.coord(2), end = g.coord(3)
        let mark = NoGoCircle(coord: Coord(lat: 1.3, lon: 103.804), radiusMeters: 40)
        assert(g.route(a, b, profile: .fast) == [a, a, b, b])
        assert(g.route(a, b, profile: .fast, closed: [mark]) == [a, a, c, end, b, b])
        assert(g.route(a, b, profile: .quiet, closed: [mark]) == [a, a, c, end, b, b], "take the open primary roads")
        assert(far.route(a, b, profile: .quiet, closed: [mark]) == [a, a, b, b], "no 7 km detour round a 900 m closure")
        // A closure on each half of the direct way charges two penalties.
        guard let twice = toy(lat: 1_308_000, side: 1779, split: true) else { return assertionFailure() }
        let marks = [103.802, 103.806].map { NoGoCircle(coord: Coord(lat: a.lat, lon: $0), radiusMeters: 40) }
        assert(twice.route(a, b, profile: .fast, closed: marks) == [a, a, twice.coord(4), b, b],
               "two closure penalties must not buy an extra 1.8 km")
        // Straight on meets two closures, a small bend one, and the only clear way is 6 km longer.
        var least = Data("RDG2".utf8)
        func add<T>(_ xs: [T]) { xs.withUnsafeBytes { least.append(contentsOf: $0) } }
        add([UInt32(5), 6])
        add([Int32(1_300_000), 1_300_000, 1_300_000, 1_301_000, 1_330_000])
        add([Int32(103_800_000), 103_808_000, 103_804_000, 103_804_000, 103_804_000])
        add([UInt32(0), 3, 3, 4, 5, 6])
        add([UInt32(2), 3, 4, 1, 1, 1])
        add([UInt16(890), 917, 6730, 890, 917, 6730])
        add([UInt8](repeating: 0, count: 12))
        guard let bends = RoadGraph(data: least) else { return assertionFailure("toy bend graph did not load") }
        let shut = [(1.3, 103.802), (1.3, 103.806), (1.3005, 103.802)].map { NoGoCircle(coord: Coord(lat: $0.0, lon: $0.1), radiusMeters: 20) }
        assert(bends.route(a, b, profile: .fast, closed: shut) == [a, a, bends.coord(3), b, b], "ride through as little closed path as possible")
        let other = NoGoCircle(coord: Coord(lat: c.lat, lon: mark.coord.lon), radiusMeters: 10)
        assert(g.route(a, b, profile: .quiet, closed: [mark, other]) == [a, a, b, b], "keep a route if both ways are shut")
        assert(g.route(b, a, profile: .fast, closed: [mark]) == [b, b, end, c, a, a])
        let pin = NoGoCircle(coord: a, radiusMeters: 10)
        assert(g.route(a, b, profile: .fast, closed: [pin]) == [a, c, end, b, b], "leave the closed area")
        assert(g.route(a, b, profile: .fast, closed: [NoGoCircle(coord: a, radiusMeters: 100)]) != nil)
        let link = NoGoCircle(coord: Coord(lat: 1.3001, lon: a.lon), radiusMeters: 5)
        assert(g.route(Coord(lat: 1.3002, lon: a.lon), b, profile: .fast, closed: [link])?[1] == c)
        let walk = g.penalties(closed: [], walk: [mark, mark])
        assert(walk.edges[0] == Float(PCNGraph.walkExtraMeters), "charge a walk-only edge once")
        assert(g.penalties(closed: [pin], walk: []).edges.isEmpty, "node costs already cover this mark")
    }
    #endif

    /// A hand-built triangle: A–B is a footpath, A–C–B a road. A bicycle takes the footpath,
    /// a PAB goes round by road; with the road shut, the PAB walks the footpath.
    static func selfCheckBikes() {
        #if DEBUG
        selfCheckSnaps()
        selfCheckClosures()
        selfCheckWeights()
        #endif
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
        let start = Coord(lat: 1.398549, lon: 103.906509), end = Coord(lat: 1.398236, lon: 103.906258)
        assert(g.route(start, end, profile: .fast) == nil, "retry must not ride backwards")
        #if DEBUG
        let pin = Coord(lat: 1.398424, lon: 103.906409)
        assert(g.reversesOneWay(start, pin, bike: .regular), "saved mid-block reversal")
        assert(!g.reversesOneWay(pin, start, bike: .regular))
        assert(g.route(start, pin, profile: .fast)?.dropLast().last != start, "do not finish backwards")
        #endif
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
