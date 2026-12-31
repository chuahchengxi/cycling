//
//  QuickRideView.swift
//  cyclingskibidi
//
//  The first tab: say where to and ride. Compare rides from here and open the
//  brief; the route stays a quick route (not in Routes) unless Save on the brief keeps it.
//

import SwiftUI
import SwiftData
import CoreLocation

struct QuickRideView: View {
    @Environment(\.riderLevel) private var level
    let setupComplete: Bool
    @Environment(\.modelContext) private var context
    @Environment(Trip.self) private var trip
    @Query(filter: #Predicate<Route> { $0.isQuick }, sort: \Route.createdAt, order: .reverse) private var recent: [Route]
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var day = Closures.sg.startOfDay(for: Closures.now)
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    private var bike: BikeType { RiderProfile.decode(profileRaw)?.bike ?? .regular }

    @State private var query = ""
    @State private var searching = false
    @State private var mode: RideMode = .moderate
    @State private var here: CLLocationCoordinate2D?
    @State private var request: QuickRideRequest?
    @State private var opened: Route?
    @State private var drawing = false
    /// Open the brief once the builder or comparison has closed.
    @State private var pendingOpen: Route?
    @State private var showingInterests = false
    @State private var showingMarks = false
    @State private var showingSettings = false
    @State private var results: (query: String, hits: [Sight])?

    private static func visibleResults(_ results: (query: String, hits: [Sight])?, for query: String) -> [Sight]? {
        results?.query == query ? results?.hits : nil
    }

    #if DEBUG
    static func selfCheck() {
        let park = Sight(name: "East Coast Park")
        assert(visibleResults(("park", [park]), for: "station") == nil, "Hide old places during a new search")
        assert(visibleResults(("xyz", []), for: "park") == nil, "Hide the old no-match message too")
        assert(visibleResults(("park", [park]), for: "park")?.first?.id == park.id)
        assert(visibleResults(("xyz", []), for: "xyz")?.isEmpty == true)
        assert(Fmt.duration(0) == "0 min" && Fmt.duration(5) == "1 min", "no movement is no time")
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                KitBubble(label: "Kit · Ride now",
                          text: query.isEmpty ? "Where are we riding? Search above and I'll plan from where you are."
                                              : "Pick a place and I'll find the way there.")
                    .contentTransition(.opacity)

                KitHeader("How fast?")
                (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))) {
                    ForEach(RideMode.allCases) { modeTile($0) }
                }
                Text(mode.subtitle(for: bike, level: level)).font(.footnote).foregroundStyle(KitColor.muted)
                    .contentTransition(.opacity)

                if query.isEmpty {
                    start.transition(appear)
                } else if let results = Self.visibleResults(results, for: query) {
                    found(results).transition(appear)
                } else {
                    ProgressView("Searching…")
                }
            }
            .padding(20)
            .padding(.bottom, 60)   // keep the last row clear of the glass tab bar
            .animation(.snappy, value: query.isEmpty)
        }
        .kitScreen()
        .navigationTitle("Ride")
        .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Address, postal code or place")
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
        .task(id: scenePhase) { try? await refreshRideDay($day) }
        .onChange(of: day) { request = nil }
        .onChange(of: profileRaw) { request = nil }
        .onChange(of: query) { request = nil; if query.isEmpty { results = nil } }
        .task(id: [AnyHashable(query), AnyHashable(here.map { Coord($0) })]) { [query, here] in
            guard !query.isEmpty else { return }
            let hits = await Discovery.find(query, near: here ?? .init(latitude: 1.3521, longitude: 103.8198))
            guard !Task.isCancelled, query == self.query else { return }
            results = (query, hits)
        }
        .onDisappear { request = nil }
        .sheet(item: $request, onDismiss: openPending) { ride in
            QuickRideComparison(request: ride) { waypoints, selected, plan in
                guard request?.id == ride.id, profileRaw == ride.profileRaw else { return }
                let route = Route.make(name: "To \(ride.place.name)", mode: selected, waypoints: waypoints, plan: plan)
                route.isQuick = true
                if selected == .leisure { route.scenicRaw = Route.defaultScenic }
                context.insert(route)
                try? context.save()
                mode = selected
                pendingOpen = route
                request = nil
                query = ""
                searching = false
            }
            .id(ride.id)
        }
        .fullScreenCover(isPresented: $drawing, onDismiss: openPending) {
            RouteBuilderView(mode: mode, onSaved: { drawing = false }, onQuick: { pendingOpen = $0; drawing = false })
        }
        .task(id: setupComplete) {
            if setupComplete { here = await Here.coordinate() }
        }
        #if DEBUG
        .onAppear { if Demo.screen == "ride-search" { query = "park" } else if Demo.screen == "ride-search-parking" { query = "bike parking" } }
        // -demo:ride-park[-full]: plan a park-and-walk trip to Chinatown MRT, walking to an exit (set the sim location first).
        .task {
            guard Demo.screen?.hasPrefix("ride-park") == true else { return }
            let hits = await Discovery.searchPlaces("Chinatown", near: .init(latitude: 1.2847, longitude: 103.8443))
            if !Task.isCancelled, let s = hits.first(where: { $0.category == "station" }) { go(to: s) }
        }
        #endif
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var appear: AnyTransition { reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity) }

    /// Nothing typed: draw your own, or ride a recent one again.
    private var start: some View {
        VStack(alignment: .leading, spacing: 14) {
            RiderChoices(profile: Binding(
                get: { RiderProfile.decode(profileRaw) ?? RiderProfile() },
                set: { profileRaw = $0.encoded }
            ), group: .context, contextTitle: "Anything special about today's ride?")
            .id(day)
            KitButton(title: "Draw a route on the map", icon: "kit-icon-flag", style: .secondary) { drawing = true }
            if !recent.isEmpty {
                KitHeader("Recent").padding(.top, 6)
                ForEach(recent.prefix(5)) { route in
                    Button { opened = route } label: {
                        card(Image(route.mode.kitIcon).renderingMode(.template), title: route.name,
                             subtitle: "\(Fmt.km(route.distanceMeters)) · \(route.listTime(for: bike, level: level))")
                    }
                    .buttonStyle(.kitPress)
                }
            }
        }
    }

    /// Search results, each dropping in just after the one above.
    private func found(_ results: [Sight]) -> some View {
        let ids = results.map(\.id)
        return VStack(alignment: .leading, spacing: 12) {
            KitHeader("From your location")
            if results.isEmpty {
                KitBubble(label: "Kit · Nothing yet", text: "I don't know a place called \u{201C}\(query)\u{201D}. Try a street address, a postal code, a park or an MRT station.", mood: .alarmed)
                    .transition(.opacity)
            }
            ForEach(Array(results.enumerated()), id: \.element.id) { i, place in
                Button { go(to: place) } label: {
                    let icon = Discovery.icon(for: place.category)
                    card(Image(systemName: icon.symbol), title: place.name,
                         // Bike parking adds its racks and cover ("30 racks · covered").
                         subtitle: [icon.label, ["bikeParking", "address"].contains(place.category) && !place.address.isEmpty ? place.address : nil,
                                    here.map { "\(Fmt.km(Geo.distance($0, place.coordinate))) away" }].compactMap { $0 }.joined(separator: " · "))
                }
                .buttonStyle(.kitPress)
                .transition(appear)
                .animation(.snappy.delay(reduceMotion ? 0 : Double(min(i, 8)) * 0.03), value: ids)
            }
        }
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

    private func go(to place: Sight) {
        request = QuickRideRequest(place: place, preferred: mode, profileRaw: profileRaw)
    }

    private func openPending() {
        guard let pendingOpen else { return }
        opened = pendingOpen
        self.pendingOpen = nil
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
