import SwiftUI

struct QuickRideRequest: Identifiable {
    let id = UUID()
    let place: Sight
    let preferred: RideMode
    let profileRaw: String
}

/// Explain the extra time wherever riders choose or review a route.
struct RentalTimeNote: View {
    let bike: BikeType

    var body: some View {
        if bike == .rental {
            Text("Includes \(Fmt.duration(bike.findBikeSeconds)) to find a rental bike and \(Fmt.duration(bike.parkBikeSeconds)) to park it.")
                .font(.footnote)
                .foregroundStyle(KitColor.muted)
        }
    }
}

struct QuickRideComparison: View {
    let request: QuickRideRequest
    let onChoose: ([Coord], RideMode, RoutePlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var waypoints: [Coord] = []
    @State private var walk: WalkLeg?
    @State private var plans: [RideMode: RoutePlan] = [:]
    @State private var failures: [RideMode: String] = [:]
    @State private var selected: RideMode?
    @Environment(\.riderLevel) private var level
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    private var bike: BikeType { RiderProfile.decode(profileRaw)?.bike ?? .regular }
    @State private var locationError = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(request.place.name).font(.title2.bold())
                    if locationError {
                        KitBubble(label: "Kit · Location", text: "Check location access and try again so the ride can start where you are.", mood: .alarmed)
                        KitButton(title: "Open Settings", style: .secondary) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    } else {
                        if let walk {
                            KitBubble(label: "Park and walk", text: "\(walk.parkLine)\n\(walk.walkLine)")
                        }
                        KitHeader("Ride from your location")
                        ForEach(RideMode.allCases) { mode in
                            option(mode)
                        }
                        if let selected, let plan = plans[selected] {
                            RentalTimeNote(bike: bike)
                            KitButton(title: "Preview \(selected.rawValue) ride", style: .primary) {
                                var plan = plan
                                plan.expected = plan.seconds(mode: selected, bike: plan.bike, level: level)
                                onChoose(waypoints, selected, plan)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .kitScreen()
            .navigationTitle("Compare routes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .task { await compare() }
    }

    // Options appear in display order even when the preferred mode finishes first.
    private static func sameWayAs(_ mode: RideMode, in plans: [RideMode: RoutePlan]) -> RideMode? {
        guard let line = plans[mode]?.polyline else { return nil }
        return RideMode.allCases.prefix { $0 != mode }.first { earlier in
            guard let other = plans[earlier] else { return false }
            return line.elementsEqual(other.polyline) { $0.lat == $1.lat && $0.lon == $1.lon }
        }
    }

    #if DEBUG
    static func selfCheck() {
        let start = Coord(lat: 1.3, lon: 103.8)
        let end = Coord(lat: 1.4, lon: 103.9)
        let plans: [RideMode: RoutePlan] = [
            .fast: RoutePlan(polyline: [start, Coord(lat: end.lat, lon: 103.85)]),
            .moderate: RoutePlan(polyline: [start, end]),
            .leisure: RoutePlan(polyline: [start, Coord(lat: end.lat, lon: end.lon, alt: 12)])
        ]
        assert(sameWayAs(.moderate, in: plans) == nil)
        assert(sameWayAs(.leisure, in: plans) == .moderate)
    }
    #endif

    private func option(_ mode: RideMode) -> some View {
        let chosen = selected == mode
        return Button { selected = mode } label: {
            HStack(spacing: 12) {
                Image(mode.kitIcon).renderingMode(.template).resizable().frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.rawValue).font(.headline)
                    if let plan = plans[mode] {
                        Text("\(Fmt.duration(plan.seconds(mode: mode, bike: bike, level: level))) · \(Fmt.km(plan.distance)) · \(Int(plan.ascent.rounded())) m climb")
                            .font(.subheadline)
                        if let earlier = Self.sameWayAs(mode, in: plans) {
                            Text("Same way as \(earlier.rawValue)").font(.footnote)
                        }
                        if let warning = RoutePathKind.kidsWarning(bike: bike, mode: mode, roadMetres: plan.roadMeters) {
                            Label(warning, systemImage: "exclamationmark.triangle").font(.footnote)
                        }
                        if !plan.noBikeCrossings.isEmpty {
                            Label("Check crossings", systemImage: "exclamationmark.triangle").font(.footnote)
                        }
                    } else if let failure = failures[mode] {
                        Text(failure).font(.footnote)
                    } else {
                        Text("Planning…").font(.footnote)
                    }
                }
                Spacer(minLength: 0)
                if plans[mode] != nil {
                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                        .accessibilityHidden(true)
                } else if failures[mode] == nil {
                    ProgressView()
                }
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(KitColor.ink)
            .kitCard(padding: 14)
        }
        .buttonStyle(.kitPress)
        .disabled(plans[mode] == nil)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    // Each sheet owns one request. Detached searches inside Routing can outlive
    // dismissal, so check cancellation before publishing or starting another mode.
    private func compare() async {
        let origin = await Here.coordinate()
        guard !Task.isCancelled else { return }
        guard let origin else { locationError = true; return }

        let place = request.place
        let destination = Coord(place.coordinate)
        let exits = place.category == "station" ? StationExits.of(stationAt: destination) : []
        let leg = await ParkAndWalk.choose(for: destination, name: place.name, exits: exits, walk: RoadNetwork.walk)
        guard !Task.isCancelled else { return }
        walk = leg
        waypoints = [Coord(origin), leg?.parking.coord ?? destination]
        let profile = RiderProfile.decode(request.profileRaw) ?? RiderProfile()
        let start = Date.now
        let modes = [request.preferred] + RideMode.allCases.filter { $0 != request.preferred }
        for mode in modes {
            guard !Task.isCancelled else { return }
            do {
                var plan = try await Routing.plan(through: waypoints, mode: mode, context: profile.today,
                                                  start: start, scenic: mode == .leisure ? Route.defaultScenic : 0,
                                                  bike: profile.bike, level: level)
                guard !Task.isCancelled else { return }
                guard plan.polyline.count > 1 else {
                    failures[mode] = "No way there by bike."
                    continue
                }
                plan.walk = leg
                plans[mode] = plan
                if selected == nil { selected = mode }
            } catch {
                guard !Task.isCancelled else { return }
                failures[mode] = error.localizedDescription
            }
        }
    }
}
