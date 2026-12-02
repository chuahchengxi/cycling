//
//  QuickRideView.swift
//  cyclingskibidi
//
//  The first tab: say where to and ride. Plans from where you are and opens the
//  brief; the route stays a quick route (not in Routes) unless Save on the brief keeps it.
//

import SwiftUI
import SwiftData
import CoreLocation

struct QuickRideView: View {
    @Environment(\.modelContext) private var context
    @Environment(Trip.self) private var trip
    @Query(filter: #Predicate<Route> { $0.isQuick }, sort: \Route.createdAt, order: .reverse) private var recent: [Route]
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""

    @State private var query = ""
    @State private var mode: RideMode = .moderate
    @State private var here: CLLocationCoordinate2D?
    /// The place being planned to, while it plans.
    @State private var planning: String?
    @State private var error: String?
    @State private var opened: Route?
    @State private var drawing = false
    /// A route from the map builder, opened once its cover has gone.
    @State private var pendingOpen: Route?
    @State private var showingInterests = false
    @State private var showingMarks = false
    @State private var showingSettings = false

    private var results: [Sight] {
        query.isEmpty ? [] : Discovery.search(query, near: here ?? .init(latitude: 1.3521, longitude: 103.8198))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                KitBubble(label: "Kit · Ride now",
                          text: query.isEmpty ? "Where are we riding? Search above and I'll plan from where you are."
                                              : "Pick a place and I'll find the way there.")
                    .contentTransition(.opacity)

                KitHeader("How fast?")
                HStack(spacing: 10) { ForEach(RideMode.allCases) { modeTile($0) } }
                Text(mode.subtitle).font(.footnote).foregroundStyle(KitColor.muted)
                    .contentTransition(.opacity)

                if query.isEmpty { start.transition(appear) } else { found.transition(appear) }
            }
            .padding(20)
            .padding(.bottom, 60)   // keep the last row clear of the glass tab bar
            .animation(.snappy, value: query.isEmpty)
        }
        .kitScreen()
        .navigationTitle("Ride")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Where to?")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showingInterests = true } label: { Label("Your interests", systemImage: "heart") }
                    Button { showingMarks = true } label: { Label("Your marks", systemImage: "exclamationmark.triangle") }
                    Button { showingSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showingInterests) { InterestsSheet() }
        .sheet(isPresented: $showingMarks) { MarksView() }
        .sheet(isPresented: $showingSettings) { SettingsView() }
        .navigationDestination(item: $opened) { RouteDetailView(route: $0) }
        // Ride over: back to this tab's start.
        .onChange(of: trip.route == nil) { _, over in if over { opened = nil } }
        .sensoryFeedback(.selection, trigger: mode)
        .overlay { if let planning { planningCard(planning).transition(.opacity.combined(with: .scale(scale: 0.95))) } }
        .animation(.snappy, value: planning)
        .alert("Couldn't plan that", isPresented: .constant(error != nil)) { Button("OK") { error = nil } } message: { Text(error ?? "") }
        .fullScreenCover(isPresented: $drawing, onDismiss: { opened = pendingOpen; pendingOpen = nil }) {
            RouteBuilderView(mode: mode, onSaved: { drawing = false }, onQuick: { pendingOpen = $0; drawing = false })
        }
        .task { here = await Here.coordinate() }
        #if DEBUG
        .onAppear { if Demo.screen == "ride-search" { query = "park" } else if Demo.screen == "ride-search-parking" { query = "bike parking" } }
        // -demo:ride-park[-full]: plan a park-and-walk trip to Chinatown MRT, walking to an exit (set the sim location first).
        .onAppear { if Demo.screen?.hasPrefix("ride-park") == true, let s = Discovery.search("Chinatown", near: .init(latitude: 1.2847, longitude: 103.8443)).first(where: { $0.category == "station" }) { go(to: s) } }
        #endif
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var appear: AnyTransition { reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity) }

    /// Nothing typed: draw your own, or ride a recent one again.
    private var start: some View {
        VStack(alignment: .leading, spacing: 14) {
            KitButton(title: "Draw a route on the map", icon: "kit-icon-flag", style: .secondary) { drawing = true }
            if !recent.isEmpty {
                KitHeader("Recent").padding(.top, 6)
                ForEach(recent.prefix(5)) { route in
                    Button { opened = route } label: {
                        card(Image(route.mode.kitIcon).renderingMode(.template), title: route.name,
                             subtitle: "\(Fmt.km(route.distanceMeters)) · \(Fmt.duration(route.currentExpectedSeconds))")
                    }
                    .buttonStyle(.kitPress)
                }
            }
        }
    }

    /// Search results, each dropping in just after the one above.
    private var found: some View {
        VStack(alignment: .leading, spacing: 12) {
            KitHeader("From your location")
            if results.isEmpty {
                KitBubble(label: "Kit · Nothing yet", text: "I don't know a place called \u{201C}\(query)\u{201D}. Try a park, a hawker centre or an MRT station.", mood: .alarmed)
                    .transition(.opacity)
            }
            ForEach(Array(results.enumerated()), id: \.element.id) { i, place in
                Button { go(to: place) } label: {
                    let icon = Discovery.icon(for: place.category)
                    card(Image(systemName: icon.symbol), title: place.name,
                         // Bike parking adds its racks and cover ("30 racks · covered").
                         subtitle: [icon.label, place.category == "bikeParking" && !place.address.isEmpty ? place.address : nil,
                                    here.map { "\(Fmt.km(Geo.distance($0, place.coordinate))) away" }].compactMap { $0 }.joined(separator: " · "))
                }
                .buttonStyle(.kitPress)
                .transition(appear)
                .animation(.snappy.delay(reduceMotion ? 0 : Double(min(i, 8)) * 0.03), value: results.map(\.id))
            }
        }
        .disabled(planning != nil)
    }

    private func modeTile(_ m: RideMode) -> some View {
        let on = m == mode
        return Button { withAnimation(.snappy) { mode = m } } label: {
            VStack(spacing: 6) {
                Image(m.kitIcon).renderingMode(.template).resizable().frame(width: 24, height: 24)
                    .scaleEffect(on && !reduceMotion ? 1.15 : 1)
                    .accessibilityHidden(true)
                Text(m.rawValue).font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(KitColor.ink)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(on ? KitColor.sage : KitColor.paper)
            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            .background(alignment: .topLeading) { if on { KitColor.shadow.offset(x: 3, y: 3) } }
            // Sage is a light fill: its ink stays dark in both themes.
            .environment(\.colorScheme, on ? .light : colorScheme)
        }
        .buttonStyle(.kitPress)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func card(_ icon: Image, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            icon.resizable().scaledToFit().frame(width: 20, height: 20)
                .frame(width: 40, height: 40)
                .background(KitColor.board)
                .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).multilineTextAlignment(.leading)
                Text(subtitle).font(.footnote).foregroundStyle(KitColor.muted)
            }
            Spacer(minLength: 4)
            Image("kit-icon-chevron").renderingMode(.template).resizable().frame(width: 16, height: 16)
                .accessibilityHidden(true)
        }
        .foregroundStyle(KitColor.ink)
        .kitCard(padding: 12)
    }

    /// Kit at work: a pixel bar that fills and starts again while the route plans.
    private func planningCard(_ place: String) -> some View {
        ZStack {
            KitColor.ink.opacity(0.25).ignoresSafeArea()
            KitBubble(label: "Kit · Planning", text: "Finding a way to \(place)…") {
                TimelineView(.animation) { t in
                    KitSegmentBar(progress: t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2, segments: 16)
                }
                .accessibilityHidden(true)
            }
            .padding(32)
        }
    }

    private func go(to place: Sight) {
        planning = place.name
        Task {
            defer { planning = nil }
            guard let from = await Here.coordinate() else {
                error = "Allow Location for this app so the route can start where you are."
                return
            }
            here = from
            // Park and walk: ride to the parking with the shortest walk, if there is one near.
            // To a station: walk to its exit nearest the parking.
            let exits = place.category == "station" ? StationExits.of(stationAt: Coord(place.coordinate)) : []
            let leg = await ParkAndWalk.choose(for: Coord(place.coordinate), name: place.name, exits: exits, walk: RoadNetwork.walk)
            let waypoints = [Coord(from), leg?.parking.coord ?? Coord(place.coordinate)]
            let profile = RiderProfile.decode(profileRaw) ?? RiderProfile()
            do {
                var plan = try await Routing.plan(through: waypoints, mode: mode, context: profile.today, bike: profile.bike)
                plan.walk = leg
                guard plan.polyline.count > 1 else { error = "No way there by bike."; return }
                let route = Route.make(name: "To \(place.name)", mode: mode, waypoints: waypoints, plan: plan)
                route.isQuick = true
                context.insert(route)
                try? context.save()
                query = ""
                opened = route
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Where the rider is now: a recent fix if there is one, else the first live one (10 s at most).
enum Here {
    static func coordinate() async -> CLLocationCoordinate2D? {
        if let last = CLLocationManager().location, -last.timestamp.timeIntervalSinceNow < 120 { return last.coordinate }
        return await withTaskGroup(of: CLLocationCoordinate2D?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        if let l = update.location { return l.coordinate }
                        if update.authorizationDenied || update.authorizationDeniedGlobally { return nil }
                    }
                } catch {}
                return nil
            }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
