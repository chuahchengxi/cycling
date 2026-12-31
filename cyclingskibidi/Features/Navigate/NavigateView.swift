//
//  NavigateView.swift
//  cyclingskibidi
//
//  Turn-by-turn. Guidance banner across the top, the route under a
//  heading-locked camera, and a sheet that goes from a single progress line, to
//  the pause / end controls, to the full turn list. Ending the trip swaps this
//  screen for the finished screen — the conditional render on the board.
//

import SwiftUI
import SwiftData
import MapKit
import UserNotifications
import Combine

struct NavigateView: View {
    @Environment(Trip.self) private var trip
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var sideways: Bool { verticalSizeClass == .compact }
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var obstacles: [Obstacle]

    @State private var focus: MapFocus?
    /// The camera rides along (tilted, ahead of you, zoom by speed) until the rider pans; Recenter resumes.
    @State private var following = true
    @State private var recenterAt: Date?
    @State private var lastCameraPosition: CLLocationCoordinate2D?
    @AppStorage(AppSettings.autoRecenter) private var autoRecenter = true
    @AppStorage(AppSettings.batterySaver) private var batterySaver = false
    /// Which figures the ride box shows (Settings → During a ride).
    @AppStorage(RideStat.storageKey) private var rideStats = ""
    @State private var detent: PresentationDetent = .height(190)
    @State private var line: [CLLocationCoordinate2D] = []
    @State private var placing = false
    @State private var pending: PendingObstacle?
    @State private var showSheet = true
    /// A sight the rider tapped on the map: its full brief in a Kit card. (Passing one goes in the banner.)
    @State private var tappedSight: Sight?
    @State private var confirmEnd = false
    /// End ride tapped: the panel closes, then the ride screen asks. A question on the panel would go when the phone turns.
    @State private var ending = false
    /// "Sunset: lights on" in the banner for 8 s, once per ride.
    @State private var sunsetBanner = false

    private var recorder: RideRecorder { trip.recorder }

    var body: some View {
        Group {
            if trip.saveFailed {
                VStack {
                    Text("Couldn’t save your ride.")
                    KitButton(title: "Try again", style: .primary) { trip.save(in: context) }
                    KitButton(title: "Keep it for later") { trip.keepForLater(in: context) }
                }
                .interactiveDismissDisabled()
            } else if let ride = trip.finished {
                // Only dismiss here: clearing the trip now would show the ride screen again for a
                // frame, which started a new ride and spoke the first direction. ContentView clears it.
                FinishedView(ride: ride, kitNote: recorder.kitSummary) { dismiss() }
            } else {
                navigating
            }
        }
        .animation(.default, value: trip.finished == nil)
    }

    // MARK: Navigating

    /// Collapsed nav-sheet detent. The side buttons clear this plus the home-
    /// indicator inset the sheet sits on, so the bottom one isn't tucked under it.
    private static let collapsedSheet: CGFloat = 190
    /// What the sheet covers at the bottom: nothing on its side, where it's a panel on the left.
    private var sheetHeight: CGFloat { sideways ? 0 : Self.collapsedSheet }

    private var navigating: some View {
        GeometryReader { geo in
            let clearance = geo.safeAreaInsets.bottom + sheetHeight + 12
            ZStack(alignment: .top) {
                map.ignoresSafeArea(edges: showSheet && !ending ? [.top, .trailing] : [.top, .horizontal])   // beside the side panel, if it's there
                if dynamicTypeSize.isAccessibilitySize {
                    // Leave room below the scrollable guidance for the map and its buttons.
                    VStack(alignment: .trailing, spacing: 10) {
                        ScrollView { guidance }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(maxHeight: max(0, geo.size.height - sheetHeight) / 2)
                        if bannerMessage?.kind == .passing {
                            HStack(spacing: 8) {
                                KitButton(title: "Stop here", style: .primary, action: stopHere)
                                KitButton(title: "Skip", action: skip)
                            }
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .padding(.horizontal, 12)
                        }
                        Spacer(minLength: 0)
                        sideButtons
                    }
                    .padding(.bottom, clearance)
                } else {
                    guidance
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !dynamicTypeSize.isAccessibilitySize { sideButtons.padding(.bottom, clearance) }
            }
            .overlay { tappedSightCard }
            .overlay(alignment: .bottom) { parkCard.padding(.bottom, clearance) }
            .overlay { arrivedCard }
            .overlay(alignment: .bottom) { if placing { placementBar } }   // under the takeovers, or it covers their buttons
            .overlay { kitAlarm }
            .overlay { fallOverlay }
            .animation(.default, value: recorder.passingSight?.id)
            .animation(.default, value: tappedSight?.id)
            .animation(.default, value: placing)
            .animation(.default, value: recorder.nearHazard == nil)
            .animation(.default, value: recorder.alarm?.key)
            .animation(.default, value: recorder.walkingThrough)
            .animation(.default, value: recorder.fallPhase)
            .animation(.default, value: recorder.atParking)
            .animation(.default, value: recorder.arrived)
            .ignoresSafeArea(edges: .bottom)
        }
        .onAppear(perform: begin)
        // Wait for Kit's turn in the banner, including after a full-screen warning.
        .task(id: visibleKitNote) {
            guard let note = visibleKitNote else { return }
            UIAccessibility.post(notification: .announcement, argument: note)
            try? await Task.sleep(for: .seconds(BannerMessage.passingSeconds))
            if !Task.isCancelled, recorder.kitNote == note { recorder.dismissKitNote() }
        }
        // The banner shows it; VoiceOver hears it once per approach.
        .onChange(of: recorder.crossingAnnouncementID) {
            guard let c = recorder.crossingAhead else { return }
            UIAccessibility.post(notification: .announcement, argument: "\(c.title) \(c.detail)")
        }
        .onChange(of: recorder.wrongWay) {
            if recorder.wrongWay { UIAccessibility.post(notification: .announcement, argument: GuidanceBanner.turnRound) }
        }
        // A ride keeps the screen awake, so the HELP screen is there when someone picks the phone up.
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: recorder.fallPhase) { _, phase in
            guard phase != .none else { return }
            pending = nil; placing = false; confirmEnd = false; ending = false   // the takeover must not sit under a form or question
            showSheet = true   // placing had put the panel away; it's back after "I'm OK"
        }
        .onChange(of: recorder.alarm?.key) { _, key in
            if key != nil { pending = nil; confirmEnd = false; ending = false }   // nor a warning under the form or "End this ride?"
        }
        // The countdown's deadline lives on the recorder; the view just ticks it.
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            recorder.tickFall()
            if autoRecenter, !following, let deadline = recenterAt, Date.now >= deadline,
               recorder.phase == .running, !placing, pending == nil, tappedSight == nil,
               recorder.alarm == nil, recorder.fallPhase == .none, sideways || detent == .height(190) {
                recenter()
            }
        }
        // Every marked hazard warns on approach, whatever route is being ridden.
        .onChange(of: obstacles, initial: true) { recorder.hazards = obstacles.filter(\.isActive) }
        .mapPanel(isPresented: Binding(   // a full-screen takeover hides the nav sheet, whoever asks for it back
            get: { showSheet && !ending && !recorder.arrived && recorder.alarm == nil && recorder.fallPhase == .none },
            set: { if !recorder.arrived && recorder.alarm == nil && recorder.fallPhase == .none { showSheet = $0 } }),
                  onDismiss: { if ending { confirmEnd = true } }) {
            Group { if sideways { ScrollView { navSheet } } else { navSheet } }
                // The 190 pt detent can't grow, so its numbers stop at AX1 and shrink rather than truncate.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .minimumScaleFactor(0.6)
                .presentationDetents([.height(190), .fraction(0.5), .large], selection: $detent)
                .presentationBackgroundInteraction(.enabled)
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled()
        }
        // Presented from the main nav view, never stacked on the persistent nav
        // sheet — that sheet is hidden while placing, so the two never coexist.
        .sheet(item: $pending, onDismiss: { showSheet = true }) { item in
            ObstacleReportView(coordinate: item.coordinate, onSaveClosed: { recorder.rerouteAround(closed: $0) })
                .presentationDetents([.medium])
        }
        .alert("End this ride?", isPresented: $confirmEnd) {
            Button("End ride", role: .destructive, action: end)
            Button("Keep riding", role: .cancel) {}
        } message: {
            Text(recorder.wentNowhere ? "You haven't moved, so there's no ride to save." : "Your ride is saved to your stats.")
        }
        .onChange(of: confirmEnd) { if !confirmEnd { ending = false } }
        .alert("Location is off", isPresented: .constant(recorder.authorizationDenied)) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("End trip", role: .cancel) { end() }
        } message: {
            Text("Turn-by-turn needs your location while you ride.")
        }
    }

    private var guidance: some View {
        VStack(alignment: .leading, spacing: 8) {
            let message = bannerMessage
            // Show the pass-by separately so the banner never starts its countdown at large sizes.
            let persistent = dynamicTypeSize.isAccessibilitySize && message?.kind == .passing
            if persistent, let message {
                KitBubble(label: message.label, text: message.text, mood: message.mood)
            }
            GuidanceBanner(step: recorder.currentStep,
                           distance: recorder.distanceToManeuver,
                           offRoute: recorder.offRoute,
                           rerouting: recorder.rerouting,
                           wrongWay: recorder.wrongWay,
                           approachingRoute: recorder.approachingRoute,
                           message: persistent ? nil : message,
                           onStop: stopHere, onSkip: skip,
                           onDismiss: {
                               if message?.kind == .failure { recorder.dismissRerouteFailure() }
                               else { recorder.dismissKitNote() }
                           },
                           onTimeout: { if !Task.isCancelled { recorder.passingSight = nil } },
                           onReroute: recorder.canReroute ? { recorder.rerouteNow() } : nil)
            RideStatusView(recorder: recorder, batterySaver: batterySaver)
            if message == nil && !placing && !recorder.autoPaused && !recorder.approachingRoute {
                UpcomingClimbView(recorder: recorder)
                    .environment(\.climbRouteLine, line)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, sideways ? 12 : 0)   // no status bar to sit under
    }

    private func stopHere() {
        if let s = recorder.passingSight { recorder.kitVerdict(s, stopped: true) }
        recorder.passingSight = nil
        // Stopping is a break: pause the clock and show Resume.
        recorder.pause()
        detent = .fraction(0.5)
    }

    private func skip() {
        if let s = recorder.passingSight { recorder.kitVerdict(s, stopped: false) }
        recorder.passingSight = nil
    }

    private var visibleKitNote: String? {
        guard scenePhase == .active, recorder.alarm == nil, recorder.fallPhase == .none, sideways || detent != .large,
              pending == nil, !recorder.arrived else { return nil }
        return bannerMessage?.kitAnswer
    }

    /// The one Kit message in the guidance banner (Figma v3 · 04, 05, 14, 16).
    private var bannerMessage: BannerMessage? {
        BannerMessage.pick(failure: recorder.rerouteFailure, blocked: recorder.rerouteBlockedReason,
                           walking: recorder.walkingThrough,
                           buzz: AppSettings.flag(AppSettings.warnBeep),
                           hazard: recorder.alarm == nil ? recorder.nearHazard : nil,   // the takeover replaces it
                           crossing: recorder.crossingAhead,
                           sunset: sunsetBanner,
                           passing: recorder.passingSight,
                           kit: recorder.kitNote)
    }

    /// Park and walk: at the parking, where to lock up and the walk on (Kit, voice says it once).
    @ViewBuilder
    private var parkCard: some View {
        if !placing, recorder.atParking, let leg = recorder.walkLeg, recorder.alarm == nil, recorder.fallPhase == .none {
            KitBubble(label: "Kit · park here", text: "\(leg.parkLine)\n\(leg.walkLine)") {
                KitButton(title: "Start walking", icon: "kit-icon-play", style: .primary) {
                    recorder.startWalking()
                    line = leg.polyline.coordinates
                    detent = .height(190)
                }
            }
            .padding(.horizontal, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// At the door: the trip is done. Done saves the ride (ridden part only) as End ride does.
    @ViewBuilder
    private var arrivedCard: some View {
        if let message = recorder.arrivalMessage {
            ZStack {
                Color.black.opacity(0.25).ignoresSafeArea()
                KitBubble(label: "Kit", text: message) {
                    KitButton(title: "Done", icon: "kit-icon-check", style: .primary, action: end)
                }
                .padding(.horizontal, 20)
            }
            .transition(.opacity)
        }
    }

    /// A sight tapped on the map: its brief over a dim scrim; tap outside or close to dismiss.
    @ViewBuilder
    private var tappedSightCard: some View {
        if let sight = tappedSight {
            ZStack {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .onTapGesture { tappedSight = nil }
                PassBySightCard(sight: sight) { tappedSight = nil }
                    .padding(.horizontal, 20)
            }
            .transition(.opacity)
        }
    }

    /// Full-screen Kit alarm: a no-bike entrance (Figma v3 · 12), a hazard, a closure or a walk stretch.
    @ViewBuilder
    private var kitAlarm: some View {
        if recorder.fallPhase == .none, let alarm = recorder.alarm {
            KitAlarmView(alarm: alarm,
                         onPrimary: { recorder.alarmPrimary() },
                         onSecondary: {
                             if case .noBikes = alarm.kind {
                                 recorder.dismissAlarm()
                                 following = false
                                 recenterAt = nil
                                 focus = .region(MKCoordinateRegion(center: alarm.coordinate.cl, latitudinalMeters: 400, longitudinalMeters: 400))
                             } else { recorder.alarmSecondary() }
                         },
                         onNotThere: { recorder.silenceAlarm() })
                .id(alarm.key)   // a new alarm replays its haptic
                .transition(.opacity)
        }
    }

    /// A confirmed fall takes over the whole screen: first the countdown, then HELP.
    @ViewBuilder
    private var fallOverlay: some View {
        switch recorder.fallPhase {
        case .asking(let deadline):
            AreYouOKView(deadline: deadline,
                         onOK: { recorder.imOK() },
                         onRingNow: { recorder.ringNow() })
                .transition(.opacity)
        case .ringing(let since):
            let helpSpot = recorder.helpSpot
            HelpAlarmView(since: since, place: helpSpot.place, kmAlong: recorder.distance / 1000,
                          coordinate: helpSpot.coordinate, onStop: { recorder.stopHelp() })
                .transition(.opacity)
        case .none:
            EmptyView()
        }
    }

    private var map: some View {
        // Only taps while placing do anything; pan/zoom are untouched.
        OfflineMap(lines: [MapLine(coords: line, color: .systemBlue, width: 7)],
                   pins: mapPins, focus: focus, showsUser: true,
                   onTap: { coord in if placing { place(at: coord) } },
                   onUserMove: { following = false; recenterAt = nil },
                   onMoveFinished: { recenterAt = Date.now.addingTimeInterval(12) },
                   rotates: true, night: recorder.isDark)
            .onChange(of: recorder.snapped.map { Coord($0) }) { _, point in
                if point != nil { follow(force: false) }
            }
    }

    private var mapPins: [MapPin] {
        var pins: [MapPin] = []
        if let step = recorder.currentStep {
            pins.append(MapPin(id: "step", coordinate: step.coordinate, title: step.instruction,
                               look: .marker(symbol: step.maneuver.symbol, tint: UIColor(KitColor.shadow))))
        }
        if let end = line.last {
            pins.append(MapPin(id: "finish", coordinate: end, title: "Finish", look: .marker(symbol: "flag.checkered", tint: .systemRed)))
        }
        pins += obstacles.filter(\.isActive).map { o in
            MapPin(id: o.pinID, coordinate: o.coordinate, title: o.kind.rawValue, look: .view(AnyView(ObstacleBadge(kind: o.kind))))
        }
        if let pending {
            pins.append(MapPin(id: "pending", coordinate: pending.coordinate, title: "New obstacle",
                               look: .view(AnyView(ObstacleBadge(kind: .pothole)))))
        }
        pins += recorder.sights.map { sight in
            MapPin(id: sight.id.uuidString, coordinate: sight.coordinate, title: sight.name,
                   look: .view(AnyView(SightBadge(sight: sight))), onTap: placing ? nil : { tappedSight = sight })
        }
        return pins
    }

    /// Map controls (Kit, Figma 217:340): square icon buttons; hazards are caution gold.
    private var sideButtons: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 10))
        return layout {
            if recorder.stage == .riding {
                KitIconButton(icon: "kit-icon-hazard", label: "Mark obstacle", caution: true, size: 52) {
                    placing = true
                    showSheet = false
                }
            }
            KitIconButton(icon: "kit-icon-locate", label: "Recenter map", size: 52) {
                recenter()
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.trailing, 12)
    }

    /// Compact placement prompt shown while the rider is choosing a hazard spot.
    private var placementBar: some View {
        HStack(spacing: 12) {
            Image("kit-icon-hazard").renderingMode(.template).resizable().frame(width: 22, height: 22).accessibilityHidden(true)
            Text("Tap the blue route to place the obstacle")
                .font(.subheadline.weight(.medium))
            Spacer(minLength: 8)
            Button { placing = false; pending = nil; showSheet = true } label: {
                Text("Cancel").font(.subheadline.bold()).frame(minHeight: 52)
            }
        }
        .foregroundStyle(KitColor.ink)
        .kitCard(shadow: true, padding: 12)
        .padding(.horizontal, 16)
        .padding(.trailing, sideways ? 60 : 0)   // beside the map buttons, which sit this low sideways
        .padding(.bottom, 24)
    }

    // MARK: Sheet

    private var navSheet: some View {
        VStack(spacing: 0) {
            KitTimer(elapsed: recorder.movingSeconds,
                     // On foot only the walk's distance to go and arrival matter.
                     stats: (recorder.stage == .walking ? [.toGo, .arrival] : RideStat.decode(rideStats)).map { ($0.value(recorder), $0.caption) },
                     progress: recorder.progress)
                .padding(.horizontal, 16)
                .padding(.top, 18)

            if recorder.plannedBike == .rental, recorder.stage == .riding {
                // Pickup is over once navigation starts. Give the timer and controls first claim on space.
                ViewThatFits(in: .vertical) {
                    Text("Includes \(Fmt.duration(recorder.plannedBike.parkBikeSeconds)) to park your rental bike.")
                        .font(.footnote)
                        .foregroundStyle(KitColor.ink)
                        .padding(.horizontal, 8)
                        .background(KitColor.paper)   // the sheet is glass: a dark map would show through behind it
                        .padding(.top, 4)
                    Color.clear.frame(height: 0)
                }
                .layoutPriority(detent == .large ? 0 : -1)
            }

            if sideways || detent != .height(190) {
                controls.padding(.top, 18)
            }
            if sideways || detent == .large {
                Divider().padding(.top, 12)
                if sideways { turns } else { ScrollView { turns } }
            }
            Spacer(minLength: 0).layoutPriority(-2)
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            // Speed and distance ridden, unless the ride box already shows them.
            let extra = [RideStat.ridden, .speed].filter { !RideStat.decode(rideStats).contains($0) }
            if !extra.isEmpty {
                HStack(spacing: 24) {
                    ForEach(extra) { KitStat(value: $0.value(recorder), caption: $0.caption, style: .title3).frame(maxWidth: .infinity) }
                }
            }

            HStack(spacing: 12) {
                KitButton(title: recorder.phase == .running ? "Pause" : "Resume",
                          icon: recorder.phase == .running ? "kit-icon-pause" : "kit-icon-play",
                          style: recorder.phase == .running ? .secondary : .primary) {
                    if recorder.phase == .running { recorder.pause() } else {
                        recorder.resume()
                        detent = .height(190)   // back to riding: just the ride box
                    }
                }
                // A hold, so a bump or a wet glove can't end the ride.
                KitButton(title: "End ride", icon: "kit-icon-stop", style: .destructive) { ending = true }
            }
            if recorder.stage == .riding {
                // Answered from the bundled places, then ridden to as the next stop.
                HStack(spacing: 12) {
                    KitButton(title: "Nearest water", style: .tertiary) {
                        detent = .height(190)
                        recorder.rideToNearest("drinkingWater", called: "water")
                    }
                    KitButton(title: "Nearest toilet", style: .tertiary) {
                        detent = .height(190)
                        recorder.rideToNearest("toilets", called: "toilet")
                    }
                }
                .disabled(recorder.rerouting)
            }
            #if DEBUG
            KitButton(title: "Simulate fall", icon: "kit-icon-hazard", style: .tertiary) { recorder.fallDetected() }
            #endif
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private var turns: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(recorder.upcomingSteps) { step in
                StepRow(step: step,
                        distanceLabel: Fmt.km(max(0, step.maneuverOffset - recorder.distanceAlong)))
            }
        }
        .padding(20)
    }

    // MARK: Actions

    private func recenter() {
        following = true
        recenterAt = nil
        follow()
    }

    /// Point the ride camera at the rider's next stretch.
    private func follow(force: Bool = true) {
        guard following, !placing else { return }
        guard let at = recorder.snapped else {
            // Keep the departure visible while GPS is warming up or unavailable.
            guard let start = line.first else { return }
            let next = line.first { Geo.distance(start, $0) >= 12 }
            let heading = next.map { Geo.bearing(from: start, to: $0) } ?? 0
            focus = .camera(center: start, heading: batterySaver ? 0 : heading, distance: 950, pitch: batterySaver ? 0 : 20)
            return
        }
        if batterySaver {
            if !force, let previous = lastCameraPosition, Geo.distance(previous, at) < 25 { return }
            lastCameraPosition = at
            focus = .camera(center: at, heading: 0, distance: 950, pitch: 0)
            return
        }
        let cam = Self.rideCamera(at: at, course: recorder.course, speed: recorder.rollingSpeed, toTurn: recorder.distanceToManeuver)
        focus = .camera(center: cam.center, heading: recorder.course, distance: cam.distance, pitch: cam.pitch)
    }

    /// Zoomed out with speed (more road ahead), in for a close turn; looking ahead so the
    /// rider sits low on screen with the way forward above them.
    nonisolated static func rideCamera(at p: CLLocationCoordinate2D, course: Double, speed: Double, toTurn: Double)
        -> (center: CLLocationCoordinate2D, distance: Double, pitch: Double) {
        // Ease in over the approach instead of jumping at a single GPS threshold.
        let approach = toTurn > 0 ? min(1, max(0, (180 - toTurn) / 100)) : 0
        let cruise = min(max(740 + speed * 48, 740), 1250)
        let distance = cruise + (610 - cruise) * approach
        let ahead = distance * 0.085, b = course * .pi / 180
        let center = CLLocationCoordinate2D(latitude: p.latitude + ahead * cos(b) / 111_320,
                                            longitude: p.longitude + ahead * sin(b) / (111_320 * cos(p.latitude * .pi / 180)))
        return (center, distance, 42 - 12 * approach)
    }

    static func selfCheckCamera() {
        let p = CLLocationCoordinate2D(latitude: 1.3, longitude: 103.8)
        let slow = rideCamera(at: p, course: 0, speed: 2, toTurn: 500), fast = rideCamera(at: p, course: 0, speed: 8, toTurn: 500)
        assert(fast.distance > slow.distance, "faster shows more road")
        assert(rideCamera(at: p, course: 0, speed: 8, toTurn: 80).distance < fast.distance, "a close turn zooms in")
        let before = rideCamera(at: p, course: 0, speed: 8, toTurn: 121)
        let after = rideCamera(at: p, course: 0, speed: 8, toTurn: 119)
        assert(abs(before.distance - after.distance) < 14, "GPS jitter must not jump the zoom")
        assert(slow.center.latitude > p.latitude, "looks ahead northward at course 0")
        assert(rideCamera(at: p, course: 90, speed: 2, toTurn: 500).center.longitude > p.longitude, "looks ahead east at course 90")
    }

    private func begin() {
        guard trip.finished == nil else { return }
        line = recorder.currentLine
        follow()
        recorder.onReroute = { plan in line = plan.polyline.coordinates }
        recorder.onWalkLine = { line = $0.coordinates }
        recorder.onWalkExit = {
            guard AppSettings.flag(AppSettings.warnBeep) else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        recorder.onAlarmWarn = { _ in
            guard AppSettings.flag(AppSettings.warnBeep) else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        recorder.onSunset = {
            sunsetBanner = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            Task { try? await Task.sleep(for: .seconds(8)); sunsetBanner = false }
        }
        if recorder.phase == .idle { recorder.start() }
        UIApplication.shared.isIdleTimerDisabled = true
        var askNotifications = (RiderProfile.decode(UserDefaults.standard.string(forKey: RiderProfile.storageKey) ?? "") ?? RiderProfile()).fallSensitivity != .off
        #if DEBUG
        if Demo.screen != nil { askNotifications = false }   // a permission alert would cover the screenshots
        #endif
        if askNotifications {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// Snap the tapped point onto the displayed route and stage it for the form.
    /// No GPS or route-start fallback: a tap that can't snap places nothing.
    private func place(at coord: CLLocationCoordinate2D) {
        guard let snapped = Geo.snap(coord, to: line, cumulative: Geo.cumulative(line))?.coordinate
        else { return }
        placing = false
        pending = PendingObstacle(coordinate: snapped)
    }

    private func end() {
        trip.end(in: context)
    }
}

// MARK: - Sight card

/// A sight's brief, from a tap on its map pin, as a Kit card over the map.
struct PassBySightCard: View {
    let sight: Sight
    let onClose: () -> Void
    /// Opens the full place sheet (map, Apple's place card); nil hides the button.
    var onMore: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                KitAvatar(mood: .happy, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sight.name).font(.title3.bold())
                    Text(Discovery.icon(for: sight.category).label).font(.subheadline).foregroundStyle(KitColor.muted)
                }
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image("kit-icon-close").renderingMode(.template).resizable().frame(width: 20, height: 20)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Close")
            }
            // Scrolls when there's no height for all of it.
            ViewThatFits(in: .vertical) {
                SightDetail(sight: sight, showsCategory: false)
                ScrollView { SightDetail(sight: sight, showsCategory: false).frame(maxWidth: .infinity, alignment: .leading) }
            }
            if let onMore { KitButton(title: "Details", icon: "kit-icon-chevron", style: .tertiary, action: onMore) }
        }
        .foregroundStyle(KitColor.ink)
        .kitCard(shadow: true, padding: 16)
    }
}

// MARK: - Banner

/// The Kit message that slides into the guidance banner. One at a time, most urgent first.
nonisolated struct BannerMessage: Equatable {
    enum Kind: Equatable { case failure, blocked, walking, hazard, crossing, kit, sunset, passing }
    let kind: Kind
    let label: String
    let text: String
    /// Replaces the distance row for a blocked reroute.
    var headline: String? = nil
    /// Replaces the instruction line.
    var subtitle: String? = nil
    var kitAnswer: String? { kind == .kit ? text : nil }
    var mood: KitAvatar.Mood { kind == .passing || kind == .sunset || kind == .kit ? .happy : .alarmed }
    /// Pass-bys hide on their own after this long (the pixel bar shows time left); warnings stay.
    static let passingSeconds = 8.0

    static func pick(failure: String?, blocked: String?, walking: String?, buzz: Bool = false, hazard: HazardAlert?, crossing: KitAlarm? = nil, sunset: Bool = false, passing: Sight?, kit: String? = nil) -> BannerMessage? {
        if let failure { return .init(kind: .failure, label: "Kit · sorry", text: failure) }   // the text says why: no way, no signal, none nearby
        if let blocked {
            return .init(kind: .blocked, label: "Kit · no way round",
                         text: "Bikes aren't allowed on the way round I found. I'll try again in 100 m.",
                         headline: "Off route", subtitle: blocked)
        }
        if let hazard, walking == nil {
            let note = hazard.note.isEmpty ? "Slow down and go carefully." : hazard.note
            return .init(kind: .hazard, label: "Kit · \(hazard.kind.rawValue) in \(Fmt.km(hazard.distance))", text: note)
        }
        if let crossing {   // under the turn, which stays readable
            // What it is goes in the label ("Busy crossing", "School zone"), so it's first at any text size.
            let what = crossing.title.prefix { $0 != ":" }.replacing(" ahead", with: "")
            let walk = walking == nil ? "" : "Walk your bike. "
            return .init(kind: .crossing, label: "Kit · \(what) in \(Fmt.km(crossing.distance))", text: "\(walk)\(crossing.title.hasSuffix(".") ? crossing.title : crossing.title + ".") \(crossing.detail)")
        }
        if let walking {
            return .init(kind: .walking, label: "Kit · \(walking)",
                         text: buzz ? "Walk your bike. I'll buzz when you can ride again." : "Walk your bike.")
        }
        if let kit { return .init(kind: .kit, label: "Kit · found it", text: kit) }
        if sunset { return .init(kind: .sunset, label: "Kit · sunset", text: "Sunset: lights on, white at the front and red at the back.") }
        if let passing {
            return .init(kind: .passing, label: "Kit · coming up",
                         text: [passing.name, passing.note].compactMap { $0 }.joined(separator: ". "))
        }
        return nil
    }

    static func selfCheck() {
        let hazard = HazardAlert(kind: .pothole, distance: 120, note: "")
        let sight = Sight(name: "Red bridge", category: "bridge", lat: 1.4, lon: 103.9)
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: nil, passing: nil) == nil, "nothing to say, no box")
        assert(pick(failure: "x", blocked: "y", walking: "z", hazard: hazard, passing: sight)?.kind == .failure, "a failed reroute wins")
        assert(pick(failure: nil, blocked: "y", walking: "z", hazard: hazard, passing: sight)?.kind == .blocked, "then the blocked reroute")
        let walk = pick(failure: nil, blocked: nil, walking: "Henderson Waves", hazard: hazard, passing: sight)
        assert(walk?.text == "Walk your bike." && walk?.headline == nil && walk?.subtitle == nil,
               "pushing keeps the turn and distance visible without promising a disabled buzz")
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: hazard, passing: sight)?.kind == .hazard, "a hazard beats a pass-by")
        let crossing = KitAlarm(key: "x", kind: .crossing, title: "Busy crossing ahead: no lights", detail: "Slow down and look both ways.", distance: 50, coordinate: Coord(lat: 1.3, lon: 103.8))
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: hazard, crossing: crossing, passing: sight)?.kind == .hazard, "a marked hazard beats a crossing")
        let c = pick(failure: nil, blocked: nil, walking: nil, hazard: nil, crossing: crossing, sunset: true, passing: sight, kit: "x")
        assert(c?.kind == .crossing && c?.text == "Busy crossing ahead: no lights. Slow down and look both ways.", "a crossing beats Kit's chat")
        assert(c?.label == "Kit · Busy crossing in 50 m", "the label says what it is: \(c?.label ?? "")")
        assert(c?.headline == nil && c?.subtitle == nil, "the next turn stays readable under a crossing")
        let both = pick(failure: nil, blocked: nil, walking: "Footpath", hazard: nil, crossing: crossing, passing: nil)
        assert(both?.text.contains("Walk your bike.") == true && both?.text.contains(crossing.detail) == true &&
               both?.headline == nil && both?.subtitle == nil, "a crossing while pushing keeps both warnings under the turn")
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: hazard, passing: nil)?.text == "Slow down and go carefully.")
        let p = pick(failure: nil, blocked: nil, walking: nil, hazard: nil, passing: sight)
        assert(p?.kind == .passing && p?.mood == .happy && p?.text == "Red bridge", "pass-by: happy Kit, the place's name")
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: nil, sunset: true, passing: sight)?.kind == .sunset, "sunset beats a pass-by")
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: hazard, sunset: true, passing: nil)?.kind == .hazard, "a hazard beats sunset")
        let answer = "Nearest water: Tap, 40 metres."
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: hazard, passing: sight, kit: answer)?.kitAnswer == nil, "a hazard delays the answer timer")
        assert(pick(failure: nil, blocked: nil, walking: nil, hazard: nil, passing: sight, kit: answer)?.kitAnswer == answer, "the answer gets its turn before a pass-by")
    }
}

/// Kit/guidance banner (Figma 229:2405): native material with the turn, the instruction
/// and, when Kit has something to say, Kit's message in the same card.
struct GuidanceBanner: View {
    static let turnRound = "Turn round when it's safe"
    let step: StoredStep?
    let distance: Double
    let offRoute: Bool
    let rerouting: Bool
    let wrongWay: Bool
    var approachingRoute = false
    var message: BannerMessage? = nil
    var onStop: () -> Void = {}
    var onSkip: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onTimeout: () -> Void = {}
    /// Shown as "Reroute from here"; nil hides it.
    var onReroute: (() -> Void)? = nil

    private var headline: String {
        if let h = message?.headline { return h }
        if rerouting { return "Recalculating…" }
        if offRoute { return "Off route" }
        if approachingRoute { return "Join the route" }
        return Fmt.km(distance)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if wrongWay {
                Label(Self.turnRound, systemImage: "arrow.uturn.backward").font(.headline)
            }
            HStack(spacing: 10) {
                turnIcon.accessibilityHidden(true)
                Text(headline).font(.system(.largeTitle, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.5)
                Spacer(minLength: 0)
            }
            .foregroundStyle((rerouting || offRoute) && message?.headline == nil ? Color.orange : Color.primary)
            Text(message?.subtitle ?? (approachingRoute ? "Directions begin on the blue line." : step?.instruction ?? "Follow the route"))
                .font(.body.weight(.medium))
            if let message {
                KitBubble(label: message.label, text: message.text, mood: message.mood) {
                    switch message.kind {
                    case .passing:
                        HStack(spacing: 8) {
                            KitButton(title: "Stop here", icon: "kit-icon-flag", style: .primary, action: onStop)
                            KitButton(title: "Skip", icon: "kit-icon-close", style: .secondary, action: onSkip)
                        }
                    case .failure:
                        KitButton(title: "OK", icon: "kit-icon-check", style: .tertiary, action: onDismiss)
                    case .kit:
                        KitButton(title: "Got it", icon: "kit-icon-check", style: .tertiary, action: onDismiss)
                    default: EmptyView()
                    }
                }
                if message.kind == .passing {
                    PassByCountdown(onTimeout: onTimeout).id(message.text)   // a new place restarts the clock
                }
            }
            if let onReroute { KitButton(title: "Reroute from here", icon: "kit-icon-locate", style: .primary, action: onReroute) }
        }
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 28))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
    }

    /// The pixel turn arrow for right and left turns (mirrored); SF Symbols for the rest.
    @ViewBuilder private var turnIcon: some View {
        let m = step?.maneuver
        if approachingRoute && message == nil {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.title2)
        } else if message?.kind == .blocked || rerouting || offRoute {
            Image("kit-icon-turn-right").renderingMode(.template).resizable().frame(width: 32, height: 32)
                .scaleEffect(x: -1)
        } else if m == .right || m == .slightRight || m == .sharpRight {
            Image("kit-icon-turn-right").renderingMode(.template).resizable().frame(width: 32, height: 32)
        } else if m == .left || m == .slightLeft || m == .sharpLeft {
            Image("kit-icon-turn-right").renderingMode(.template).resizable().frame(width: 32, height: 32).scaleEffect(x: -1)
        } else {
            Image(systemName: m?.symbol ?? "arrow.up").font(.system(size: 28, weight: .semibold)).frame(width: 32, height: 32)
        }
    }
}

/// The gold pixel bar under a pass-by: drains over `BannerMessage.passingSeconds`, then hides it.
private struct PassByCountdown: View {
    let onTimeout: () -> Void
    @State private var shownAt = Date.now

    var body: some View {
        TimelineView(.periodic(from: shownAt, by: 0.25)) { context in
            KitSegmentBar(progress: 1 - context.date.timeIntervalSince(shownAt) / BannerMessage.passingSeconds,
                          segments: 24, on: KitColor.gold, off: .gray.opacity(0.3), height: 4)
        }
        .accessibilityHidden(true)
        .task {
            try? await Task.sleep(for: .seconds(BannerMessage.passingSeconds))
            onTimeout()
        }
    }
}

/// Kit/timer (Figma 214:59): ride time, the three numbers and pixel progress, in a Kit card.
/// A figure the ride box can show; the rider picks up to four in Settings.
nonisolated enum RideStat: String, CaseIterable, Identifiable {
    case toGo, left, arrival, speed, ridden

    static let storageKey = "rideStats"
    static let defaults: [RideStat] = [.toGo, .left, .speed, .ridden]
    /// Four fit across the box without growing the collapsed sheet.
    static let maxShown = 4

    var id: String { rawValue }
    var caption: String {
        switch self {
        case .toGo: "to go"
        case .left: "left"
        case .arrival: "arrival"
        case .speed: "speed"
        case .ridden: "ridden"
        }
    }
    var title: String {
        switch self {
        case .toGo: "Distance to go"
        case .left: "Time left"
        case .arrival: "Arrival time"
        case .speed: "Speed"
        case .ridden: "Distance ridden"
        }
    }

    @MainActor func value(_ r: RideRecorder) -> String {
        switch self {
        case .toGo: Fmt.km(r.remainingDistance)
        case .left: Fmt.duration(r.remainingSeconds)
        case .arrival: Fmt.eta(r.remainingSeconds)
        case .speed: Fmt.speed(r.speed)
        case .ridden: Fmt.km(r.distance)
        }
    }

    /// Stored as "toGo,speed"; empty or unreadable means the defaults. Always in box order.
    static func decode(_ raw: String) -> [RideStat] {
        let picked = Set(raw.split(separator: ",").compactMap { RideStat(rawValue: String($0)) })
        return picked.isEmpty ? defaults : allCases.filter(picked.contains)
    }
    static func encode(_ stats: [RideStat]) -> String { stats.map(\.rawValue).joined(separator: ",") }

    static func selfCheck() {
        assert(decode("") == defaults, "nothing saved: defaults")
        assert(decode("speed,toGo") == [.toGo, .speed], "box order, not tap order")
        assert(decode(encode([.arrival, .ridden])) == [.arrival, .ridden], "round trip")
        assert(defaults.count <= maxShown)
    }
}

struct KitTimer: View {
    let elapsed: Double
    let stats: [(value: String, caption: String)]
    let progress: Double
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The side panel is narrow but scrolls: big text goes one to a row there.
    private var layout: AnyLayout {
        verticalSizeClass == .compact && dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 0))
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(Fmt.clock(elapsed)).font(.kitNumber(.title)).monospacedDigit()
                .accessibilityLabel("Riding for \(Fmt.clock(elapsed))")
            layout {
                ForEach(stats.indices, id: \.self) { i in
                    KitStat(value: stats[i].value, caption: stats[i].caption).frame(maxWidth: .infinity)
                }
            }
            KitSegmentBar(progress: progress, segments: 24)
        }
        .foregroundStyle(KitColor.ink)
        .kitCard(padding: 14)
    }
}

// MARK: - Bits

// MARK: - Marking an obstacle

/// The snapped spot awaiting the type/note form. Identifiable so it drives the
/// form via `.sheet(item:)` and also the orange preview marker on the map.
private struct PendingObstacle: Identifiable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
}

/// Mark an obstacle and keep it on this device: it warns on every later ride,
/// and a "Path closed" mark is avoided by every route from now on.
struct ObstacleReportView: View {
    let coordinate: CLLocationCoordinate2D?
    /// Fired after persisting a `.closed` obstacle, so the live ride can
    /// reroute around it. Other kinds only save.
    var onSaveClosed: (CLLocationCoordinate2D) -> Void = { _ in }

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .subheadline) private var kindIcon: CGFloat = 16
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var kind: ObstacleKind = .pothole
    @State private var note = ""
    @State private var keep: Keep = .week

    /// How long the mark lasts: through the last day, or until the rider removes it.
    enum Keep: Int, CaseIterable, Identifiable {
        case today = 0, threeDays = 2, week = 7, month = 30, untilRemoved = -1
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .today: return "Today"
            case .threeDays: return "3 days"
            case .week: return "1 week"
            case .month: return "1 month"
            case .untilRemoved: return "Until I remove it"
            }
        }
        var lastDay: Date? {
            self == .untilRemoved ? nil : Closures.sg.date(byAdding: .day, value: rawValue, to: Closures.now)
        }
    }

    private var columns: [GridItem] {
        // At accessibility sizes a full-width row reads as words, not split characters.
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 12) {
                    Text("What's on the path?")
                        .font(.title2.bold())
                    Spacer(minLength: 8)
                    Button { dismiss() } label: {
                        Image("kit-icon-close").renderingMode(.template).resizable()
                            .frame(width: 20, height: 20)
                            .frame(width: 44, height: 44)
                            .background(KitColor.paper)
                            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(ObstacleKind.allCases) { k in kindButton(k) }
                }

                TextField("Note (optional): e.g. deep, on the left", text: $note, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(12)
                    .frame(minHeight: 52, alignment: .top)
                    .background(KitColor.paper)
                    .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Keep it").font(.headline)
                    Picker("Keep it", selection: $keep) {
                        ForEach(Keep.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 52)
                    .background(KitColor.paper)
                    .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
                    Text("Remove it sooner from Your marks once it's cleared.")
                        .font(.footnote).foregroundStyle(KitColor.muted)
                }

                KitButton(title: "Mark it here", icon: "kit-icon-check", style: .primary, action: save)
                    .disabled(coordinate == nil)
                Text("Saved on this phone. It shows on this route's map and brief, so you see it coming next time.")
                    .font(.footnote).foregroundStyle(KitColor.muted)
            }
            .padding(20)
        }
        .kitScreen()
    }

    private func kindButton(_ k: ObstacleKind) -> some View {
        let selected = kind == k
        // A closed path is the one kind that reroutes the live ride (onSaveClosed).
        let icon = k == .closed ? "kit-icon-close" : "kit-icon-hazard"
        return Button { kind = k } label: {
            HStack(spacing: 10) {
                Image(icon).renderingMode(.template).resizable()
                    .frame(width: kindIcon, height: kindIcon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(k.rawValue).font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true).minimumScaleFactor(0.8)
                    if k == .closed {
                        Text("Reroutes you").font(.caption2).foregroundStyle(KitColor.muted)
                    }
                }
            }
            .foregroundStyle(KitColor.ink)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .padding(8)
            .background(selected ? KitColor.gold : KitColor.paper)
            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            // Gold is a light fill: keep its ink dark in both themes.
            .environment(\.colorScheme, selected ? .light : colorScheme)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func save() {
        guard let coordinate else { return dismiss() }
        let mark = Obstacle(kind: kind, at: coordinate, note: note)
        mark.expiresAt = keep.lastDay
        context.insert(mark)
        try? context.save()
        if kind == .closed { onSaveClosed(coordinate) }
        dismiss()
    }
}
