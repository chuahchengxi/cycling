//
//  RouteBuilderView.swift
//  cyclingskibidi
//
//  Build your own route: drop pins, and every pin is pulled onto the nearest
//  real road before the leg is drawn, so the saved line is rideable rather than
//  a straight hop between taps.
//

import SwiftUI
import SwiftData
import MapKit

struct RouteBuilderView: View {
    @Environment(\.riderLevel) private var level
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    var onSaved: (() -> Void)? = nil
    /// Ride without saving: the route is kept as a quick route and opened like any other.
    var onQuick: ((Route) -> Void)? = nil

    /// The mode CreateRouteFlow sent us in, kept as the map builder's starting
    /// point; the segmented control below can then move it to any of the three.
    @State private var mode: RideMode
    @State private var focus: MapFocus?
    @State private var movedMap = false
    @State private var framingLoop = false
    @State private var mapRegion: MKCoordinateRegion?
    @State private var waypoints: [Coord] = []
    @State private var plan = RoutePlan()
    @State private var planning = false
    /// Direct ↔ Scenic (Leisure only); the plan follows on release.
    @State private var scenic = Route.defaultScenic
    /// Direct distance for the current pins, planned once per pin change.
    @State private var direct: (waypoints: [Coord], distance: Double)?
    @State private var draggingScenic = false
    /// The scenic value the current plan was asked for, so a settled slider doesn't re-plan twice.
    @State private var plannedScenic = Route.defaultScenic
    @State private var error: String?
    @State private var name = ""
    /// Save tapped: the panel closes, then the screen asks for the name. A question on the panel would go when the phone turns.
    @State private var naming = false
    @State private var askName = false
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 28
    @State private var planTask: Task<Void, Never>?
    /// Bumped on every replan; a background continuation only applies its result
    /// if this still matches, so a stale plan or sights fetch can never clobber
    /// a newer mode/waypoint selection.
    @State private var generation = 0

    /// Leisure sights discovered along the current plan. `nil` means "not
    /// searched yet" (or cleared by a mode switch); `[]` means "searched, found
    /// none" — the two need different inline copy.
    @State private var sights: [Sight]?
    @State private var sightsLoading = false
    @State private var selectedSight: Sight?
    /// A place tapped on the map: Kit's card over the map, Details opens the full sheet.
    @State private var tapped: Sight?
    /// A numbered stop tapped on the map, with the place it's at.
    @State private var tappedStop: (index: Int, place: String?)?
    @State private var editingInterests = false
    /// The collapsed sheet's content, measured: the small detent fits it exactly.
    @State private var topHeight: CGFloat = 200
    @State private var detent: PresentationDetent = .height(226)
    // Leave room for map taps when the figures stack. The rest scrolls.
    private var collapsedHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? min(topHeight + 26, 240) : topHeight + 26 }
    private var collapsed: PresentationDetent { .height(collapsedHeight) }
    /// The model's picks replaced the quick ones for the current line.
    @State private var kitByModel = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var day = Closures.sg.startOfDay(for: Closures.now)
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""

    /// Search the bundled places, so a route can start from a name instead of a lucky tap.
    @State private var query = ""
    @State private var searching = false
    @State private var results: [Sight] = []
    /// The last search that has finished: with no results, it says so.
    @State private var searched = ""
    @State private var searchTask: Task<Void, Never>?

    init(mode: RideMode = .moderate, onSaved: (() -> Void)? = nil, onQuick: ((Route) -> Void)? = nil) {
        _mode = State(initialValue: mode)
        self.onSaved = onSaved
        self.onQuick = onQuick
    }

    var body: some View {
        NavigationStack {
            map
            // The map runs under the bar; the title and buttons float over it.
            .toolbarBackground(.hidden, for: .navigationBar)
            .noTopEdgeBlur()   // the map fills the screen, no blur under the bar
            .navigationTitle(onQuick == nil ? "New route" : "Draw a route")
            .navigationBarTitleDisplayMode(.inline)
            // One way out, one way on: Done (ride it, Save is on the brief) from Ride; Save from Routes.
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("Cancel", systemImage: "xmark") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let onQuick {
                        Button("Done") {
                            let route = makeRoute(name: "Quick route · \(Date.now.formatted(date: .abbreviated, time: .shortened))")
                            route.isQuick = true
                            context.insert(route)
                            try? context.save()
                            onQuick(route)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                    } else {
                        Button("Save") { naming = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSave)
                    }
                }
            }
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Address, postal code or place")
            .onChange(of: query) { runSearch() }
            .onDisappear { searchTask?.cancel() }
            .overlay(alignment: .top) { searchResults }
            // The panel is a native sheet: summary on top, drag up for Kit's places.
            .mapPanel(isPresented: Binding(get: { !naming }, set: { _ in }), onDismiss: { if naming { askName = true } }) { panelSheet }
            .alert("Name this route", isPresented: $askName) {
                TextField("Route name", text: $name)
                Button("Save", action: save)   // leaves the screen, so the panel stays away
                Button("Cancel", role: .cancel) { naming = false }
            }
            .onChange(of: mode) { _, _ in replan() }
            #if DEBUG
            .task { if Demo.screen == "builder-route", waypoints.isEmpty, let loop = PresetLoops.all.dropFirst().first { use(loop) } }
            #endif
            .task(id: scenePhase) { try? await refreshRideDay($day) }
            .onChange(of: day) { direct = nil; replan() }
            .onChange(of: profileRaw) { _, _ in direct = nil }   // today's context changes the direct line too
            .onChange(of: profileRaw) { _, _ in replan() }   // "For you" edits re-pick
        }
    }

    // MARK: Map

    private var map: some View {
        OfflineMap(lines: mapLines, pins: mapPins, focus: focus, showsUser: true, showsUserButton: true,
                   onTap: { coord in waypoints.append(Coord(coord)); replan() },
                   onRegionChange: { mapRegion = $0 },
                   onUserMove: { movedMap = true; framingLoop = false },
                   // The locate button, top right: beside a card sideways, above it upright.
                   covered: verticalSizeClass == .compact ? UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 60)
                                                          : UIEdgeInsets(top: 60, left: 0, bottom: collapsedHeight + 14, right: 0))
            .task {
                guard focus == nil, !movedMap, waypoints.isEmpty,
                      let here = await Here.coordinate(), !Task.isCancelled,
                      !movedMap, focus == nil, waypoints.isEmpty,
                      CLLocationCoordinate2DIsValid(here),
                      abs(here.latitude - TilePack.coverage.center.latitude) <= TilePack.coverage.span.latitudeDelta / 2,
                      abs(here.longitude - TilePack.coverage.center.longitude) <= TilePack.coverage.span.longitudeDelta / 2 else { return }
                focus = .region(MapFocus.nearby(here))
            }
            .ignoresSafeArea(edges: verticalSizeClass == .compact ? [.vertical, .trailing] : .all)   // sideways it starts beside the panel
    }

    private var mapLines: [MapLine] {
        // Off-connector stretches (roads/paths) drawn distinctly so the rider sees
        // exactly what leaves the PCN and can reject or redirect it.
        // Figma (03 Route builder): off-connector stretches are square terracotta dashes with
        // map in the gaps, so the blue line is broken where they are, not drawn underneath.
        Self.connectorRuns(plan.polyline, off: plan.offConnectorSegments).map { MapLine(coords: $0.coordinates, color: .systemBlue, width: 6) }
            + plan.offConnectorSegments.map { MapLine(coords: $0.coordinates, color: UIColor(KitColor.terracotta), width: 6, dashed: true) }
    }

    /// The stretches of `line` not in any off-connector segment (matched edge by edge).
    nonisolated static func connectorRuns(_ line: [Coord], off: [[Coord]]) -> [[Coord]] {
        func key(_ a: Coord, _ b: Coord) -> String { "\(a.lat),\(a.lon)>\(b.lat),\(b.lon)" }
        let offEdges = Set(off.flatMap { s in zip(s, s.dropFirst()).map { key($0, $1) } })
        var runs: [[Coord]] = [], run: [Coord] = []
        for (a, b) in zip(line, line.dropFirst()) {
            if offEdges.contains(key(a, b)) {
                if run.count > 1 { runs.append(run) }
                run = []
            } else {
                if run.isEmpty { run = [a] }
                run.append(b)
            }
        }
        if run.count > 1 { runs.append(run) }
        return runs
    }

    /// What a pin is called, in the list and on the map: by the number drawn on it.
    nonisolated static func stopName(_ index: Int, of count: Int) -> String {
        index == 0 ? "Start" : index == count - 1 ? "Finish" : "Stop \(index + 1)"
    }

    static func selfCheck() {
        assert((0..<4).map { stopName($0, of: 4) } == ["Start", "Stop 2", "Stop 3", "Finish"], "names match the numbers on the pins")
        assert(stopName(0, of: 1) == "Start", "a lone pin is the start")
        let p = (0..<5).map { Coord(lat: Double($0), lon: 0, alt: 0) }
        assert(connectorRuns(p, off: []) == [p], "no off stretch: one run")
        assert(connectorRuns(p, off: [[p[1], p[2], p[3]]]) == [[p[0], p[1]], [p[3], p[4]]], "gap where it's off")
        assert(connectorRuns(p, off: [p]).isEmpty, "all off: no blue")
    }

    private var mapPins: [MapPin] {
        let pins = waypoints.enumerated().map { index, point in
            MapPin(id: "wp\(index)", coordinate: point.cl, title: "Pin \(index + 1)",
                   look: .view(AnyView(WaypointPin(index: index, last: index == waypoints.count - 1))),
                   onTap: { showStop(index) }, onTop: true)
        }
        return pins + (sights ?? []).map { sight in
            MapPin(id: sight.id.uuidString, coordinate: sight.coordinate, title: sight.name,
                   look: .view(AnyView(SightBadge(sight: sight))), onTap: { tappedStop = nil; tapped = sight })
        } + (tapped.map { s in [.callout(for: s, onClose: { tapped = nil }, onMore: { tapped = nil; selectedSight = s })] } ?? [])
            + (tappedStop.map { [stopCallout($0.index, place: $0.place)] } ?? [])
    }

    private func showStop(_ index: Int) {
        guard waypoints.indices.contains(index) else { return }
        let stop = waypoints[index]
        Task {
            let place = await Discovery.nearestName(to: stop.cl)
            guard waypoints.indices.contains(index), waypoints[index] == stop else { return }
            tapped = nil
            tappedStop = (index, place)
        }
    }

    private func stopCallout(_ index: Int, place: String?) -> MapPin {
        let title = Self.stopName(index, of: waypoints.count)
        return MapPin(id: "callout-stop\(index)", coordinate: waypoints[index].cl, title: title,
                      look: .view(AnyView(VStack(spacing: -2) {
                          VStack(alignment: .leading, spacing: 12) {
                              VStack(alignment: .leading, spacing: 2) {
                                  Text(title).font(.title3.bold())
                                  Text(place.map { "Near \($0)" } ?? "A point on the map").font(.subheadline).foregroundStyle(KitColor.muted)
                              }
                              KitButton(title: "Remove this stop", icon: "kit-icon-close", style: .tertiary) {
                                  guard waypoints.indices.contains(index) else { return }
                                  waypoints.remove(at: index); replan()
                              }
                          }
                          .foregroundStyle(KitColor.ink)
                          .kitCard(shadow: true, padding: 16)
                          CalloutTail().fill(KitColor.ink).frame(width: 20, height: 11)
                      }.frame(width: 260))),
                      onDismiss: { tappedStop = nil }, callout: true)
    }

    private var searchResults: some View {
        Group {
            if !results.isEmpty {
                ViewThatFits(in: .vertical) {
                    resultRows
                    ScrollView { resultRows }
                }
                .background(.regularMaterial)
                .frame(maxHeight: 300, alignment: .top)
            } else if !query.isEmpty, searched == query {
                Text("I don't know a place called \u{201C}\(query)\u{201D}. Try a street address, a postal code, a park or an MRT station.")
                    .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16).background(.regularMaterial)
            }
        }
    }

    private var resultRows: some View {
        VStack(spacing: 0) {
                ForEach(results) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name).font(.body)
                        Text([Discovery.icon(for: item.category).label, item.address].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            if PresetLoops.isBikePlace(item) {
                                actionButton("Start here") { addWaypoint(item.coordinate, atStart: true) }
                                actionButton("Return the bike here") { addWaypoint(item.coordinate) }
                            } else {
                                actionButton("Add as a stop") { addWaypoint(item.coordinate) }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    if item.id != results.last?.id { Divider().padding(.leading, 16) }
                }
        }
    }

    // MARK: Bottom sheet

    /// Collapsed: distance, time, difficulty, mode and Undo / Clear. Drag up for the
    /// scenery slider, Kit's places and the search.
    private var panelSheet: some View {
        ScrollView {
            VStack(spacing: 12) {
                top.onGeometryChange(for: CGFloat.self, of: \.size.height) { topHeight = $0 }
                    .padding(.bottom, 24)   // what's below the fold stays below it, not peeking under the edge
                if waypoints.count >= 2 { more } else {
                    // Dragged up before a route: the loops, then places to start from.
                    if waypoints.isEmpty { loopsSection }   // never wipes pins the rider placed
                    discovery
                }
            }
            .padding(16).padding(.top, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        // Opens minimised; drag up for the loops and places (or, with a route, Kit's places).
        .presentationDetents([collapsed, .medium, .large], selection: $detent)
        .onChange(of: topHeight, initial: true) { old, _ in
            // Anything but a size the rider dragged to follows the content: it opens collapsed.
            if detent != .medium && detent != .large { detent = collapsed }
            if framingLoop && !planning && !plan.polyline.isEmpty {
                frameLoop()
                framingLoop = false
            }
        }
        .presentationBackgroundInteraction(.enabled)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled()
        // Presented from the sheet: only the topmost sheet can present.
        .alert("Couldn't route that leg", isPresented: .constant(error != nil)) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .sheet(item: $selectedSight) { SightSheet(sight: $0) }
        .sheet(isPresented: $editingInterests) { InterestsSheet() }
    }

    @ViewBuilder
    private var top: some View {
        VStack(spacing: 12) {
            if waypoints.count >= 2 {
                summary
                (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())) {
                    Picker("Mode", selection: $mode) {
                        ForEach(RideMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if mode != .fast {
                        Button { editingInterests = true } label: {
                            // Just the heart in the narrow side panel, so "Moderate" fits.
                            if verticalSizeClass == .compact { Image(systemName: "heart").accessibilityLabel("For you") }
                            else { Label("For you", systemImage: "heart") }
                        }
                            .buttonStyle(.bordered)
                    }
                }
                scenerySlider
            } else {
                Text(waypoints.isEmpty ? "Tap the map where you'll start, or search for a place." : "Now tap where you'll finish.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            }
            if !waypoints.isEmpty { undoClear }
        }
        .padding(.bottom, waypoints.count < 2 ? 14 : 0)   // nothing under it yet: keep it off the sheet's edge
        .animation(.snappy, value: waypoints.count)
    }

    @ViewBuilder
    private var summary: some View {
        if planning {
            ProgressView("Finding a route…").font(.footnote)
        } else if plan.polyline.isEmpty {
            Text("No route between those pins yet.").font(.footnote).foregroundStyle(.secondary)
        } else {
            // Figma v3 · 02: three big figures.
            (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))) {
                figure(Fmt.km(plan.distance), "Distance")
                figure(Fmt.duration(plan.seconds(mode: mode, bike: plan.bike, level: level)), "At \(mode.rawValue.lowercased()) pace")
                figure(difficulty.rawValue, "Difficulty")
            }
            RentalTimeNote(bike: plan.bike)
            if plan.offConnectorMeters > 0 {
                Label("\(Fmt.km(plan.offConnectorMeters)) is off the park connectors", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(KitColor.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Leisure only, in the collapsed sheet: how far to bend toward the scenery.
    @ViewBuilder
    private var scenerySlider: some View {
        if mode == .leisure {
            VStack(alignment: .leading, spacing: 2) {
                Slider(value: $scenic, in: 0...1) {
                    Text("Scenery")
                } minimumValueLabel: {
                    Text("Direct").font(.footnote).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                } maximumValueLabel: {
                    Text("Scenic").font(.footnote).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                } onEditingChanged: { editing in
                    draggingScenic = editing
                    if !editing { replan() }
                }
                .accessibilityValue(scenic < 0.05 ? "Direct" : scenic > 0.95 ? "Most scenic" : "\(Int((scenic * 100).rounded())) percent scenic")
                .accessibilityHint("Direct is shortest; scenic bends toward water and parks, up to 30 percent longer.")
                // VoiceOver and Switch Control adjust without a drag: re-plan once they settle.
                .task(id: scenic) {
                    guard !draggingScenic, scenic != plannedScenic else { return }
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled, !draggingScenic { replan() }
                }
                if !planning, let d = direct, d.waypoints == waypoints, let extra = Self.extraLabel(scenic: plan.distance, direct: d.distance) {
                    Text("\(extra) for the scenery").font(.footnote.monospacedDigit().weight(.semibold))
                        .accessibilityLabel("\(extra) longer than direct")
                }
            }
        }
    }

    /// Below the fold: climbing, Kit's places, the search.
    @ViewBuilder
    private var more: some View {
        if !planning, plan.ascent > 0 {
            Label("\(Int(plan.ascent)) m of climbing", systemImage: "arrow.up.right")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if mode != .fast, let sights, !sights.isEmpty, !sightsLoading {
            // One quiet line here; the full Kit bubble lives on the route brief.
            Label {
                Text(kitByModel ? "Kit picked \(sights.count) places for what you like" : "Kit's quick picks: \(sights.count) places for what you like")
            } icon: { KitAvatar(size: 22) }
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        pinList
        if mode != .fast { placesSection }
        discovery
    }

    /// Every pin, each removable on its own; the route re-plans through the rest.
    private var pinList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Pins").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(waypoints.indices, id: \.self) { i in
                HStack(spacing: 12) {
                    WaypointPin(index: i, last: i == waypoints.count - 1)
                    Text(Self.stopName(i, of: waypoints.count))
                    Spacer()
                    Button(role: .destructive) {
                        waypoints.remove(at: i)
                        replan()
                    } label: {
                        Image(systemName: "minus.circle.fill").font(.title3).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .accessibilityLabel("Delete pin \(i + 1)")
                }
            }
            Button(role: .destructive, action: clearAll) {
                Label("Clear all pins", systemImage: "trash").font(.subheadline)
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func clearAll() {
        waypoints = []
        direct = nil
        replan()
    }

    @ViewBuilder
    private var discovery: some View {
        if mode == .leisure, let region = mapRegion {
            DiscoveryPanel(region: region) { coord in
                waypoints.append(Coord(coord))
                detent = collapsed
                focus = .region(.init(center: coord, latitudinalMeters: 1500, longitudinalMeters: 1500))
                replan()
            }
        }
    }

    private var undoClear: some View {
        HStack {
            Button {
                waypoints.removeLast()
                replan()
            } label: {
                Label("Undo pin", systemImage: "arrow.uturn.backward")
            }

            Spacer()
            // Single pins (and Clear all) are in the Pins list when the sheet is dragged up.
        }
        .font(.subheadline)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }

    private func figure(_ value: String, _ caption: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var canSave: Bool { plan.polyline.count >= 2 && !planning && !(mode != .fast && sightsLoading) }

    private var difficulty: Difficulty {
        .rated(distanceMeters: plan.distance, ascentMeters: plan.ascent)
    }

    /// "Places along the way": a horizontally scrollable strip of the sights
    /// found near the current leisure plan, ordered by offset (Discovery
    /// already sorts them). Loading / empty states are inline so the map stays
    /// interactive underneath.
    @ViewBuilder
    private var placesSection: some View {
        if sightsLoading {
            HStack(spacing: 8) {
                ProgressView()
                Text("Finding places along the way…")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else if let sights {
            if sights.isEmpty {
                Text("No places found along this route.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                // Every place in ride order, one per row: the whole visit list at a glance.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Places along the way").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        ForEach(sights) { sight in
                            Button { selectedSight = sight } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: Discovery.icon(for: sight.category).symbol)
                                        .frame(width: iconWidth).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(sight.name).font(.subheadline.weight(.semibold)).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                        Text(sight.note ?? Discovery.icon(for: sight.category).label)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                        if dynamicTypeSize.isAccessibilitySize { Text(Fmt.km(sight.offsetAlong)).font(.caption).foregroundStyle(.secondary) }   // beside it, the name has no room
                                    }
                                    Spacer(minLength: 8)
                                    if !dynamicTypeSize.isAccessibilitySize { Text(Fmt.km(sight.offsetAlong)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                                .frame(minHeight: 44)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(sight.name), \(Discovery.icon(for: sight.category).label), \(Fmt.km(sight.offsetAlong)) along the route")
                            if sight.id != sights.last?.id { Divider().padding(.leading, 40) }
                        }
                    }
                }
            }
        }
    }

    /// Three ready-made park connector circuits; picking one replaces the pins
    /// and switches the map to Leisure so the whole line follows connectors.
    private var loopsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Loops").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 10) {
                    ForEach(PresetLoops.all) { loop in
                        Button { use(loop) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(loop.name).font(.footnote.weight(.semibold)).lineLimit(1)
                                Text(loop.blurb).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .frame(minHeight: 44, alignment: .leading)
                            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(loop.name). \(loop.blurb)")
                    }
            }
        }
    }

    private func actionButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(minHeight: 44) }
    }

    private func addWaypoint(_ c: CLLocationCoordinate2D, atStart: Bool = false) {
        if atStart { waypoints.insert(Coord(c), at: 0) } else { waypoints.append(Coord(c)) }
        focus = .region(.init(center: c, latitudinalMeters: 1500, longitudinalMeters: 1500))
        replan()
        results = []
        query = ""
        searching = false   // the keyboard would cover the route's panel
    }

    private func frameLoop() {
        let points = plan.polyline.isEmpty ? waypoints : plan.polyline
        focus = .fit(points.coordinates, sheetHeight: verticalSizeClass == .compact ? 0 : max(240, collapsedHeight))
    }

    private func use(_ loop: PresetLoop) {
        plan = RoutePlan()
        waypoints = loop.waypoints
        detent = collapsed   // the sheet gets out of the way of the loop
        framingLoop = true
        frameLoop()
        sights = nil
        sightsLoading = false
        direct = nil
        results = []
        query = ""
        // onChange(of: mode) replans by itself; only replan here when the mode is already Leisure.
        if mode == .leisure { replan() } else { mode = .leisure }
    }

    // MARK: Actions

    /// Re-routes on every pin/mode change. `generation` guards two async
    /// stages — the plan itself and, for leisure, the sights search that
    /// follows it — so a superseded request can never overwrite a newer one,
    /// even if it is still in flight when the next starts.
    private func replan() {
        planTask?.cancel()
        generation += 1
        let gen = generation
        error = nil
        sights = nil
        sightsLoading = false
        tapped = nil
        tappedStop = nil
        guard waypoints.count >= 2 else {
            plan = RoutePlan()
            planning = false
            framingLoop = false
            return
        }
        planning = true
        let currentMode = mode
        let profile = RiderProfile.decode(profileRaw) ?? RiderProfile()
        let currentWaypoints = waypoints
        planTask = Task {
            do {
                let s = scenic
                plannedScenic = s
                let fresh = try await Routing.plan(through: currentWaypoints, mode: currentMode, context: profile.today, scenic: s, bike: profile.bike, level: level)
                guard gen == generation else { return }
                // The extra-distance label needs the direct length once per pin set.
                if currentMode == .leisure, direct?.waypoints != currentWaypoints {
                    // A failed comparison plan only loses the label, never the route.
                    let d = s == 0 ? fresh : try? await Routing.plan(through: currentWaypoints, mode: .leisure, context: profile.today, bike: profile.bike, level: level)
                    guard gen == generation else { return }
                    if let d { direct = (currentWaypoints, d.distance) }
                }
                plan = fresh
                planning = false
                if framingLoop { frameLoop() }
                if currentMode != .fast, !fresh.polyline.isEmpty {
                    sights = nil
                    sightsLoading = true
                    kitByModel = false
                    let line = fresh.polyline
                    let found = await Task.detached { Kit.picks(along: line, mode: currentMode, profile: profile) }.value
                    guard gen == generation else { return }
                    sights = found.quick
                    sightsLoading = false
                    // Quick picks are showing; the model's replace them only if this line is still current.
                    Task {
                        guard let better = await KitModel.refine(line: line, quick: found.quick, candidates: found.candidates, profile: profile),
                              let applied = Self.apply(better, forGeneration: gen, current: generation) else { return }
                        sights = applied
                        kitByModel = true
                    }
                }
            } catch {
                guard gen == generation else { return }
                // Never save an earlier line paired with the new pins after a failure.
                plan = RoutePlan()
                framingLoop = false
                self.error = error.localizedDescription
                planning = false
            }
        }
    }

    /// "+1.2 km" beside the slider; nil when Scenic adds under 50 m (nothing worth showing).
    nonisolated static func extraLabel(scenic: Double, direct: Double) -> String? {
        let extra = scenic - direct
        return extra < 50 ? nil : "+" + (extra / 1000).formatted(.number.precision(.fractionLength(1))) + " km"
    }

    /// A model answer lands only if no newer pin or mode change has happened since it was asked.
    nonisolated static func apply(_ result: [Sight], forGeneration g: Int, current: Int) -> [Sight]? {
        g == current ? result : nil
    }

    private func makeRoute(name: String) -> Route {
        let route = Route.make(name: name, mode: mode, waypoints: waypoints, plan: plan, sights: sights ?? [])
        route.scenicRaw = mode == .leisure ? scenic : nil
        return route
    }

    private func save() {
        let name = name.trimmed
        let route = makeRoute(name: name.isEmpty ? "Route \(Date.now.formatted(date: .abbreviated, time: .shortened))" : name)
        context.insert(route)
        try? context.save()
        (onSaved ?? { dismiss() })()
    }

    private func runSearch() {
        let centre = mapRegion?.center ?? .init(latitude: 1.3521, longitude: 103.8198)
        searchTask?.cancel()
        guard !query.isEmpty else { results = []; return }
        searchTask = Task { [query] in
            let hits = await Discovery.find(query, near: centre)
            guard !Task.isCancelled, query == self.query else { return }
            results = hits
            searched = query
        }
    }
}

private struct WaypointPin: View {
    let index: Int
    let last: Bool

    var body: some View {
        // Round with a white ring, as Maps draws its own markers: start green, end red.
        Text("\(index + 1)").font(.caption2.bold()).foregroundStyle(.white)
            .lineLimit(1).minimumScaleFactor(0.6).dynamicTypeSize(...DynamicTypeSize.xxLarge)   // the circle doesn't grow
            .frame(width: 26, height: 26)
            .background(index == 0 ? KitColor.accentStrong : last ? KitColor.terracotta : KitColor.shadow, in: .circle)
            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

#Preview {
    RouteBuilderView()
        .modelContainer(for: [Route.self, Ride.self], inMemory: true)
}
