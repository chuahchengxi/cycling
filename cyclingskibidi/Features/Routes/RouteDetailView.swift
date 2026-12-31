//
//  RouteDetailView.swift
//  cyclingskibidi
//
//  Second screen on the board: the route drawn on a map, with a sheet that sits
//  low showing distance / time / difficulty and START, and expands to the full
//  brief — climb totals, elevation graph, and every obstacle riders have marked
//  along the way.
//

import SwiftUI
import SwiftData
import MapKit

struct RouteDetailView: View {
    let route: Route

    @Environment(Trip.self) private var trip
    @Environment(\.modelContext) private var context
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var sideways: Bool { verticalSizeClass == .compact }
    @Query private var obstacles: [Obstacle]
    @Environment(\.riderLevel) private var level
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    private var profile: RiderProfile { RiderProfile.decode(profileRaw) ?? RiderProfile() }

    @State private var sheetShown = true
    @State private var startPending = false
    /// Back closes the brief first, then pops: a sheet left up slides away only after the pop.
    @State private var backPending = false
    /// A place tapped on the map, shown as Kit's card above it.
    @State private var tapped: Sight?
    /// The full place sheet (notes, Apple's place card), from the card's Details.
    @State private var detailSight: Sight?
    @State private var detent: PresentationDetent = {
        #if DEBUG
        if Demo.screen == "detail-full" || Demo.screen == "ride-park-full" { return .large }
        #endif
        return SheetView.collapsedDetent
    }()
    @State private var briefHeight = SheetView.collapsedHeight
    @State private var focus: MapFocus?
    @State private var movedMap = false
    /// Bundled closures and the rider's own closed marks this route rides — checked when opened.
    @State private var closureHits: (active: [Closure], expired: [Closure]) = ([], [])
    @State private var replanning = false
    @State private var confirmClosedStart = false
    /// The last re-plan still crossed a closure (no way round).
    @State private var replanFailed = false
    @State private var bikeNote: String?
    @State private var gapCheck: (id: [AnyHashable], gap: Bool, reverse: Bool)?
    @State private var startWhenChecked: [AnyHashable]?
    /// Deleted from the list while this screen's work was still running: touching it would crash.
    private var gone: Bool { route.modelContext == nil }
    private var gapID: [AnyHashable] { [route.polylineData, route.waypointData, route.fallbackData, route.bike, profile.bike] }
    private var startStatus: (allowed: Bool, warning: String?) {
        Self.startStatus(planned: route.bike, bike: profile.bike, gap: gapCheck?.id == gapID ? gapCheck?.gap : nil,
                         reverse: gapCheck?.reverse == true)
    }

    private static func startStatus(planned: BikeType, bike: BikeType, gap: Bool?, reverse: Bool = false) -> (allowed: Bool, warning: String?) {
        if bike.restricted && planned != bike { return (false, "No route for this bike.") }
        guard let gap else { return (false, nil) }
        if reverse { return (false, "This route goes against traffic.") }
        return (true, gap ? "Straight line with no mapped path." : nil)
    }

    /// What the Lit route re-plan did; set once it has run.
    @State private var litNote: String?
    @State private var kitByModel = false
    /// Saving a quick route: it gets a name and joins Routes.
    /// The brief closes first, then the screen asks: a question on the brief would go when the phone turns.
    @State private var naming = false
    @State private var askName = false
    @State private var saveName = ""
    /// The title was tapped: where the route starts and ends, under the bar.
    @State private var showEnds = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ends: (start: String, finish: String)?

    private static var statusBarHeight: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 0
    }

    /// Kit's after-dark line for riding this now (Review: rides starting after dark get no sunset maths).
    private var night: String? {
        route.polyline.first.flatMap { SheetView.nightLine(start: Sun.now, seconds: route.currentExpectedSeconds(for: profile.bike, level: level), at: $0) }
    }
    private var lowHeight: CGFloat {
        let kidsFast = RoutePathKind.kidsWarning(bike: profile.bike, mode: route.mode) != nil
        return dynamicTypeSize.isAccessibilitySize || kidsFast ? SheetView.tallHeight : briefHeight
    }
    private var lowDetent: PresentationDetent { .height(lowHeight) }

    private var blockingClosures: [Closure] { closureHits.active.filter { $0.kind == .closure } }

    /// Obstacles within 60 m of the line — the ones that will actually be ridden past.
    private var nearby: [Obstacle] {
        let poly = route.polyline.coordinates
        guard poly.count > 1 else { return [] }
        let cum = Geo.cumulative(poly)
        return obstacles.filter(\.isActive).filter {
            (Geo.snap($0.coordinate, to: poly, cumulative: cum)?.lateral ?? .greatestFiniteMagnitude) < 60
        }
    }

    var body: some View {
        OfflineMap(lines: [MapLine(coords: route.polyline.coordinates, color: .systemBlue, width: 6)]
                   // Park and walk: the walk on from the parking, dashed like the PAB push stretches.
                   + (route.walkLeg.map { [MapLine(coords: $0.polyline.coordinates, color: UIColor(KitColor.ink), width: 4, dashed: true)] } ?? []),
                   discs: closureHits.active.flatMap { c in
                       c.circles.map { MapDisc(center: .init(latitude: $0.lat, longitude: $0.lon), radius: $0.radiusM,
                                               color: .systemRed.withAlphaComponent(c.kind == .closure ? 0.3 : 0.15)) }
                   },
                   pins: mapPins, focus: focus, showsUser: true, onUserMove: { movedMap = true },
                   covered: UIEdgeInsets(top: 56, left: 0, bottom: sideways ? 0 : lowHeight + 14, right: 0))
        .ignoresSafeArea(edges: sideways ? [.vertical, .trailing] : .all)   // sideways it starts beside the panel
        // The brief was measured, or the phone turned: frame again, unless the rider has moved the map.
        // Once a turn of the phone has settled, so it fits the map's new shape.
        .task(id: [lowHeight, sideways ? 1 : 0]) {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled, !movedMap { frameRoute() }
        }
        // The map fills the screen; Back and the title float on their own glass (no bar blur).
        .toolbarVisibility(.hidden, for: .navigationBar, .tabBar)
        .navigationBarBackButtonHidden(true)
        .overlay(alignment: .top) {
            VStack(spacing: 10) {
                MapTopBar(title: route.name, onBack: { backPending = true; sheetShown = false },
                          onTitle: { withAnimation(.snappy) { showEnds.toggle() } }, titleExpanded: showEnds) {
                    if route.isQuick {
                        Button("Save") { saveName = ""; naming = true; sheetShown = false }
                            .font(.headline).padding(.horizontal, 16).frame(minHeight: 48).mapGlass(.capsule)
                    }
                }
                if showEnds {
                    endsCard.transition(reduceMotion ? .opacity : .scale(scale: 0.9, anchor: .top).combined(with: .opacity))
                }
            }
            // Opened from an active search, iOS keeps that hidden search bar's space: sit under the status bar regardless.
            .padding(.top, Self.statusBarHeight)
            .ignoresSafeArea(.container, edges: .top)
        }
        .task { let found = await RoutePlace.ends(of: route); withAnimation(.smooth) { ends = found } }
        .task(id: gapID) {
            let id = gapID, line = route.polyline, bike = profile.bike
            let pins = route.waypoints, fallbacks = route.fallbackData
            let connectors = await PCNDataset.graph()
            let roads = await RoadNetwork.graph()
            let (gap, reverse) = await Task.detached {
                let reverse = zip(line, line.dropFirst()).contains { roads?.reversesOneWay($0, $1, bike: bike) == true }
                return (fallbacks != nil || Self.hasLongGap(line, waypoints: pins, connectors: connectors, roads: roads), reverse)
            }.value
            guard !Task.isCancelled, gapID == id else { return }
            gapCheck = (id, gap, reverse)
            if startWhenChecked == id {
                startWhenChecked = nil
                if !gap && !reverse { start() }
            }
        }
        .sensoryFeedback(.selection, trigger: showEnds)
        #if DEBUG
        .onAppear { if Demo.screen == "detail-ends" { showEnds = true } }
        .task { if Demo.screen == "ride-park-go" { try? await Task.sleep(for: .seconds(2)); start() } }
        .task { if Demo.screen == "detail-tap" { try? await Task.sleep(for: .seconds(2)); tapped = route.sights.first } }
        #endif
        // The floating MapTopBar is the only bar here: the native one would draw a second title and Back.
        .onAppear {
            frameRoute()
            checkClosures()
            // Planned for another bike (or before bike types, as a bicycle): re-plan for today's.
            if route.bike != profile.bike, route.waypoints.count >= 2 { replan(forBike: true) }
        }
        .task {
            // Kit's picks are found afresh on every open: what's open and what's
            // closed depends on when you ride, not on when the route was planned.
            // The ride uses what this saves.
            guard route.mode != .fast, route.polyline.count > 1 else { return }
            await pick()
        }
        .alert("Save this route", isPresented: $askName) {
            TextField("Route name", text: $saveName)
            Button("Save") {
                let name = saveName.trimmed
                route.name = name.isEmpty ? "Route \(route.createdAt.formatted(date: .abbreviated, time: .shortened))" : name
                route.isQuick = false
                try? context.save()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("It moves from Quick routes to your Routes.") }
        .onChange(of: askName) { if !askName { naming = false; sheetShown = true } }
        .mapPanel(isPresented: $sheetShown, onDismiss: {
            // Begin navigation only once the brief sheet is fully dismissed.
            // Presenting the navigate cover while this sheet is still up is the
            // "the current sheet is blocking the next one" failure.
            if startPending {
                startPending = false
                if startStatus.allowed { trip.begin(route, bike: profile.bike, level: level) }
                else { sheetShown = true }
            }
            if backPending { backPending = false; dismiss() }
            else if naming { askName = true }
        }) {
            SheetView(route: route, obstacles: nearby, closures: closureHits, replanning: replanning, kitByModel: kitByModel, bikeNote: bikeNote,
                      startStatus: startStatus, bike: profile.bike, restLevel: level,
                      night: night, litNote: litNote, onLitRoute: { replan(lit: true) },
                      onRideToDoor: route.walkLeg == nil ? nil : { rideToDoor() },
                      currentDetent: sideways ? .constant(.large) : $detent,
                      onBriefHeight: { briefHeight = $0 }, onStart: {
                // Saved routes are rechecked at ride start too: a closure may have begun since opening.
                checkClosures()
                replanFailed = false
                if blockingClosures.isEmpty { start() } else { confirmClosedStart = true }
            }, onReplan: { replan() }, onAddStop: addStop, onRemoveStop: removeStop)
            .confirmationDialog(closedStartTitle, isPresented: $confirmClosedStart, titleVisibility: .visible) {
                if !replanFailed { Button(blockingClosures.count == 1 ? "Re-plan around it" : "Re-plan around them") { replan(thenStart: true) } }
                Button("Ride anyway") { start() }
                Button("Cancel", role: .cancel) {}
            }
            // From the brief: only the topmost sheet can present another.
            .sheet(item: $detailSight) { SightSheet(sight: $0) }
            .presentationDetents([lowDetent, .large], selection: $detent)
            .onChange(of: lowDetent, initial: true) { if detent != .large { detent = lowDetent } }
            .presentationBackgroundInteraction(.enabled)
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled()
        }
    }

    /// Start and finish, flagged like their pins. Glass, as it floats over the map like the bar.
    private var endsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            endRow("Start", ends?.start, symbol: "flag.fill", tint: .green)
            Divider()
            endRow("Destination", ends?.finish, symbol: "flag.checkered", tint: .red)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mapGlass(.rect(cornerRadius: 24))
        .padding(.horizontal, 16)
        .onTapGesture { withAnimation(.snappy) { showEnds = false } }
    }

    private func endRow(_ label: String, _ place: String?, symbol: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 32, height: 32).background(tint, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(place ?? "Finding the place…").font(.body).foregroundStyle(place == nil ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)   // "Finding…" fades into the place
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var mapPins: [MapPin] {
        var pins: [MapPin] = []
        if let start = route.polyline.first {
            pins.append(MapPin(id: "start", coordinate: start.cl, title: "Start", look: .marker(symbol: "flag.fill", tint: .systemGreen)))
        }
        if let leg = route.walkLeg {
            pins.append(MapPin(id: "parking", coordinate: leg.parking.coord.cl, title: leg.parking.name, look: .marker(symbol: "parkingsign", tint: .systemBlue)))
            pins.append(MapPin(id: "finish", coordinate: leg.destination.cl, title: leg.destinationName, look: .marker(symbol: "flag.checkered", tint: .systemRed)))
        } else if let end = route.polyline.last {
            pins.append(MapPin(id: "finish", coordinate: end.cl, title: "Finish", look: .marker(symbol: "flag.checkered", tint: .systemRed)))
        }
        pins += nearby.map { o in
            MapPin(id: o.pinID, coordinate: o.coordinate, title: o.kind.rawValue, look: .view(AnyView(ObstacleBadge(kind: o.kind))))
        }
        pins += route.restStops.map { r in
            MapPin(id: "rest-\(r.id.uuidString)", coordinate: r.coordinate, title: "Rest stop, \(r.name)",
                   look: .view(AnyView(PlacePin(category: r.amenities.contains("drinkingWater") ? "drinkingWater" : r.amenities.first ?? "", name: r.name))),
                   onTap: { tapped = Sight(name: r.name, category: r.amenities.first ?? "", lat: r.coordinate.latitude, lon: r.coordinate.longitude,
                                           note: "Rest stop: " + r.amenities.map { Discovery.icon(for: $0).label.lowercased() }.formatted()) })
        }
        pins += route.sights.map { s in
            MapPin(id: s.id.uuidString, coordinate: s.coordinate, title: s.name, look: .view(AnyView(SightBadge(sight: s))), onTap: { tapped = s })
        }
        if let s = tapped {
            pins.append(.callout(for: s, onClose: { tapped = nil }, onMore: { tapped = nil; detailSight = s }))
        }
        return pins
    }

    private var closedStartTitle: String {
        let what = blockingClosures.count == 1 ? blockingClosures[0].name : "\(blockingClosures.count) closures"
        return replanFailed ? "Couldn't find a way round \(what)" : "\(what) \(blockingClosures.count == 1 ? "is" : "are") closed on this route"
    }

    private func start() {
        guard startStatus.allowed else { return }
        startPending = true
        sheetShown = false
    }

    private func checkClosures() {
        closureHits = Closures.hits(route.polyline, in: Closures.bundled() + Closures.marked + route.walkClosures, on: Closures.now)
    }

    private static func replanLit(_ requested: Bool?, saved: Bool?) -> Bool {
        requested ?? saved ?? false
    }

    /// Re-plan the saved route through its waypoints; routing now bends round active closures.
    private func replan(thenStart: Bool = false, forBike: Bool = false, lit requested: Bool? = nil,
                        pins: [Coord]? = nil, dropWalk: Bool = false) {
        guard !replanning else { return }
        replanning = true
        startWhenChecked = nil
        let bike = profile.bike
        let lit = Self.replanLit(requested, saved: route.lit)
        Task {
            defer { replanning = false }
            let plan: RoutePlan?
            do {
                plan = try await Routing.plan(through: pins ?? route.waypoints, mode: route.mode, context: profile.today, scenic: route.scenic, bike: bike, level: level, lit: lit)
            } catch {
                plan = nil
                bikeNote = error.localizedDescription   // no legal way for this bike: say so, keep the old line
            }
            guard !gone else { return }
            if let plan, plan.polyline.count > 1 {
                // Commit edits only once their replacement geometry is available.
                if let pins { route.waypointData = Blob.encode(pins) }
                if dropWalk { route.walkLegData = nil }
                litNote = requested == true ? Self.litMessage(plan, previous: route.polyline) : nil
                route.lit = lit
                route.apply(plan)   // new line, turns and climb chart together
                bikeNote = forBike ? "Re-planned for your \(bike.phrase)." : nil
                // Sights follow the new line: found afresh for Leisure, offline.
                await pick()
                checkClosures()
                frameRoute()
            }
            guard thenStart else { return }
            // Only start if the new line is actually clear; otherwise ask again, honestly.
            checkClosures()
            if !blockingClosures.isEmpty { replanFailed = true; confirmClosedStart = true }
            else if gapCheck?.id != gapID { startWhenChecked = gapID }
            else if startStatus.warning == nil { start() }
        }
    }

    private static func litMessage(_ plan: RoutePlan, previous: [Coord]) -> String {
        guard plan.lit else { return "A lit way would be over 30 % longer, so I kept this one." }
        let same = previous.elementsEqual(plan.polyline) { $0.lat == $1.lat && $0.lon == $1.lon }
        return same ? "This is already the best-lit way I know." : "I've moved it onto lit ways."
    }

    /// Drop the park-and-walk: the last pin moves from the parking to the place itself.
    private func rideToDoor() {
        var pins = route.waypoints
        guard let leg = route.walkLeg, pins.count >= 2 else { return }
        pins[pins.count - 1] = leg.destination
        replan(pins: pins, dropWalk: true)
    }

    /// Ride to a sight: it becomes a pin between the two pins it falls between, then re-plan.
    private func addStop(_ sight: Sight) {
        Task {
            let roads = await RoadNetwork.graph()
            let pins = route.waypoints, line = route.polyline, bike = profile.bike
            guard !replanning, pins.count >= 2, !Self.isPin(sight, in: pins) else { return }
            let updated = await Task.detached {
                let shape = sight.osmID.flatMap { Discovery.facts[$0] }.flatMap {
                    $0.isLarge || !$0.shape.isEmpty ? $0.shape : nil
                }
                // Use the router's 15 m tolerance for treating a point as already on the network.
                let near = roads?.nearest(Coord(sight.coordinate), radius: PCNRouting.gapEpsilon, bike: bike) != nil
                return Self.adding(sight, to: pins, line: line.coordinates, shape: shape, nearRoad: near)
            }.value
            guard !gone, route.waypoints == pins, route.polyline == line else { return }
            replan(pins: updated)
        }
    }

    nonisolated private static func adding(_ sight: Sight, to pins: [Coord], line: [CLLocationCoordinate2D],
                                          shape: [Coord]?, nearRoad: Bool) -> [Coord] {
        let cum = Geo.cumulative(line)
        var stop = Coord(sight.coordinate), along = sight.offsetAlong
        if !nearRoad, let shape,
           let snap = Discovery.closestApproach(sight, shape: shape, line: line, cumulative: cum) {
            stop = Coord(snap.coordinate)
            stop.stopID = Coord.stopNumber(sight.osmID)
            along = snap.along
        }
        // Snap each pin forward from the last, so an out-and-back's return pins get return-leg distances.
        var from = 0
        let alongs = pins.map { p -> Double in
            guard let s = Geo.snap(p.cl, to: line, cumulative: cum, from: from) else { return 0 }
            from = s.index
            return s.along
        }
        var updated = pins
        updated.insert(stop, at: stopIndex(along: along, pinAlongs: alongs))
        return updated
    }

    /// Drop a sight: a pin placed on it goes (never the start or finish), else it leaves the picks.
    private func removeStop(_ sight: Sight) {
        let pins = route.waypoints
        let kept = pins.enumerated().filter { i, p in
            i == 0 || i == pins.count - 1 || !Self.matches(p, sight)
        }.map(\.element)
        if kept.count < pins.count {
            replan(pins: kept)
        } else {
            let left = route.sights.filter { $0.id != sight.id }
            route.sightData = left.isEmpty ? nil : Blob.encode(left)
            try? context.save()
        }
    }

    nonisolated static let pinRadius: Double = 30
    nonisolated static func isPin(_ sight: Sight, in pins: [Coord]) -> Bool {
        pins.contains { matches($0, sight) }
    }

    nonisolated private static func matches(_ pin: Coord, _ sight: Sight) -> Bool {
        if let id = pin.stopID { return id == Coord.stopNumber(sight.osmID) }
        return Geo.distance(pin.cl, sight.coordinate) <= pinRadius
    }
    /// Where a stop `along` metres into the ride goes among pins at `pinAlongs`: after the
    /// last pin before it, never before the start or after the finish.
    nonisolated static func stopIndex(along: Double, pinAlongs: [Double]) -> Int {
        let after = pinAlongs.dropFirst().dropLast().firstIndex { $0 >= along } ?? pinAlongs.count - 1
        return max(1, min(after, pinAlongs.count - 1))
    }

    /// Older saves have no fallback list. Check each straight waypoint leg, ignoring stored altitude and stop IDs.
    nonisolated static func hasLongGap(_ line: [Coord], waypoints: [Coord] = [], connectors: PCNGraph, roads: RoadGraph?) -> Bool {
        zip(line, line.dropFirst()).contains { a, b in
            let distance = Geo.distance(a.cl, b.cl)
            guard distance > PCNRouting.gapEpsilon else { return false }
            guard distance > 500 || line.count == 2 || zip(waypoints, waypoints.dropFirst()).contains(where: {
                $0.lat == a.lat && $0.lon == a.lon && $1.lat == b.lat && $1.lon == b.lon
            }) else { return false }
            return RoutePathKind.distances([a, b], connectors: connectors, roads: roads).paths[.unknown] != nil
        }
    }

    #if DEBUG
    static func selfCheck() {
        let failed = startStatus(planned: .regular, bike: .pab, gap: false)
        assert(!failed.allowed && failed.warning != nil, "a failed bike change must explain why Start is disabled")
        assert(!startStatus(planned: .pab, bike: .tricycle, gap: false).allowed)
        assert(startStatus(planned: .pab, bike: .pab, gap: false).allowed)
        assert(!startStatus(planned: .regular, bike: .regular, gap: nil).allowed, "wait for the current line's gap check")
        assert(!startStatus(planned: .regular, bike: .regular, gap: true, reverse: true).allowed, "block a saved route against traffic")
        let fallback = startStatus(planned: .regular, bike: .regular, gap: true)
        assert(fallback.allowed && fallback.warning != nil, "warn beside Start without blocking a straight fallback")

        let a = Coord(lat: 1.30, lon: 103.8), b = Coord(lat: 1.31, lon: 103.8)
        let line = [a, b]
        assert(replanLit(nil, saved: true), "editing a lit route must keep its lighting preference")
        assert(!replanLit(false, saved: true) && replanLit(true, saved: nil))
        assert(!replanLit(nil, saved: nil))
        let lit = RoutePlan(polyline: line, lit: true)
        assert(litMessage(lit, previous: [Coord(a.cl, alt: 4), b]) == "This is already the best-lit way I know.")
        assert(litMessage(lit, previous: [a, Coord(lat: 1.305, lon: 103.81), b]) == "I've moved it onto lit ways.")

        let lake = Sight(name: "Lake", lat: 1.307, lon: 103.81, osmID: "w692147571")
        let shore = Coord(lat: 1.304, lon: 103.8001)
        let pins = adding(lake, to: line, line: line.coordinates, shape: [shore], nearRoad: false)
        assert(Geo.distance(pins[1].cl, Coord(lat: 1.304, lon: 103.8).cl) < 1)
        let saved = Blob.decode([Coord].self, Blob.encode(pins))!
        assert(isPin(lake, in: saved) && saved.filter { !matches($0, lake) } == line)
        let cafe = Sight(name: "Cafe", lat: 1.304, lon: 103.8001, osmID: "n692147571")
        assert(!isPin(cafe, in: saved), "a nearby place must not remove the lake stop")
        assert(adding(cafe, to: line, line: line.coordinates, shape: nil, nearRoad: false)[1] == Coord(cafe.coordinate))
        assert(adding(lake, to: line, line: line.coordinates, shape: [shore], nearRoad: true)[1] == Coord(lake.coordinate))
        do {
            let a = Coord(lat: 1.3, lon: 103.8), b = Coord(lat: 1.3, lon: 103.81), c = Coord(lat: 1.3, lon: 103.82)
            let connectors = PCNGraph(polylines: [[a, b]])
            assert(!hasLongGap([a, b], connectors: connectors, roads: nil), "a long mapped edge is fine")
            assert(hasLongGap([a, b, c], connectors: connectors, roads: nil), "warn about a gap within a longer trip")
            let stops = [103.800, 103.803, 103.805].map { Coord(lat: 1.380, lon: $0) }
            let elevated = stops.map { Coord($0.cl, alt: 5) }
            assert(hasLongGap(elevated, waypoints: stops, connectors: connectors, roads: nil), "warn for short unmapped legs on an old save")
            let short = [Coord(lat: 1.380, lon: 103.800), Coord(lat: 1.380, lon: 103.801)]
            assert(hasLongGap(short, connectors: connectors, roads: nil), "a short straight fallback still needs a warning")
        }
        assert(stopIndex(along: 500, pinAlongs: [0, 1000]) == 1, "between start and finish")
        assert(stopIndex(along: 1000, pinAlongs: [0, 1000, 2000]) == 1, "insert before an equal offset")
        assert(stopIndex(along: 1500, pinAlongs: [0, 1000, 2000]) == 2, "after the middle pin")
        assert(stopIndex(along: 200, pinAlongs: [0, 1000, 2000]) == 1, "before the middle pin")
        assert(stopIndex(along: 9000, pinAlongs: [0, 1000, 2000]) == 2, "never after the finish")
    }
    #endif

    /// Kit's quick picks now, saved; the model's later if it answers for this same line.
    private func pick() async {
        guard route.mode != .fast, route.polyline.count > 1 else { return }
        let (line, mode, profile, level) = (route.polyline, route.mode, profile, level)
        let (found, stops) = await Task.detached {
            (Kit.picks(along: line, mode: mode, profile: profile), RestStops.along(line, mode: mode, level: level))
        }.value
        guard !gone, route.polyline == line else { return }
        kitByModel = false
        route.sightData = found.quick.isEmpty ? nil : Blob.encode(found.quick)
        route.restStopData = stops.isEmpty ? nil : Blob.encode(stops)
        try? context.save()
        Task {
            // Not once the ride has started: it already copied the quick picks, and the
            // saved route should show what's being ridden.
            guard let better = await KitModel.refine(line: line, quick: found.quick, candidates: found.candidates, profile: profile),
                  !gone, route.polyline == line, trip.route == nil else { return }
            route.sightData = Blob.encode(better)
            kitByModel = true
            try? context.save()
        }
    }

    /// Fit the whole route on screen with a little air around it.
    private func frameRoute() {
        focus = .fit(route.polyline.coordinates + (route.walkLeg?.polyline.coordinates ?? []), sheetHeight: sideways ? 0 : lowHeight)
    }
}

struct ObstacleBadge: View {
    let kind: ObstacleKind

    var body: some View {
        // Kit's hazard look, as on Your marks: gold (terracotta for a closed path), ink glyph and ring.
        Image(systemName: kind.symbol)
            .font(.caption.bold())
            .foregroundStyle(KitColor.ink)
            .padding(6)
            .background(kind == .closed ? KitColor.terracotta : KitColor.gold, in: .circle)
            .overlay(Circle().strokeBorder(KitColor.ink, lineWidth: 2))
            .kitSurface()
            .shadow(radius: 2)
    }
}

/// A readable name for a spot on the route, from the bundled places (no network).
enum RoutePlace {
    static func ends(of route: Route) async -> (start: String, finish: String)? {
        guard let a = route.polyline.first, let b = route.polyline.last else { return nil }
        async let start = name(a), finish = name(b)
        return await (start, finish)
    }

    static func name(_ c: Coord) async -> String {
        // Not bike parking: 26k racks would make every end "Near Bike racks".
        let near = Discovery.places.lazy.filter { $0.category != "bikeParking" }
            .min { Geo.distance($0.coordinate, c.cl) < Geo.distance($1.coordinate, c.cl) }
        return near.map { "Near \($0.name)" } ?? String(format: "%.5f, %.5f", c.lat, c.lon)
    }
}
