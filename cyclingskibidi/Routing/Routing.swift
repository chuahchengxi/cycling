//
//  Routing.swift
//  cyclingskibidi
//
//  Offline routing through the rider's waypoints on the bundled PCN graph, plus
//  the elevation profile (bundled grid) that feeds the climb figures and the
//  graph on the route sheet.
//

import Foundation
import MapKit

struct RoutePlan: Sendable {
    var polyline: [Coord] = []
    var steps: [StoredStep] = []
    var distance: Double = 0
    var expected: Double = 0
    var footpathMeters: Double?
    var roadMeters: Double = 0
    var elevations: [Double] = []
    /// Sub-polylines that leave the PCN onto roads/paths (build-time only, not
    /// persisted). Drawn distinctly so the rider can reject or redirect them.
    var offConnectorSegments: [[Coord]] = []
    /// Road routes include their snapped vertices. Two points mean a straight fallback.
    var fallbackSegments: [[Coord]] { offConnectorSegments.filter { $0.count == 2 } }
    /// Total off-connector distance, for the "1.2 km off-connector" summary.
    var offConnectorMeters: Double = 0
    /// Where a straight fallback leg crosses an expressway or another no-bike way (spec 6a).
    var noBikeCrossings: [Coord] = []
    var reversesOneWay = false
    /// The bike it was planned for.
    var bike: BikeType = .regular
    /// Footpath stretches a PAB must push along (LTA: no riding PABs on footpaths).
    var walkSegments: [[Coord]] = []
    /// Planned to prefer lit ways. False after asking for `lit` means the lit way broke the +30 % cap.
    var lit = false
    /// Park and walk: the line ends at this parking, then walks to the place. Saved by `Route.make` only.
    var walk: WalkLeg?

    func seconds(mode: RideMode, bike today: BikeType, level: RiderLevel) -> Double {
        let walk = today == .pab && bike == today
            ? walkSegments.reduce(0) { $0 + (Geo.cumulative($1.coordinates).last ?? 0) } : 0
        return Routing.duration(distance: distance, ascent: ascent, mode: mode, bike: today,
                                level: level, footpath: footpathMeters ?? 0, walk: walk)
    }

    var ascent: Double { Geo.climb(elevations).up }
    var descent: Double { Geo.climb(elevations).down }
}

enum RoutingError: LocalizedError {
    /// No way through on the ways this bike may legally use; never a straight leg instead.
    case noLegalWay(BikeType)
    var errorDescription: String? {
        switch self { case .noLegalWay(let bike): bike.noWayText }
    }
}

enum Routing {
    // The bundled graph, scenery and crossings are fixed. Share the last build across
    // concurrent plans only while all variable penalties and discounts match.
    private static var prepared: (closed: [NoGoCircle], walk: [NoGoCircle], avoid: [NoGoCircle],
                                  scenic: Double, task: Task<[PCNGraph], Never>)?

    /// PABs push the same footpaths that other bikes ride. Keep the climb
    /// penalty at riding pace and charge pickup and return once per trip.
    nonisolated static func duration(distance: Double, ascent: Double, mode: RideMode, bike: BikeType = .regular,
                                     level: RiderLevel = .regular, footpath: Double = 0, walk: Double = 0) -> Double {
        let pace = speedKmh(mode, bike, level) * 1000 / 3600
        let pushed = bike == .pab ? max(walk, footpath) : walk
        let riddenPath = max(0, footpath - pushed)
        let travel = (max(0, distance - pushed - riddenPath) + ascent * 10) / pace
            + riddenPath / min(pace, 10 / 3.6) + pushed / (5 / 3.6)
        return travel + bike.rentalBufferSeconds
    }

    nonisolated static func speedKmh(_ mode: RideMode, _ bike: BikeType, _ level: RiderLevel) -> Double {
        min(mode.planningSpeedKmh * bike.speedFactor * level.paceFactor, bike.maxKmh)
    }

    /// Assemble a ride through the rider's waypoints, entirely offline.
    ///
    /// Fast routes on the bundled road network end to end, roads allowed.
    /// Moderate/leisure stitch on-PCN A* stretches with road-network legs (paths
    /// and quiet streets first) at the start/end/holes and round closures — see
    /// `PCNRouting.stitched`. A leg the road network can't make is a straight
    /// off-connector line, so a route always appears.
    /// Bundled closures and every "Path closed" the rider has marked are always
    /// avoided; `closures` adds any not yet saved (a mark made a moment ago).
    /// `bike` limits the road legs to ways it may legally use; a bike with rules beyond a
    /// bicycle's throws `RoutingError.noLegalWay` instead of getting a straight leg.
    /// `lit` makes unlit road legs dearer (`RoadGraph.darkFactor`); past +30 % the plain plan comes back.
    /// Park connectors count as lit, so the connector stretches are unchanged.
    static func plan(through waypoints: [Coord],
                     mode: RideMode = .moderate,
                     closures: [NoGoCircle] = [],
                     context: Set<RideContext> = [],
                     start: Date = .now,
                     scenic: Double = 0,
                     noBikeLines: [NoBikeLine] = NoBike.lines,
                     bike: BikeType = .regular,
                     level: RiderLevel = .regular,
                     lit: Bool = false) async throws -> RoutePlan {
        guard waypoints.count >= 2 else { return RoutePlan() }

        var plan = RoutePlan()
        plan.bike = bike
        var (closed, walk) = Closures.activeCircles()
        closed += Closures.marked.filter { $0.isActive(on: Closures.now) }.flatMap(\.noGoCircles) + closures
        let roads = await RoadNetwork.graph()
        // Kids' bikes stay off big roads in every mode; "With kids" and "Keep it quiet" do too, except in Fast.
        let bigRoads = bike == .kids || mode != .fast && !context.isDisjoint(with: [.kids, .quiet]) ? RoadGraph.avoidBigRoads : 1
        var poly: [Coord]
        var straight: [[Coord]]? = nil   // what to test for no-bike crossings; nil = the off segments
        switch mode {
        case .fast:
            let (line, off, legs) = await Task.detached { [closed, walk] in
                var line: [Coord] = [], off: [[Coord]] = [], legs: [[Coord]] = []
                for (a, b) in zip(waypoints, waypoints.dropFirst()) {
                    var leg = roads?.route(a, b, profile: bike == .kids ? .quiet : .fast, closed: closed, walk: walk, bike: bike, lit: lit, bigRoads: bigRoads) ?? []
                    if leg.count < 2 { leg = [a, b]; off.append(leg) }
                    legs.append(leg)
                    if !line.isEmpty { leg.removeFirst() }
                    line += leg
                }
                return (line, off, legs)
            }.value
            poly = line
            plan.offConnectorSegments = off
            straight = legs   // every Fast leg starts and ends with a pin-to-road connector
            plan.offConnectorMeters = off.reduce(0) { $0 + (Geo.cumulative($1.coordinates).last ?? 0) }
        case .moderate, .leisure:
            let base = await PCNDataset.graph()
            // Penalising touches every node; keep it off the main actor like A*.
            // "How I'm riding today" steers round crowded / dismount stretches; Fast ignores it.
            // Scenic (Leisure only): bend toward scenery, falling back to half strength, then
            // to the plain graph, so the +30 % cap is kept by lowering the discount.
            let s = mode == .leisure ? min(max(scenic, 0), 1) : 0
            async let prettyNodes = s > 0 ? PCNDataset.scenicNodes() : []
            async let roadNodes = s > 0 ? RoadNetwork.scenicNodes() : []
            let (pretty, roadPretty) = await (prettyNodes, roadNodes)
            let avoid = await Task.detached { Kit.avoidCircles(for: context, at: start) }.value
            let graphs: [PCNGraph]
            if let prepared, prepared.scenic == s, prepared.closed == closed,
               prepared.walk == walk, prepared.avoid == avoid {
                graphs = await prepared.task.value
            } else {
                let task = Task.detached { [closed, walk] in
                    // Discount first, then penalise, so closures, walk zones and crowds cost in full on scenic edges too.
                    func graph(_ k: Double) -> PCNGraph { base.scenic(pretty, strength: k).penalised(closed: closed, walk: walk, avoid: avoid, crossings: Hazards.crossingCircles) }
                    let plain = graph(0)
                    var graphs = s > 0 && !pretty.isEmpty ? [graph(s), graph(s / 2), plain] : [plain]
                    if !avoid.isEmpty { graphs.append(base.penalised(closed: closed, walk: walk, crossings: Hazards.crossingCircles)) }
                    return graphs
                }
                prepared = (closed, walk, avoid, s, task)
                graphs = await task.value
            }
            let result = await PCNRouting.stitched(
                waypoints: waypoints, graph: graphs[0], base: base, fallbacks: Array(graphs.dropFirst()), closed: closed, avoid: avoid,
                gap: { [closed, walk] a, b in
                    guard let roads, let plain = roads.route(a, b, profile: .quiet, closed: closed, walk: walk, bike: bike, lit: lit, bigRoads: bigRoads) else { return [a, b] }
                    // A short stub can bend at most a few metres: not worth two more searches.
                    guard !roadPretty.isEmpty, (Geo.cumulative(plain.coordinates).last ?? 0) > 200 else { return plain }
                    // Scenic road legs keep the same +30 % cap, falling back to half strength, then plain.
                    let cap = PCNGraph.maxDetourRatio * (Geo.cumulative(plain.coordinates).last ?? 0)
                    for k in [s, s / 2] {
                        if let r = roads.route(a, b, profile: .quiet, closed: closed, walk: walk, scenic: roadPretty, scenicStrength: k, bike: bike, lit: lit, bigRoads: bigRoads),
                           (Geo.cumulative(r.coordinates).last ?? 0) <= cap { return r }
                    }
                    return plain
                })
            poly = result.poly
            plan.offConnectorSegments = result.offSegments
            plan.offConnectorMeters = result.offMeters
        }

        // Empty graph: straight legs between the pins, all off-connector, so a route still appears.
        if poly.count < 2 {
            poly = waypoints
            plan.offConnectorSegments = zip(poly, poly.dropFirst()).map { [$0, $1] }   // straight legs, tested below
            plan.offConnectorMeters = Geo.cumulative(poly.coordinates).last ?? 0
        }
        // A straight leg (two points, only ever a fallback) is not a legal way for a restricted bike.
        if bike.restricted, plan.fallbackSegments.contains(where: {
            Geo.distance($0[0].cl, $0[1].cl) > PCNRouting.gapEpsilon
        }) { throw RoutingError.noLegalWay(bike) }
        plan.reversesOneWay = plan.fallbackSegments.contains { roads?.reversesOneWay($0[0], $0[1], bike: bike) == true }
        // Overlap the edge scan with turns, crossings and elevation.
        let connectors = await PCNDataset.graph()
        let breakdown = Task.detached { [poly] in
            RoutePathKind.distances(poly, connectors: connectors, roads: roads).paths
        }
        plan.walkSegments = roads?.walkedRuns(poly, bike: bike) ?? []
        plan.noBikeCrossings = NoBike.crossings(inOffSegments: poly.count < 2 ? plan.offConnectorSegments : (straight ?? plan.offConnectorSegments), lines: noBikeLines)

        let cl = poly.coordinates
        plan.distance = Geo.cumulative(cl).last ?? 0
        let pcn = mode == .fast ? nil : connectors
        plan.steps = PCNRouting.steps(from: poly, pcn: pcn, roads: roads)
        plan.elevations = Elevation.profile(along: cl)
        let paths = await breakdown.value
        plan.footpathMeters = paths[.footpath] ?? 0
        plan.roadMeters = paths[.road] ?? 0
        plan.expected = plan.seconds(mode: mode, bike: bike, level: level)
        // Each point's own height: the profile is spaced by distance, the line's points aren't.
        plan.polyline = plan.elevations.isEmpty ? [] : cl.map { Coord($0, alt: Elevation.at($0) ?? 0) }
        if plan.polyline.isEmpty { plan.polyline = poly }
        if lit {
            let plain = try await self.plan(through: waypoints, mode: mode, closures: closures, context: context, start: start,
                                            scenic: scenic, noBikeLines: noBikeLines, bike: bike, level: level)
            if plan.distance > PCNGraph.maxDetourRatio * plain.distance { return plain }
            plan.lit = true
        }
        return plan
    }

    /// Real graph: inside one connected piece of the park connector network, Scenic never
    /// passes +30 % of Direct and bends toward scenery; the slider is ignored outside Leisure.
    /// ponytail: the connector network is 91 pieces with few junctions; most of the bend comes from the road legs.
    static func selfCheckScenic() async {
        let g = await PCNDataset.graph()
        // The largest connected piece, then two of its nodes 3-7 km apart
        var comp: [GridKey: Int] = [:], sizes: [Int] = []
        for k in g.coord.keys where comp[k] == nil {
            var stack = [k]; comp[k] = sizes.count; var n = 0
            while let c = stack.popLast() { n += 1; for (nb, _) in g.adj[c] ?? [] where comp[nb] == nil { comp[nb] = sizes.count; stack.append(nb) } }
            sizes.append(n)
        }
        guard let big = sizes.indices.max(by: { sizes[$0] < sizes[$1] }) else { return assertionFailure("no PCN graph") }
        let piece = g.coord.filter { comp[$0.key] == big }.map(\.value).sorted { ($0.lat, $0.lon) < ($1.lat, $1.lon) }
        // …the one the connectors reach most directly, or the plan rightly leaves them.
        func bend(_ from: Coord, _ to: Coord) -> Double {
            guard let x = g.node(at: from), let y = g.node(at: to), let line = g.path(from: x, to: y) else { return .infinity }
            return g.pathLength(line) / Geo.distance(from.cl, to.cl)
        }
        let step = max(1, piece.count / 12)
        let pairs = stride(from: 0, to: piece.count, by: step).flatMap { i in
            stride(from: 0, to: piece.count, by: step).map { (piece[i], piece[$0]) }
        }.filter { 3000...7000 ~= Geo.distance($0.0.cl, $0.1.cl) }
        guard let (a, b) = pairs.min(by: { bend($0.0, $0.1) < bend($1.0, $1.1) }),
              let direct = try? await plan(through: [a, b], mode: .leisure, scenic: 0),
              let pretty = try? await plan(through: [a, b], mode: .leisure, scenic: 1),
              let moderate = try? await plan(through: [a, b], mode: .moderate, scenic: 1),
              let moderate0 = try? await plan(through: [a, b], mode: .moderate) else { return assertionFailure("scenic plans failed") }
        assert(direct.offConnectorMeters < direct.distance / 2, "the test pair must be on the network: off \(direct.offConnectorMeters) of \(direct.distance)")
        assert(pretty.distance <= PCNGraph.maxDetourRatio * direct.distance + 50, "scenic broke the +30 % cap: \(pretty.distance) vs \(direct.distance)")
        assert(abs(moderate.distance - moderate0.distance) < 1, "scenic must be ignored outside Leisure")
        // Scenic must bend at least one of a handful of real Leisure trips (road legs give the choice).
        var bent = 0, sums: [String] = []
        for (p, q) in [((1.3008, 103.8710), (1.3405, 103.8580)), ((1.3521, 103.9447), (1.3200, 103.9000)), ((1.3700, 103.8480), (1.3350, 103.8200)), ((1.4050, 103.9050), (1.3800, 103.8700))] {
            let pins = [Coord(lat: p.0, lon: p.1), Coord(lat: q.0, lon: q.1)]
            guard let d = try? await plan(through: pins, mode: .leisure, scenic: 0), let sc = try? await plan(through: pins, mode: .leisure, scenic: 1) else { continue }
            assert(sc.distance <= PCNGraph.maxDetourRatio * d.distance + 50, "scenic broke the cap: \(sc.distance) vs \(d.distance)")
            if abs(sc.distance - d.distance) > 1 || sc.polyline.count != d.polyline.count { bent += 1 }
            sums.append("\(Int(d.distance))→\(Int(sc.distance))")
        }
        assert(bent > 0, "Scenic did not change any real trip: \(sums)")
        print("Scenic real: bent \(bent)/4 trips \(sums)")
    }

    /// Stretch a short profile back over every vertex, linearly.
    static func resample(_ values: [Double], to count: Int) -> [Double] {
        guard values.count > 1, count > 1 else { return Array(repeating: values.first ?? 0, count: count) }
        return (0..<count).map { i in
            let x = Double(i) * Double(values.count - 1) / Double(count - 1)
            let lo = Int(x.rounded(.down)), hi = min(lo + 1, values.count - 1)
            return values[lo] + (values[hi] - values[lo]) * (x - Double(lo))
        }
    }
}

// MARK: - Small helpers

extension CLLocationCoordinate2D {
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var out = [CLLocationCoordinate2D](repeating: .init(), count: pointCount)
        getCoordinates(&out, range: NSRange(location: 0, length: pointCount))
        return out
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension Route {
    /// Build a saved-ready Route from a plan. Shared by the map builder and the
    /// import paths so the two never drift on which fields get written.
    static func make(name: String, mode: RideMode, waypoints: [Coord], plan: RoutePlan, sights: [Sight] = []) -> Route {
        let route = Route(name: name)
        route.mode = mode
        route.waypointData = Blob.encode(waypoints)
        route.apply(plan)
        route.sightData = sights.isEmpty ? nil : Blob.encode(sights)
        route.walkLegData = plan.walk.flatMap(Blob.encode)
        return route
    }

    /// Write a plan's line, turns and figures onto this route. The climb data
    /// always follows the new line, never the old one.
    func apply(_ plan: RoutePlan) {
        polylineData = Blob.encode(plan.polyline)
        let gaps = plan.fallbackSegments.filter { Geo.distance($0[0].cl, $0[1].cl) > PCNRouting.gapEpsilon }
        fallbackData = gaps.isEmpty ? nil : Blob.encode(gaps)
        stepData = Blob.encode(plan.steps)
        distanceMeters = plan.distance
        footpathMeters = plan.footpathMeters
        elevationData = Blob.encode(plan.elevations)
        ascentMeters = plan.ascent
        descentMeters = plan.descent
        bikeRaw = plan.bike.rawValue
        expectedSeconds = plan.expected   // already costed with the plan's bike and walk metres
        difficulty = .rated(distanceMeters: distanceMeters, ascentMeters: ascentMeters)
        noBikeData = plan.noBikeCrossings.isEmpty ? nil : Blob.encode(plan.noBikeCrossings)
        walkData = plan.walkSegments.isEmpty ? nil : Blob.encode(plan.walkSegments)
        restStopData = nil   // found afresh for the new line by the route brief
        // walkLegData is left alone: a re-plan (bike, lit, closure) still ends at the same parking.
    }

    /// Reprice the saved line without relying on its original estimate.
    func currentExpectedSeconds(for today: BikeType, level: RiderLevel) -> Double {
        let walk = today == .pab && bike == today
            ? walkSegments.reduce(0) { $0 + (Geo.cumulative($1.coordinates).last ?? 0) } : 0
        return Routing.duration(distance: distanceMeters, ascent: ascentMeters, mode: mode, bike: today,
                                level: level, footpath: footpathMeters ?? 0, walk: walk)
    }
}

extension Routing {
    static func selfCheck() {
        let sight = Sight(name: "Cafe", category: "", lat: 1.3, lon: 103.8, offsetAlong: 120)
        let route = Route.make(name: "Test", mode: .leisure,
                               waypoints: [Coord(lat: 1.3, lon: 103.8)],
                               plan: RoutePlan(), sights: [sight])
        assert(route.sights.count == 1, "a route built for saving should retain its discovered sights")
        assert(route.sights.first?.name == "Cafe", "the retained sight should round-trip its data")

        // Re-planning a saved route replaces its climb data with the new line's.
        var hilly = RoutePlan(); hilly.distance = 1000; hilly.elevations = [0, 20, 0]
        let saved = Route.make(name: "Hill", mode: .moderate, waypoints: [], plan: hilly)
        var flat = RoutePlan(); flat.distance = 1200; flat.polyline = [Coord(lat: 1.3, lon: 103.8)]; flat.elevations = [5, 15, 5]
        saved.apply(flat)
        assert(saved.distanceMeters == 1200 && saved.polyline.count == 1, "re-plan must replace the line")
        assert(saved.ascentMeters == 10 && saved.elevations == [5, 15, 5], "re-plan kept the old climb chart: \(saved.elevations)")

        // A flat 1 km route (no ascent) at each mode's planning speed, in whole
        // seconds so the maths stays exact: 20 km/h, 18 km/h, 12.5 km/h.
        assert(duration(distance: 1000, ascent: 0, mode: .fast) == 180,
               "fast should plan 1 km flat at exactly 20 km/h")
        assert(duration(distance: 1000, ascent: 0, mode: .moderate) == 200,
               "moderate should plan 1 km flat at exactly 18 km/h")
        assert(duration(distance: 1000, ascent: 0, mode: .leisure) == 288,
               "leisure should plan 1 km flat at exactly 12.5 km/h, the midpoint of 10-15 km/h")
        assert(duration(distance: 1000, ascent: 0, mode: .moderate, walk: 300) > 300,
               "300 m of pushing must cost walking time, not cycling time")
        let rental = Route.make(name: "Rental", mode: .moderate, waypoints: [],
                                plan: RoutePlan(distance: 1000, bike: .rental))
        assert(rental.currentExpectedSeconds(for: .rental, level: .regular) == 200 + 8 * 60,
               "A saved rental trip must include pickup and parking once at normal bicycle pace")
        var kidsPlan = RoutePlan(); kidsPlan.distance = 1000; kidsPlan.bike = .kids
        kidsPlan.expected = duration(distance: 1000, ascent: 0, mode: .leisure, bike: .kids)
        let kidsRoute = Route(name: "Kids bike"); kidsRoute.mode = .leisure; kidsRoute.apply(kidsPlan)
        assert(kidsRoute.bike == .kids && kidsRoute.expectedSeconds == kidsPlan.expected,
               "apply must store the ETA of the plan's bike")

        // A route saved under an old speed table must not show its stale stored
        // estimate: the mode's current speed always wins for display/filtering.
        let legacy = Route(name: "Legacy Leisure")
        legacy.mode = .leisure
        legacy.distanceMeters = 1000
        legacy.ascentMeters = 0
        legacy.expectedSeconds = 999 // deliberately wrong, as if saved under an old formula
        assert(legacy.currentExpectedSeconds(for: .regular, level: .regular) == 288,
               "a stored route should recompute its estimate at the mode's current speed, not read the stale stored value")
        assert(legacy.bike == .regular, "a route saved before bike types reads as a bicycle")
        assert(duration(distance: 1000, ascent: 0, mode: .leisure, bike: .kids) > duration(distance: 1000, ascent: 0, mode: .leisure, bike: .road),
               "a kids' bike takes longer than a road bike")
        #if DEBUG
        for mode in RideMode.allCases {
            for bike in BikeType.allCases {
                let path = duration(distance: 1000, ascent: 0, mode: mode, bike: bike, level: .strong, footpath: 1000)
                assert(path - bike.rentalBufferSeconds >= 360 - 0.001, "\(mode) \(bike) exceeds 10 km/h on footpaths")
            }
        }
        let pushed = duration(distance: 1000, ascent: 0, mode: .fast, bike: .pab, level: .strong, footpath: 500, walk: 500)
        assert(abs(pushed - (72 + 360)) < 0.001, "500 m at 25 km/h and 500 m pushing once at 5 km/h")
        let slow = duration(distance: 1000, ascent: 0, mode: .leisure, bike: .kids, level: .beginner, footpath: 1000)
        assert(abs(slow - 3600 / 6.375) < 0.001, "a footpath cap must not speed up a slower bike")
        #endif
        var folded = RoutePlan(); folded.bike = .folding
        assert(Route.make(name: "F", mode: .moderate, waypoints: [], plan: folded).bike == .folding, "the bike is saved with the route")
        assert(legacy.expectedSeconds == 999,
               "the persisted expectedSeconds should stay untouched for compatibility")
    }
}

extension Routing {
    #if DEBUG
    static func selfCheckTimes() async {
        let stops = [103.800, 103.803, 103.805].map { Coord(lat: 1.380, lon: $0) }
        guard let gaps = try? await plan(through: stops, mode: .fast) else { return assertionFailure("missing fallback plan") }
        let unmapped = Route.make(name: "Gaps", mode: .fast, waypoints: stops, plan: gaps)
        assert(Blob.decode([[Coord]].self, unmapped.fallbackData) == [[stops[0], stops[1]], [stops[1], stops[2]]])
        unmapped.apply(RoutePlan())
        assert(unmapped.fallbackData == nil, "a new plan must clear old gaps")

        let pins = [Coord(lat: 1.305, lon: 103.833), Coord(lat: 1.2847, lon: 103.8443)]
        var sawFootpath = false
        for (mode, speed) in [(RideMode.fast, 20.0), (.moderate, 18.0), (.leisure, 12.5)] {
            guard let trip = try? await plan(through: pins, mode: mode, bike: .rental, level: .beginner) else {
                return assertionFailure("timing plan failed for \(mode)")
            }
            let path = await RoutePathKind.distances(trip.polyline).paths[.footpath] ?? 0
            sawFootpath = sawFootpath || path > 0
            let saved = Route.make(name: "Times", mode: mode, waypoints: pins, plan: trip)
            assert(saved.footpathMeters == path)
            let other = trip.distance - path + 10 * trip.ascent
            var previous = Double.infinity
            for (level, factor) in [(RiderLevel.beginner, 0.85), (.regular, 1.0), (.strong, 1.15)] {
                let seconds = path * 0.36 + other * 3.6 / (speed * factor)
                let rental = saved.currentExpectedSeconds(for: .rental, level: level)
                assert(abs(rental - seconds - 480) < 0.001 && rental < previous)
                assert(abs(saved.currentExpectedSeconds(for: .regular, level: level) - seconds) < 0.001)
                assert(abs(trip.seconds(mode: mode, bike: .rental, level: level) - rental) < 0.001)
                if level == .beginner { assert(abs(trip.expected - rental) < 0.001) }
                previous = rental
            }
        }
        assert(sawFootpath, "the timing check needs a mixed route")
    }
    #endif

    /// Plan-level no-bike checks (spec 6a), async because planning is.
    static func selfCheckNoBike() async {
        #if DEBUG
        let from = Coord(lat: 1.398549, lon: 103.906509)
        let to = Coord(lat: 1.398236, lon: 103.906258)
        let reverse = try? await plan(through: [from, to], mode: .fast)
        assert(reverse?.reversesOneWay == true, "flag a fallback against traffic")
        #endif
        // Pins out in the strait: no road within reach, so the leg is straight, across a toy expressway.
        let toy = [NoBikeLine(kind: "expressway", name: "Toy", pts: [Coord(lat: 1.19, lon: 103.905), Coord(lat: 1.21, lon: 103.905)])]
        let sea = try? await plan(through: [Coord(lat: 1.20, lon: 103.90), Coord(lat: 1.20, lon: 103.91)], mode: .fast, noBikeLines: toy)
        assert(sea?.noBikeCrossings.count == 1, "a straight fallback leg across a no-bike line must be flagged: \(sea?.noBikeCrossings ?? [])")

        // The road network crosses the PIE at Toa Payoh on a bridge or underpass: never flagged.
        let real = try? await plan(through: [Coord(lat: 1.3283, lon: 103.8466), Coord(lat: 1.3318, lon: 103.8466)], mode: .fast)
        assert(real?.noBikeCrossings.isEmpty == true && (real?.polyline.count ?? 0) > 2,
               "a real network route across the PIE must not be flagged: \(real?.noBikeCrossings ?? [])")

        // Jurong East → Clementi: a PAB finds a way, by road where it can; any footpath on it is walked.
        let je = Coord(lat: 1.3331, lon: 103.7422), cl = Coord(lat: 1.3151, lon: 103.7652)
        let pab = try? await plan(through: [je, cl], mode: .moderate, bike: .pab)
        assert((pab?.polyline.count ?? 0) > 2 && pab?.bike == .pab, "a PAB must get a route Jurong East → Clementi")

        // The first road leg of this QA route includes a 13 m footpath.
        let pins = [Coord(lat: 1.3205657895, lon: 103.9128584543), Coord(lat: 1.2835948268, lon: 103.8205073937)]
        guard let shortWalk = try? await plan(through: pins, mode: .moderate, bike: .pab) else {
            return assertionFailure("PAB footpath route failed")
        }
        let walked = shortWalk.walkSegments.map { Geo.cumulative($0.coordinates).last ?? 0 }
        assert(walked.contains { $0 > 0 && $0 < 15 }, "missing short footpath: \(walked)")
        let saved = Route.make(name: "PAB", mode: .moderate, waypoints: pins, plan: shortWalk)
        assert(saved.walkClosures.count == saved.walkSegments.count && saved.walkClosures.allSatisfy { $0.kind == .noCycling && !$0.circles.isEmpty },
               "each walked stretch becomes one walk-your-bike zone")

        // Saved routes: none saved = none shown; crossings round-trip.
        assert(Route(name: "Old").noBikeCrossings.isEmpty, "a route saved before no-bike data must show no warning")
        var p = RoutePlan(); p.noBikeCrossings = [Coord(lat: 1.3, lon: 103.8)]
        assert(Route.make(name: "X", mode: .moderate, waypoints: [], plan: p).noBikeCrossings.count == 1)

        // Rest stops: none saved = none; two round-trip.
        assert(Route(name: "Old").restStops.isEmpty, "a route saved before rest stops must have none")
        let withStops = Route(name: "Stops")
        withStops.restStopData = Blob.encode([RestStop(name: "A", lat: 1.3, lon: 103.8, offsetAlong: 5000, amenities: ["drinkingWater"]),
                                              RestStop(name: "B", lat: 1.31, lon: 103.8, offsetAlong: 9000, amenities: ["toilets"], warning: "No water for 8 km — fill up here")])
        assert(Route(name: "Old").scenic == 0.5, "an old saved route reads as midway scenic")
        let tuned = Route(name: "Tuned"); tuned.scenic = 0.2
        assert(tuned.scenic == 0.2 && tuned.scenicRaw == 0.2)
        assert(RouteBuilderView.extraLabel(scenic: 10_030, direct: 10_000) == nil, "under 50 m extra is hidden")
        assert(RouteBuilderView.extraLabel(scenic: 11_200, direct: 10_000) == "+1.2 km")
        assert(withStops.restStops.map(\.name) == ["A", "B"] && withStops.restStops[1].warning != nil, "rest stops must round-trip")
    }
}

