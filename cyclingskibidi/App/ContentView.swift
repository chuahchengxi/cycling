//
//  ContentView.swift
//  cyclingskibidi
//
//  Created by cheng xi on 23/5/26.
//

import SwiftUI
import SwiftData

@Observable
@MainActor
final class Trip {
    var route: Route?
    var finished: Ride?

    let recorder = RideRecorder()
    var showingTrip = false
    var saveFailed = false
    var checking = false
    private var keptForLater = false
    var pending: (saved: RideStore.Saved, route: Route?)?

    /// Start from the app, since a location launch may have no scene.
    func launch(in context: ModelContext) {
        guard !ProcessInfo.processInfo.arguments.contains("-selfcheck") else { return }
        #if DEBUG
        guard Demo.screen == nil else { return }
        #endif
        let store = RideStore()
        recorder.store = store
        guard UserDefaults.standard.bool(forKey: AppSettings.onboarded) else { return }
        checking = true
        Task { await recover(from: store, in: context) }
    }

    func recover(from store: RideStore, in context: ModelContext) async {
        defer { checking = false }
        guard let saved = await store.read() else { return }
        let start = saved.startedAt
        let source = RideSource.app.rawValue
        let rides = FetchDescriptor<Ride>(predicate: #Predicate { $0.startedAt == start && $0.sourceRaw == source })
        if (try? context.fetchCount(rides)) ?? 0 > 0 {
            store.delete()
            return
        }
        let background = UIApplication.shared.applicationState == .background
        let id = saved.routeID
        let request = FetchDescriptor<Route>(predicate: #Predicate { $0.persistentModelID == id })
        let route = try? context.fetch(request).first
        guard route != nil || saved.activeFall, saved.shouldResume(background: background),
              await store.markAttempt(saved) else {
            pending = (saved, route)
            return
        }
        restore(saved, route: route, in: context)
    }

    private func restore(_ saved: RideStore.Saved, route: Route?, in context: ModelContext) {
        let obstacles = (try? context.fetch(FetchDescriptor<Obstacle>())) ?? []
        Closures.marked = obstacles.compactMap(\.asClosure)
        recorder.hazards = obstacles.filter(\.isActive)
        recorder.restore(saved)
        self.route = route
        showingTrip = true
    }

    func resume(_ saved: RideStore.Saved, route: Route, in context: ModelContext) {
        checking = true
        pending = nil
        Task {
            _ = await recorder.store?.markAttempt(saved)
            restore(saved, route: route, in: context)
            checking = false
        }
    }

    // After repeated crashes, offer HELP without starting navigation or sensors again.
    func ringHelp() {
        guard var saved = pending?.saved, saved.activeFall else { return }
        let since = Date.now
        saved.fallPhase = .ringing(since: since)
        pending?.saved = saved
        recorder.store?.save(saved, fresh: false)
        recorder.ringHelp(for: saved)
    }

    func stopHelp() {
        guard var saved = pending?.saved else { return }
        saved.fallPhase = .none
        pending?.saved = saved
        recorder.store?.save(saved, fresh: false)
        recorder.stopHelp()
    }

    func end(in context: ModelContext, saved: RideStore.Saved? = nil) {
        guard finished == nil else { return }
        if let saved {
            recorder.restore(saved, startRecording: false)
            pending = nil
        }
        let ride = recorder.finish(endedAt: saved?.savedAt ?? .now)
        if saved == nil, recorder.wentNowhere {
            recorder.store?.delete()
            showingTrip = false
            return
        }
        context.insert(ride)
        finished = ride
        showingTrip = true
        save(in: context)
    }

    func save(in context: ModelContext) {
        do {
            try context.save()
            recorder.store?.delete()
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    func keepForLater(in context: ModelContext) {
        guard saveFailed, let finished else { return }
        context.delete(finished)
        keptForLater = true
        showingTrip = false
    }

    func begin(_ route: Route, bike: BikeType, level: RiderLevel) {
        guard !checking, pending == nil, recorder.phase == .idle else { return }
        // Resolve the saved ride before a new recording can overwrite it.
        if keptForLater, let store = recorder.store, let context = route.modelContext {
            keptForLater = false
            checking = true
            Task { await recover(from: store, in: context) }
            return
        }
        try? route.modelContext?.save()   // give the route a permanent identifier before recording
        recorder.reset()
        recorder.load(route: route, bike: bike, level: level)
        self.route = route
        showingTrip = true
    }

    func clear() {
        recorder.reset()
        route = nil
        finished = nil
        saveFailed = false
    }
}

extension EnvironmentValues {
    @Entry var riderLevel: RiderLevel = .regular
}

struct ContentView: View {
    @Query private var rides: [Ride]
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    private var level: RiderLevel {
        RiderLevel.effective(profile: RiderProfile.decode(profileRaw) ?? RiderProfile(), rides: rides)
    }

    @Environment(\.modelContext) private var context
    @Environment(Trip.self) private var trip
    @State private var path = NavigationPath()
    enum AppTab { case ride, routes, stats }
    @State private var tab = AppTab.ride
    @Query private var obstacles: [Obstacle]
    @AppStorage(AppSettings.onboarded) private var onboarded = false
    private var showWelcome: Bool {
        #if DEBUG
        if Demo.screen != nil { return false }   // demo screenshots skip onboarding
        #endif
        return !onboarded
    }

    var body: some View {
        if trip.checking {
            ProgressView()
        } else if let pending = trip.pending {
            let saved = pending.saved
            if case .ringing(let since) = trip.recorder.fallPhase {
                let spot = trip.recorder.helpSpot
                HelpAlarmView(since: since, place: spot.place, kmAlong: saved.distance / 1000,
                              coordinate: spot.coordinate, onStop: trip.stopHelp)
            } else {
                Color.clear.alert("You have an unfinished ride", isPresented: .constant(true)) {
                    if saved.activeFall { Button("Ring HELP", action: trip.ringHelp) }
                    if let route = pending.route, !saved.ended {
                        Button("Continue ride") { trip.resume(saved, route: route, in: context) }
                    }
                    Button("Save ride") { trip.end(in: context, saved: saved) }
                    Button("Discard", role: .destructive) {
                        trip.recorder.store?.delete()
                        trip.pending = nil
                    }
                } message: {
                    Text("\(saved.routeName) · \(Fmt.km(saved.distance)) so far")
                }
            }
        } else {
            tabs
        }
    }

    private var tabs: some View {
        @Bindable var trip = trip
        // Ride (quick, from where you are) first; saved routes second.
        return TabView(selection: $tab) {
            Tab("Ride", systemImage: "bicycle", value: AppTab.ride) {
                NavigationStack { QuickRideView(setupComplete: !showWelcome) }
            }
            Tab("Routes", systemImage: "map", value: AppTab.routes) {
                NavigationStack(path: $path) { RouteListView() }
            }
            // Statistics on the main bar, not a sheet buried under Routes.
            Tab("Stats", systemImage: "chart.bar.xaxis", value: AppTab.stats) {
                StatsView(embedded: true) { route in
                    tab = .routes
                    path.append(route)
                }
            }
        }
        .tint(KitColor.accentStrong)
        .fullScreenCover(isPresented: Binding(get: { showWelcome }, set: { _ in })) {
            OnboardingView()
        }
        .fullScreenCover(isPresented: $trip.showingTrip, onDismiss: { trip.clear(); path = NavigationPath() }) {
            NavigateView()
        }
        .task { _ = await PCNDataset.graph() }
        .task { _ = await RoadNetwork.graph() }
        // Every plan, re-plan and reroute avoids the rider's "Path closed" marks.
        .onChange(of: obstacles, initial: true) { Closures.marked = obstacles.compactMap(\.asClosure) }
        #if DEBUG
        .task { await openDemoScreen() }
        .overlay { if let a = Demo.alarm { KitAlarmView(alarm: a, onPrimary: {}, onSecondary: {}, onNotThere: {}) } }
        .overlay {
            switch Demo.screen {
            case "onboarding": OnboardingView()
            case "newroute": CreateRouteFlow()
            case "sight": SightSheet(sight: Discovery.places.first { Discovery.facts[$0.osmID ?? ""]?.note?.stalls?.isEmpty == false } ?? Discovery.places[0])
            case "sight-plain": SightSheet(sight: Discovery.places.first { $0.name == "Neighbourhood Park" } ?? Discovery.places[0])
            case "builder", "builder-route": RouteBuilderView(mode: .leisure)
            case "builder-quick": RouteBuilderView(mode: .moderate, onQuick: { _ in })
            case "interests": InterestsSheet()
            case "mark": ObstacleReportView(coordinate: nil)
            case "stats": NavigationStack { StatsView() }
            case "settings": SettingsView()
            case "fall": AreYouOKView(deadline: .now.addingTimeInterval(24), onOK: {}, onRingNow: {})
            case "help": HelpAlarmView(since: .now, place: "Punggol Promenade", kmAlong: 14.2,
                                       coordinate: .init(latitude: 1.41235, longitude: 103.91012), onStop: {})
            default: EmptyView()
            }
        }
        #endif
        .environment(\.riderLevel, level)
    }

    #if DEBUG
    private func openDemoScreen() async {
        guard let screen = Demo.screen, let route = await Demo.seed(context) else { return }
        switch screen {
        case "detail", "detail-full", "detail-tap", "detail-ends":   tab = .routes; path.append(route)
        case "navigate": trip.begin(route, bike: route.bike, level: level)
        case "navigate-kit":   // a pass-by in the banner (v3 · 04)
            trip.begin(route, bike: route.bike, level: level)
            try? await Task.sleep(for: .seconds(3))
            var s = Sight(name: "Lorong Halus red bridge", category: "bridge", lat: 1.30, lon: 103.79)
            s.note = "Golden hour in 7 min, a good 2-minute photo stop"
            trip.recorder.passingSight = s
        case "navigate-crossing":   // a busy crossing 120 m on, under the turn
            trip.begin(route, bike: route.bike, level: level)
            try? await Task.sleep(for: .seconds(2))
            let at = Coord(lat: 1.30, lon: 103.79)
            trip.recorder.lineHazards = [(Hazard(kind: .crossing, name: "Portsdown Road", coord: at, roads: []), 120, at)]
            trip.recorder.checkAlarms(at: at.cl, speed: 5)
        case "finished":
            trip.begin(route, bike: route.bike, level: level)
            let plan = RoutePlan(polyline: route.polyline, steps: route.steps,
                                 distance: route.distanceMeters, expected: route.currentExpectedSeconds(for: route.bike, level: level),
                                 elevations: route.elevations)
            trip.finished = Demo.finishedRide(along: plan)
        default: break
        }
    }
    #endif
}

#Preview {
    ContentView()
        .environment(Trip())
        .modelContainer(for: [Route.self, Obstacle.self, Ride.self], inMemory: true)
}
