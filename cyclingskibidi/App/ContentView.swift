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

    func begin(_ route: Route, bike: BikeType, level: RiderLevel) {
        recorder.reset()
        recorder.load(route: route, bike: bike, level: level)
        self.route = route
    }

    func clear() {
        recorder.reset()
        route = nil
        finished = nil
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
    @State private var trip = Trip()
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
        // Ride (quick, from where you are) first; saved routes second.
        TabView(selection: $tab) {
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
        .environment(trip)
        .fullScreenCover(item: $trip.route, onDismiss: { trip.clear(); path = NavigationPath() }) { route in   // ride over: back to Routes
            NavigateView(route: route)
                .environment(trip)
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
        .modelContainer(for: [Route.self, Obstacle.self, Ride.self], inMemory: true)
}
