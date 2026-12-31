//
//  RideRecorder.swift
//  cyclingskibidi
//
//  Live navigation: consumes the location stream, runs it through Geo's snapper,
//  drives the turn banner, speaks the guidance, records the track, and hands
//  back a finished Ride at the end.
//

import Foundation
import CoreLocation
import AVFoundation
import Observation
import SwiftData
import UserNotifications

@Observable
@MainActor
final class RideRecorder {

    enum Phase { case idle, running, paused, finished }

    nonisolated enum FallPhase: Equatable, Codable, Sendable {
        case none, asking(deadline: Date), ringing(since: Date)
    }

    // Ride state
    private(set) var phase: Phase = .idle
    private(set) var autoPaused = false
    private(set) var distance: Double = 0
    private(set) var movingSeconds: Double = 0
    private(set) var speed: Double = 0
    private(set) var maxSpeed: Double = 0
    private(set) var track: [TrackPoint] = []
    private(set) var location: CLLocationCoordinate2D?
    /// The fix pulled onto the route line. Show this, not the raw fix.
    private(set) var snapped: CLLocationCoordinate2D?
    private(set) var course: Double = 0
    private(set) var authorizationDenied = false

    // Fall takeover (plan 6): 30 s "Are you OK?" before the HELP alarm.
    private(set) var fallPhase: FallPhase = .none
    static let askSeconds = 30.0
    /// Injectable so the DEBUG checks never wait on the clock or play audio.
    var now: () -> Date = { Sun.now }
    var startSound: (AlarmSound.Style) -> Void = { AlarmSound.shared.start($0) }
    var departureSound: () -> Void = {
        guard !RideRecorder.speechOff, !ProcessInfo.processInfo.arguments.contains("-selfcheck"),
              AppSettings.flag(AppSettings.warnBeep) else { return }
        AlarmSound.shared.offRoute()
    }
    var stopSound: () -> Void = {
        AlarmSound.shared.stop()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["help"])
    }
    var notifyHelp: (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }
    var hazardSound: (_ advance: Bool) -> Void = { advance in
        guard !RideRecorder.speechOff, !ProcessInfo.processInfo.arguments.contains("-selfcheck"),
              !advance || AppSettings.flag(AppSettings.warnBeep) else { return }
        AlarmSound.shared.hazard()
    }
    private let fallMonitor = FallMonitor()
    /// DEBUG checks replace the fall monitor and GPS start with this, so start() and resume() are testable.
    var startSensors: ((FallSensitivity) -> Void)?
    private var fallTimer: Task<Void, Never>?

    // Navigation state
    private(set) var steps: [StoredStep] = []
    private(set) var stepIndex: Int = 0
    private(set) var distanceToManeuver: Double = 0
    private(set) var distanceAlong: Double = 0
    private(set) var offRoute = false
    private(set) var rerouting = false
    /// Set when a manual reroute (e.g. around a marked closure) can't find a
    /// route; the current route is kept as-is. Cleared by `dismissRerouteFailure()`.
    private(set) var rerouteFailure: String?
    /// Set when the only reroute found adds a no-bike crossing: the old line is kept
    /// and the banner says so. Cleared when the rider rejoins or a good reroute applies.
    private(set) var rerouteBlockedReason: String?
    /// Kit's answer to a direct question ("Nearest water"), shown with Kit's face in the guidance banner.
    private(set) var kitNote: String?

    // No-bike ways (spec 6a)
    /// The no-bike entrance the rider is closing on, for the full-screen alarm.
    private(set) var noBikeAhead: (entrance: NoBikeEntrance, distance: Double)?
    /// Entrances the rider said aren't there ("It's not there"), by `NoBikeEntrance.key`; this ride only.
    private(set) var silencedNoBike: Set<String> = []
    /// The walk-your-bike zone the rider is in; moving time pauses while set.
    private(set) var walkingThrough: String?
    var onWalkExit: (() -> Void)?
    var noBikeEntrances: [NoBikeEntrance] = []   // filled off the main actor in load(route:)
    var walkZones: [(circle: NoGoCircle, name: String)] = []
    /// Footpaths on this line a PAB pushes along (`Route.walkClosures`), warned and walked like no-cycling zones.
    private var footpaths: [Closure] = []
    static let entranceRadius = 60.0
    /// An alarmed entrance re-arms once the rider is this far from it.
    static let entranceRearm = 120.0
    /// Metres outside a walk circle: walk mode starts at the edge and ends 15 m out (hysteresis for GPS noise).
    static let walkEnter = 0.0, walkExit = 15.0
    private var entranceAlarmed: Set<String> = []
    /// ponytail: course from the last 2 m+ of movement; tune on real rides if GPS heading noise misses real entries.
    private var noBikeLastFix: CLLocationCoordinate2D?
    private var noBikeClosest = Double.infinity

    // Sights along this route, and the one to surface right now as the rider
    // reaches it. The view binds a card to `passingSight` and clears it on close.
    private(set) var sights: [Sight] = []
    var passingSight: Sight?

    // Kit learning on this ride: the profile as it started, the categories the rider
    // already said Stop/Skip to, and the line for the finished page.
    private var kitBefore = RiderProfile()
    private var kitDecided: Set<String> = []
    private(set) var kitSummary: String?
    /// Where the profile lives: the same value the views bind with @AppStorage. Checks swap in memory.
    var loadProfile: () -> RiderProfile = {
        UserDefaults.standard.string(forKey: RiderProfile.storageKey).flatMap(RiderProfile.decode) ?? RiderProfile()
    }
    var saveProfile: (RiderProfile) -> Void = { UserDefaults.standard.set($0.encoded, forKey: RiderProfile.storageKey) }

    /// Every hazard the rider has marked (kept in step with the store by the
    /// view). Each one warns as the rider nears it, on every route.
    var hazards: [Obstacle] = [] {
        didSet {   // a mark made during the ride is right where the rider is: never alarm on it
            guard let here = location else { return }
            for h in hazards where !oldValue.contains(where: { $0 === h }) && Geo.distance(here, h.coordinate) < Self.warnDistance {
                shownAlarms.insert(Self.key(h)); warnedAlarms.insert(Self.key(h))
            }
        }
    }
    /// A hazard alarms only within this far of the line being ridden, and ahead of the rider.
    static let hazardOnLine = 25.0
    /// The nearest marked hazard within `hazardWarn`, for the banner; nil when clear.
    private(set) var nearHazard: HazardAlert?

    // MARK: Kit alarms (plan 6): one full-screen takeover at a time
    /// A hazard, closure or walk stretch inside `takeoverDistance`; the no-bike alarm wins over it.
    private(set) var obstacleAlarm: KitAlarm?
    var alarm: KitAlarm? {
        guard let n = noBikeAhead else { return obstacleAlarm }
        let expressway = n.entrance.kind == "expressway"
        return KitAlarm(key: n.entrance.key, kind: .noBikes(expressway: expressway),
                        title: expressway ? "Expressway ahead: bikes not allowed" : "No bikes ahead",
                        detail: n.entrance.name.isEmpty
                            ? (expressway ? "This slip road joins an expressway." : "Bikes aren't allowed on this way.")
                            : "This is the way onto \(NoBike.shortName(n.entrance.name)).",
                        distance: n.distance, coordinate: Coord(n.entrance.coordinate))
    }
    /// "It's not there" spots, for the rest of this ride (reroutes included).
    private(set) var silencedAlarms: Set<String> = []
    /// Alarms whose first sound + haptic has played this approach.
    private(set) var warnedAlarms: Set<String> = []
    private var shownAlarms: Set<String> = []
    private var alarmClosest = Double.infinity
    /// The pass each alarm is about (metres along the line). Once it's behind the rider the alarm re-arms for the next one.
    private var alarmPass: [String: Double] = [:]
    /// Closures and walk stretches the current line touches (recomputed on load and reroute).
    var alarmZones: [AlarmZone] = []
    /// Bundled dismount points and busy crossings on the current line (recomputed with the zones).
    var lineHazards: [(hazard: Hazard, along: Double, at: Coord)] = []
    /// Room to step round a dismount point ("Find a way round").
    static let dismountRadius = 30.0
    /// The first warning (sound + haptic) for an alarm still `warnDistance` away.
    var onAlarmWarn: ((KitAlarm) -> Void)?
    /// The next busy crossing, zone or ramp within `warnDistance` along the line. These never take
    /// over the screen, so the banner shows them, whatever the sound and speech settings.
    private(set) var crossingAhead: KitAlarm?
    var crossingAnnouncementID: String? {
        crossingAhead.map { "\($0.key)@\(alarmPass[$0.key] ?? 0)" }
    }

    // Night (plan 10): dark from sunset to sunrise, worked out on the phone.
    private(set) var isDark = false
    /// Once per ride, when a ride that started in daylight passes sunset.
    var onSunset: (() -> Void)?
    private var sunsetNudged = false

    var currentStep: StoredStep? { steps[safe: stepIndex] }
    var upcomingSteps: [StoredStep] { Array(steps.dropFirst(stepIndex)) }
    var routeLength: Double { cumulative.last ?? 0 }
    var remainingDistance: Double { max(0, routeLength - distanceAlong) }

    /// Remaining time from the rider's own rolling speed once they have one,
    /// falling back to the routing engine's estimate at the start.
    var remainingSeconds: Double {
        let live = rollingSpeed > 1
        let travel: Double
        if stage == .riding, plannedBike == .pab, !pushRanges.isEmpty {
            let pushing = pushRanges.reduce(0.0) { $0 + max(0, $1.upperBound - max(distanceAlong, $1.lowerBound)) }
            let ridePace = live ? rollingSpeed : Routing.speedKmh(mode, plannedBike, riderLevel) / 3.6
            travel = max(0, remainingDistance - pushing) / ridePace
                + Routing.duration(distance: pushing, ascent: 0, mode: mode, bike: plannedBike, walk: pushing)
                + (live ? 0 : climbSeconds * (1 - progress))
        } else {
            let pace = live ? rollingSpeed : (plannedDuration > 0 && routeLength > 0 ? routeLength / plannedDuration : 4.5)
            travel = remainingDistance / max(pace, 1)
        }
        guard stage == .riding, phase != .finished else { return travel }
        // By the time recording starts the bike has been found. Parking stays fixed
        // even when GPS replaces the planned pace or the rider pauses.
        return travel + (phase == .idle ? plannedBike.rentalBufferSeconds : plannedBike.parkBikeSeconds)
    }

    var progress: Double { routeLength > 0 ? min(1, distanceAlong / routeLength) : 0 }

    // Route being followed
    private var polyline: [CLLocationCoordinate2D] = []
    var currentLine: [CLLocationCoordinate2D] { polyline }
    private var cumulative: [Double] = []
    private var plannedDuration: Double = 0
    private var riderLevel: RiderLevel = .regular
    private(set) var plannedBike: BikeType = .regular

    private var pushRanges: [ClosedRange<Double>] = []
    private var climbSeconds = 0.0

    private func setRideEstimate(_ seconds: Double, bike: BikeType, walks: [[Coord]] = [], footpath: Double? = nil) {
        estimate = seconds
        estimateWalks = walks
        estimateFootpath = footpath
        plannedBike = bike
        plannedDuration = max(0, seconds - bike.rentalBufferSeconds)
        footpaths = Route.walkClosures(walks)
        pushRanges = []
        guard bike == .pab else { return }
        // walkedRuns uses vertices of this line, in order. Match the first edge
        // so a return trip through the same junction gets the right distance.
        func matches(_ i: Int, _ point: Coord) -> Bool {
            polyline[i].latitude == point.lat && polyline[i].longitude == point.lon
        }
        var cursor = 0
        for run in walks where run.count >= 2 {
            guard let start = (cursor..<polyline.count).first(where: {
                $0 + 1 < polyline.count && matches($0, run[0]) && matches($0 + 1, run[1])
            }) else { continue }
            // Short rideable gaps can be joined into one run. Follow all its
            // vertices so a repeated junction doesn't end the run early.
            cursor = start + 1
            for point in run.dropFirst(2) {
                guard let next = ((cursor + 1)..<polyline.count).first(where: { matches($0, point) }) else { break }
                cursor = next
            }
            pushRanges.append(cumulative[start]...cumulative[cursor])
        }
        let walk = pushRanges.reduce(0.0) { $0 + $1.upperBound - $1.lowerBound }
        climbSeconds = max(0, seconds - Routing.duration(distance: routeLength, ascent: 0, mode: mode, bike: bike,
                                                       level: riderLevel, footpath: footpath ?? 0, walk: walk))
    }

    private var routeName = ""
    /// The pins still to ride through, in order; the last is the finish. A reroute goes
    /// through all of them, so a detour on a loop doesn't head straight back to the start.
    private var pinsAhead: [Coord] = []
    static let pinPassed = 40.0
    private var mode: RideMode = .moderate
    private var scenic = 0.0
    private var lit = false
    private var acceptedCrossings: [Coord] = []
    private var lastAttempt: CLLocationCoordinate2D?
    private var reverseFixes = 0
    var wrongWay: Bool {
        guard reverseFixes >= 4 else { return false }
        // Give the follower two more fixes to confirm a nearby return leg at low speed.
        guard reverseFixes < 6, let snapped else { return true }
        let end = distanceAlong + 2 * (LineFollower.earlyTurn + LineFollower.clearMove)
        return !Geo.passes(snapped, of: polyline, cumulative: cumulative, in: distanceAlong...end,
                           lateral: LineFollower.clearlyNearer).contains {
            $0.along > distanceAlong && $0.along <= end && Self.angle(course, $0.course) > 120
        }
    }

    // Internals
    private var task: Task<Void, Never>?
    private var startedAt = Date.now
    private var recordingSince = Date.distantPast
    private var lastFixAt: Date?
    private var latestGPS: CLLocation?
    private var motionSince: Date?
    private static let gpsTimeout: TimeInterval = 10
    private static let goodAccuracy = 20.0
    private var lastRecorded: CLLocation?
    private var follower = LineFollower()
    private var offRouteStreak = 0
    /// True once the rider has snapped onto the line at least once. Until then
    /// there is no route to be "off" — so no recalculating at the start.
    private var joinedRoute = false
    var approachingRoute: Bool { stage == .riding && snapped != nil && !joinedRoute }
    var onRidingLine: Bool { stage == .riding && joinedRoute && offRouteStreak == 0 && !offRoute }
    private(set) var rollingSpeed: Double = 0
    private var passedSights: Set<UUID> = []
    /// Hazards already announced on this approach; re-armed once the rider is clear.
    private var warnedHazards: Set<String> = []
    private var say: (String) -> Void
    private var stopSpeech: () -> Void

    init() {
        let speaker = VoicePrompt()
        say = { text in
            guard !RideRecorder.speechOff, UserDefaults.standard.bool(forKey: AppSettings.dictation) else { return }
            speaker.say(text)
        }
        stopSpeech = { speaker.stop() }
    }

    /// Called when the rider has left the route and a new line is needed.
    var onReroute: ((RoutePlan) -> Void)?

    // MARK: Park and walk

    enum Stage: Equatable { case riding, walking }
    private(set) var stage: Stage = .riding
    /// The walk on from the bike parking (`Route.walkLeg`), if this trip parks and walks.
    private(set) var walkLeg: WalkLeg?
    private(set) var arrivalMessage: String?
    var arrived: Bool { arrivalMessage != nil }
    private var arrivalPending = false
    private var parkAnnounced = false
    /// Bumped when the ride or stage changes: a plan asked for before that is dropped when it arrives.
    private var planToken = 0
    private var automaticPlan = false
    private func dropPendingPlans() { planToken += 1; rerouting = false; automaticPlan = false }
    /// Re-plans the walk when the rider strays off it; a seam for the checks.
    var walkReplan: (Coord, Coord) async -> [Coord]? = { await RoadNetwork.walk($0, $1) }
    /// Plans a new bike route through these pins, round these circles; a seam for the checks. nil = the real planner.
    var bikeReplan: (([Coord], [NoGoCircle], Bool) async -> RoutePlan?)?
    /// The walk line changed (a walk re-plan), for the map.
    var onWalkLine: (([Coord]) -> Void)?
    static let parkRadius = 30.0, arriveRadius = 20.0
    // The routed walk can be longer even when the rack is right by the door.
    private var needsWalk: Bool {
        guard let leg = walkLeg else { return false }
        return Geo.distance(leg.parking.coord.cl, leg.destination.cl) > Self.arriveRadius
    }
    /// Riding, with a walk to come, and within `parkRadius` of the parking: show the park card.
    var atParking: Bool {
        guard stage == .riding, needsWalk, let walkLeg, let here = location else { return false }
        return Geo.distance(here, walkLeg.parking.coord.cl) <= Self.parkRadius
    }

    // MARK: - Recovery

    var store: RideStore?
    private var routeID: PersistentIdentifier?
    private var backgroundSession: CLBackgroundActivitySession?
    private var saveTimer: Task<Void, Never>?
    private var estimate = 0.0
    private var estimateWalks: [[Coord]] = []
    private var estimateFootpath: Double?
    private var today: Set<RideContext> = []
    private var restoring = false

    nonisolated static func shouldRestore(savedAt: Date, now: Date, background: Bool, attempts: Int) -> Bool {
        attempts < 2 && (background || now.timeIntervalSince(savedAt) <= 30 * 60)
    }

    func checkpoint(fresh: Bool = false, endedAt: Date? = nil) {
        guard let store, let routeID, phase == .running || phase == .paused || endedAt != nil else { return }
        store.save(.init(savedAt: endedAt ?? .now, routeID: routeID, routeName: routeName,
                         line: polyline.map { Coord($0) }, steps: steps, distanceAlong: distanceAlong,
                         pins: pinsAhead, joined: joinedRoute, offRoute: offRoute,
                         estimate: stage == .walking ? plannedDuration : estimate, walks: estimateWalks, footpath: estimateFootpath,
                         bike: plannedBike, level: riderLevel, mode: mode, scenic: scenic, lit: lit,
                         crossings: acceptedCrossings, sights: sights, passed: passedSights,
                         walking: stage == .walking, leg: walkLeg, startedAt: startedAt,
                         distance: distance, movingSeconds: movingSeconds, maxSpeed: maxSpeed,
                         rollingSpeed: rollingSpeed, paused: phase == .paused, autoPaused: autoPaused,
                         fallPhase: fallPhase, ended: endedAt != nil,
                         silenced: silencedAlarms, silencedNoBike: silencedNoBike,
                         kitBefore: kitBefore, answers: kitDecided, sunsetNudged: sunsetNudged,
                         isDark: isDark, parkAnnounced: parkAnnounced, today: today,
                         trackCount: track.count, track: track), fresh: fresh)
    }

    func restore(_ saved: RideStore.Saved, startRecording: Bool = true) {
        reset()
        routeID = saved.routeID
        routeName = saved.routeName
        polyline = saved.line.coordinates
        cumulative = Geo.cumulative(polyline)
        steps = saved.steps
        distanceAlong = saved.distanceAlong
        advanceSteps(to: distanceAlong)
        if saved.joined || saved.walking {
            snapped = Geo.point(at: distanceAlong, on: polyline, cumulative: cumulative)
        }
        pinsAhead = saved.pins
        joinedRoute = saved.joined
        offRoute = saved.offRoute
        restoring = true
        mode = saved.mode
        riderLevel = saved.level
        scenic = saved.scenic
        lit = saved.lit
        acceptedCrossings = saved.crossings
        sights = saved.sights
        passedSights = saved.passed
        walkLeg = saved.leg
        stage = saved.walking ? .walking : .riding
        plannedBike = saved.bike
        if saved.walking {
            plannedDuration = saved.estimate
        } else if startRecording {
            setRideEstimate(saved.estimate, bike: saved.bike, walks: saved.walks, footpath: saved.footpath)
            loadEntrances()
            refreshWalkZones()
            refreshAlarmZones()
        }
        startedAt = saved.startedAt
        distance = saved.distance
        movingSeconds = saved.movingSeconds
        maxSpeed = saved.maxSpeed
        rollingSpeed = saved.rollingSpeed
        track = saved.track
        silencedAlarms = saved.silenced
        silencedNoBike = saved.silencedNoBike
        kitBefore = saved.kitBefore
        kitDecided = saved.answers
        today = saved.today
        sunsetNudged = saved.sunsetNudged
        isDark = saved.isDark
        parkAnnounced = saved.parkAnnounced
        phase = .paused
        // Leave the attempt count intact until the next ordinary checkpoint.
        if startRecording && !saved.paused {
            autoPaused = saved.autoPaused
            start(restored: true)
            fallPhase = saved.fallPhase
            switch fallPhase {
            case .asking(let deadline): countdown(until: deadline)
            case .ringing: playFallSound(.help)
            case .none: break
            }
        }
    }

    // MARK: - Lifecycle

    private func loadEntrances() {
        Task { [weak self] in
            let entrances = await Task.detached { NoBike.entrances }.value   // 1.7 MB decode stays off main
            self?.noBikeEntrances = entrances
        }
    }

    func load(route: Route, bike: BikeType? = nil, level: RiderLevel = .regular) {
        dropPendingPlans()
        routeID = route.persistentModelID
        polyline = route.polyline.coordinates
        cumulative = Geo.cumulative(polyline)
        steps = route.steps
        riderLevel = level
        let bike = bike ?? route.bike
        routeName = route.name
        pinsAhead = route.waypoints.count >= 2 ? Array(route.waypoints.dropFirst()) : route.polyline.last.map { [$0] } ?? []
        mode = route.mode
        lit = route.lit == true
        acceptedCrossings = route.noBikeCrossings
        rollingSpeed = 0
        walkingThrough = nil
        scenic = route.mode == .leisure ? route.scenic : 0
        resetProgress()
        sights = route.sights
        loadEntrances()
        setRideEstimate(route.currentExpectedSeconds(for: bike, level: level), bike: bike,
                        walks: route.walkSegments, footpath: route.footpathMeters)
        refreshWalkZones()
        passedSights.removeAll()
        passingSight = nil
        kitBefore = loadProfile(); today = kitBefore.today; kitDecided = []; kitSummary = nil
        rerouteFailure = nil; rerouteBlockedReason = nil
        nearHazard = nil
        warnedHazards.removeAll()
        obstacleAlarm = nil; crossingAhead = nil; warnedAlarms = []; shownAlarms = []
        refreshAlarmZones()
        sunsetNudged = false
        walkLeg = route.walkLeg; stage = .riding; arrivalMessage = nil; parkAnnounced = false
    }

    /// Locked up: follow the walk to the place. Ride stats stop here (`consume`), and the
    /// ride-only checks (hazards, no-bike, alarms, picks, falls) don't run on foot.
    func startWalking() {
        guard stage == .riding, needsWalk, let leg = walkLeg else { return }
        stage = .walking
        dropPendingPlans()
        rerouteFailure = nil; rerouteBlockedReason = nil; kitNote = nil
        clearAutoPause()
        endFall(stopMonitor: true)
        useWalkLine(leg.polyline, steps: leg.steps)
        pinsAhead = [leg.destination]
        rollingSpeed = 0
        sights = []; passingSight = nil
        nearHazard = nil; obstacleAlarm = nil; crossingAhead = nil; noBikeAhead = nil; walkingThrough = nil
        footpaths = []; walkZones = []; alarmZones = []; lineHazards = []
        estimateWalks = []; estimateFootpath = nil
        plannedDuration = leg.distance / (5000.0 / 3600)
        checkpoint()
    }

    private func useWalkLine(_ line: [Coord], steps: [StoredStep]) {
        polyline = line.coordinates
        cumulative = Geo.cumulative(polyline)
        self.steps = steps
        resetProgress()
    }

    private func resetProgress() {
        arrivalPending = false
        crossingAhead = nil
        snapped = nil
        course = 0
        distanceToManeuver = 0
        stepIndex = 0; distanceAlong = 0
        restoring = false
        follower = LineFollower()
        lastAttempt = nil
        reverseFixes = 0
        offRoute = false; offRouteStreak = 0; joinedRoute = false
        advanceSteps(to: 0)
    }

    private func checkArrival(at fix: CLLocationCoordinate2D, accuracy: Double, finalApproach: Bool) {
        guard accuracy <= Self.goodAccuracy, let door = walkLeg?.destination.cl ?? polyline.last else { return }
        let metres = Geo.distance(fix, door)
        if arrived {
            if metres > 2 * Self.arriveRadius { arrivalMessage = nil }
            return
        }
        guard finalApproach, metres <= Self.arriveRadius else { arrivalPending = false; return }
        // Confirm on a second good fix, or when stopped before GPS drops out indoors.
        let stopped = latestGPS.map { (0...0.5).contains($0.speed) } ?? false
        guard arrivalPending || stopped else { arrivalPending = true; return }
        arrivalPending = false
        dropPendingPlans()
        let name = walkLeg?.destinationName ?? (routeName.hasPrefix("To ") ? String(routeName.dropFirst(3)) : "")
        var message = name.isEmpty ? "You've arrived" : "You've arrived at \(name)"
        if stage == .riding, let leg = walkLeg { message += "\n\(leg.parkLine)" }
        arrivalMessage = message
        announce(message)
    }

    private func followWalk(_ fix: CLLocationCoordinate2D, accuracy: Double) {
        guard let leg = walkLeg else { return }
        checkArrival(at: fix, accuracy: accuracy, finalApproach: true)
        guard polyline.count >= 2 else { return }
        switch updateProgress(fix, accuracy: accuracy) {
        case .off:
            // No joining grace: the walk starts where the rider locked up.
            offRouteStreak += 1
            if offRouteStreak == (restoring ? 6 : 3), !arrived {
                if !offRoute { warnDeparture() }
                offRoute = true
                replanWalk(from: fix, to: leg.destination)
            }
        case .on:
            if rerouting { dropPendingPlans() }
            offRouteStreak = 0
            offRoute = false
        case .unsure: break
        }
    }

    /// Off the walk: a new walk to the place on walk.bin, never the bike router to the parking.
    private func replanWalk(from fix: CLLocationCoordinate2D, to destination: Coord) {
        guard !rerouting else { return }
        rerouting = true
        let token = planToken
        Task { [weak self] in
            guard let self else { return }
            defer { if token == self.planToken { self.rerouting = false } }
            guard let line = await self.walkReplan(Coord(fix), destination), line.count > 1 else { return }
            let roads = await RoadNetwork.walkGraph()
            guard token == self.planToken else { return }
            self.useWalkLine(line, steps: PCNRouting.steps(from: line, roads: roads))
            self.plannedDuration = self.routeLength / (5000.0 / 3600)
            self.checkpoint()
            self.onWalkLine?(line)
        }
    }

    func start(restored: Bool = false) {
        guard phase != .running else { return }
        recordingSince = Date.now
        let fresh = phase == .idle
        if fresh {
            startedAt = recordingSince
            track = []
            distance = 0
            movingSeconds = 0
            maxSpeed = 0
            isDark = darkNow(at: polyline.first.map { Coord($0) } ?? Self.singapore)
        }
        phase = .running
        latestGPS = nil
        lastFixAt = nil
        let sensitivity = loadProfile().fallSensitivity
        if let startSensors { startSensors(sensitivity) } else {
            if backgroundSession == nil { backgroundSession = CLBackgroundActivitySession() }
            if stage == .riding { fallMonitor.start(sensitivity: sensitivity) { [weak self] in self?.fallDetected() } }
            listen()
        }
        if !restored { checkpoint(fresh: fresh) }
        if store != nil {
            saveTimer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard let self, self.phase == .running else { return }
                    self.checkpoint()
                }
            }
        }
    }

    func pause() {
        guard phase == .running else { return }
        phase = .paused
        clearAutoPause()
        speed = 0
        lastFixAt = nil
        lastRecorded = nil
        offRouteStreak = 0
        noBikeLastFix = nil
        endFall(stopMonitor: true)
        stopRecording()
        checkpoint()
    }

    func resume() { if phase == .paused { start() } }

    // MARK: - Fall takeover

    private func playFallSound(_ style: AlarmSound.Style) {
        stopSpeech()
        startSound(style)
        if style == .help { postHelpNotification() }
    }

    /// The place named on the HELP screen: the closest sight within 300 m, or a generic
    /// connector. The coordinates are always the rider's own raw fix: that's where help goes.
    var helpSpot: (place: String, coordinate: CLLocationCoordinate2D?) {
        guard let rider = location ?? track.last?.cl ?? snapped else { return ("Park connector", nil) }
        let nearest = sights
            .map { ($0, Geo.distance(rider, $0.coordinate)) }
            .filter { $0.1 <= 300 }
            .min { $0.1 < $1.1 }?.0
        return (nearest?.name ?? "Park connector", rider)
    }

    /// The lock screen shows where the rider is, for whoever finds a locked phone.
    private func postHelpNotification() {
        let helpSpot = self.helpSpot
        let content = UNMutableNotificationContent()
        content.title = "HELP · 救命 · TOLONG · உதவி"
        let coords = helpSpot.coordinate.map { String(format: "%.5f, %.5f", $0.latitude, $0.longitude) } ?? "location unavailable"
        content.body = "A cyclist may have fallen near \(helpSpot.place) (\(coords)). Call 995. Don't move them."
        content.interruptionLevel = .active
        notifyHelp(UNNotificationRequest(identifier: "help", content: content, trigger: nil))
    }

    /// Only a running ride with no takeover already showing can confirm a fall.
    func fallDetected() {
        guard phase == .running, fallPhase == .none else { return }
        let deadline = now().addingTimeInterval(Self.askSeconds)
        fallPhase = .asking(deadline: deadline)
        checkpoint()
        countdown(until: deadline)
    }

    private func countdown(until deadline: Date) {
        let remaining = deadline.timeIntervalSince(now())
        guard remaining > 0 else { ringNow(); return }
        playFallSound(.rising)
        // The recorder owns the deadline; the view's tick is only a backup.
        fallTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining + 0.1))
            guard !Task.isCancelled else { return }
            self?.tickFall()
        }
    }

    /// Driven once a second by the nav view: the countdown ends in HELP.
    func tickFall() {
        guard case .asking(let deadline) = fallPhase, now() >= deadline else { return }
        ringNow()
    }

    func imOK() { endFall(stopMonitor: false) }

    func ringNow() {
        guard case .asking = fallPhase else { return }
        fallPhase = .ringing(since: now())
        checkpoint()
        playFallSound(.help)
    }

    func ringHelp(for saved: RideStore.Saved) {
        location = saved.track.last?.cl
        sights = saved.sights
        fallPhase = saved.fallPhase
        playFallSound(.help)
    }

    func stopHelp() { endFall(stopMonitor: false) }

    private func endFall(stopMonitor: Bool) {
        let wasActive = fallPhase != .none
        fallTimer?.cancel(); fallTimer = nil
        fallPhase = .none
        if wasActive {
            if !stopMonitor { checkpoint() }
            stopSound()
        }
        if stopMonitor { fallMonitor.stop() }
    }

    private func stopRecording() {
        task?.cancel(); task = nil
        saveTimer?.cancel(); saveTimer = nil
        backgroundSession?.invalidate(); backgroundSession = nil
    }

    /// Started and ended on the spot: nothing worth keeping in the stats.
    var wentNowhere: Bool { distance < 10 }

    /// Stops the stream and returns the ride, ready to be inserted.
    func finish(endedAt: Date = .now) -> Ride {
        stopRecording()
        phase = .finished
        dropPendingPlans()
        crossingAhead = nil
        clearAutoPause()
        endFall(stopMonitor: true)
        stopSpeech()

        let ride = Ride(startedAt: startedAt, routeName: routeName, source: .app)
        ride.endedAt = endedAt
        ride.distanceMeters = distance
        ride.movingSeconds = movingSeconds
        ride.maxSpeed = maxSpeed
        let climb = Geo.climb(Geo.smooth(track.map(\.alt)), threshold: 4)
        ride.ascentMeters = climb.up
        ride.descentMeters = climb.down
        ride.trackData = Blob.encode(track)
        // Real stops at picks teach Kit too, unless the rider already said Stop/Skip to that kind.
        var profile = loadProfile()
        for s in KitLearning.detectedStops(track: track, picks: sights) where kitDecided.insert(s.category).inserted {
            KitLearning.record(s.category, stopped: true, in: &profile)
        }
        saveProfile(profile)
        kitSummary = KitLearning.summary(before: kitBefore, after: profile)
        checkpoint(endedAt: endedAt)
        return ride
    }

    /// "Stop here" / "Skip" on a pick: nudge that category, once per kind of place per
    /// ride (the first answer counts), and close the card.
    func kitVerdict(_ sight: Sight, stopped: Bool) {
        passingSight = nil
        guard kitDecided.insert(sight.category).inserted else { return }
        var profile = loadProfile()
        KitLearning.record(sight.category, stopped: stopped, in: &profile)
        saveProfile(profile)
    }

    func reset() {
        stopRecording()
        routeID = nil
        lastFixAt = nil
        dropPendingPlans()
        phase = .idle
        clearAutoPause()
        latestGPS = nil
        endFall(stopMonitor: true)
        track = []; distance = 0; movingSeconds = 0; speed = 0; maxSpeed = 0
        location = nil
        authorizationDenied = false
        polyline = []; cumulative = []; steps = []; pinsAhead = []
        acceptedCrossings = []; lit = false
        setRideEstimate(0, bike: .regular)
        resetProgress()
        sights = []; passedSights.removeAll(); passingSight = nil
        rerouteFailure = nil; rerouteBlockedReason = nil; kitNote = nil
        noBikeAhead = nil; silencedNoBike = []; walkingThrough = nil; entranceAlarmed = []; noBikeLastFix = nil
        nearHazard = nil; warnedHazards.removeAll()
        obstacleAlarm = nil; crossingAhead = nil; silencedAlarms = []; warnedAlarms = []; shownAlarms = []; alarmZones = []; lineHazards = []; alarmPass = [:]
        // A ride cannot inherit the previous ride's pace or distance.
        rollingSpeed = 0; lastRecorded = nil; offRouteStreak = 0
        stage = .riding; walkLeg = nil; arrivalMessage = nil; parkAnnounced = false
    }

    static let singapore = Coord(lat: 1.3521, lon: 103.8198)

    private func darkNow(at c: Coord) -> Bool {
        let t = now()
        guard let set = Sun.sunset(on: t, at: c), let rise = Sun.sunrise(on: t, at: c) else { return false }
        return t >= set || t < rise
    }

    /// Light to dark nudges once per ride; a ride that started after dark never does (the brief said so).
    func checkDark(at c: Coord) {
        let dark = darkNow(at: c)
        if dark, !isDark, !sunsetNudged { sunsetNudged = true; onSunset?() }
        isDark = dark
    }

    static func selfCheckSunset() {
        let r = RideRecorder()
        var t = Closures.sg.date(bySettingHour: 18, minute: 30, second: 0, of: Closures.day("2026-11-30")!)!
        r.now = { t }; r.startSensors = { _ in }
        var nudges = 0
        r.onSunset = { nudges += 1 }
        r.start()
        r.checkDark(at: singapore)
        assert(!r.isDark && nudges == 0, "18:30 is daylight")
        t += 3600; r.checkDark(at: singapore)
        assert(r.isDark && nudges == 1, "19:30: sunset nudge")
        r.pause(); r.resume(); t += 60; r.checkDark(at: singapore)
        assert(nudges == 1, "pause and resume never nudge again")
        let late = RideRecorder(); late.now = { t }; late.startSensors = { _ in }
        late.onSunset = { nudges += 1 }
        late.start(); late.checkDark(at: singapore)
        assert(late.isDark && nudges == 1, "a ride starting after dark gets no sunset nudge")
    }

    // MARK: - Location stream

    func gpsStatus(at date: Date) -> String {
        if authorizationDenied { return "GPS unavailable" }
        guard let fix = latestGPS else { return "Waiting for GPS" }
        guard Self.goodFix(fix, at: date) else { return "Weak GPS" }
        return "GPS ±\(Int(fix.horizontalAccuracy.rounded())) m"
    }

    private static func goodFix(_ fix: CLLocation, at date: Date) -> Bool {
        CLLocationCoordinate2DIsValid(fix.coordinate)
            && (0...goodAccuracy).contains(fix.horizontalAccuracy)
            && date.timeIntervalSince(fix.timestamp) <= gpsTimeout
    }

    private func clearAutoPause() {
        motionSince = nil
        autoPaused = false
    }

    // Keep the ride running so GPS, guidance and the fall monitor stay live.
    // Require continuous evidence in m/s, with a dead band for slow starts.
    private func updateAutoPause(_ fix: CLLocation) {
        guard Self.goodFix(fix, at: .now), fix.speed.isFinite, fix.speed >= 0,
              autoPaused ? fix.speed >= 1.0 : fix.speed <= 0.5 else {
            motionSince = nil
            return
        }
        guard let motionSince else {
            self.motionSince = fix.timestamp
            return
        }
        if fix.timestamp.timeIntervalSince(motionSince) >= (autoPaused ? 2 : 5) {
            autoPaused.toggle()
            self.motionSince = nil
        }
    }

    private func listen() {
        guard task == nil else { return }
        task = Task { [weak self] in
            defer {
                // A cancelled listener may finish after a new ride has started.
                if !Task.isCancelled { self?.task = nil }
            }
            do {
                // .fitness tunes Core Location for a human moving under their own
                // power, and liveUpdates handles the permission prompt itself.
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    guard !Task.isCancelled, let self else { return }
                    self.authorizationDenied = update.authorizationDenied || update.authorizationDeniedGlobally
                    guard !self.authorizationDenied, let loc = update.location else { continue }
                    self.consume(loc)
                }
            } catch {
                // A later resume can restart the stream.
            }
        }
    }

    private func consume(_ loc: CLLocation, autoPauseEnabled: Bool? = nil) {
        // Cached fixes can predate start/resume. Reject them before moving the map or clocks.
        let now = loc.timestamp
        guard phase == .running, now >= recordingSince else { return }
        if let latestGPS {
            guard now > latestGPS.timestamp else { return }
            if now.timeIntervalSince(latestGPS.timestamp) > Self.gpsTimeout { motionSince = nil }
        }
        latestGPS = loc
        if autoPauseEnabled ?? UserDefaults.standard.bool(forKey: AppSettings.autoPause) {
            if stage == .riding { updateAutoPause(loc) }
        } else if autoPaused || motionSince != nil {
            clearAutoPause()
        }
        guard CLLocationCoordinate2DIsValid(loc.coordinate),
              loc.horizontalAccuracy >= 0, loc.horizontalAccuracy < 50 else { return }
        location = loc.coordinate
        let dt = lastFixAt.map { now.timeIntervalSince($0) } ?? 0
        lastFixAt = autoPaused ? nil : now

        let raw = loc.speed.isFinite ? max(0, loc.speed) : 0
        if stage == .walking {   // walking isn't riding: no distance, max speed, moving time or track
            speed = raw
            if raw > 0.5 { rollingSpeed = rollingSpeed == 0 ? raw : rollingSpeed * 0.8 + raw * 0.2 }
            followWalk(loc.coordinate, accuracy: loc.horizontalAccuracy)
            return
        }
        checkDark(at: Coord(loc.coordinate))
        checkWalk(at: loc.coordinate, accuracy: loc.horizontalAccuracy)
        if autoPaused {
            speed = 0
            lastRecorded = nil
            follow(loc.coordinate, accuracy: loc.horizontalAccuracy)
            return
        }
        speed = raw
        maxSpeed = max(maxSpeed, raw)
        // Exponential average, so the ETA does not lurch at every traffic light.
        if raw > 0.5, walkingThrough == nil {
            rollingSpeed = rollingSpeed == 0 ? raw : rollingSpeed * 0.8 + raw * 0.2
        }

        if let prev = lastRecorded {
            let step = loc.distance(from: prev)
            // Stationary GPS jitter, not travel.
            if step > 2 { distance += step; lastRecorded = loc }
        } else {
            lastRecorded = loc
        }

        // Pushing a bike over a walk-your-bike bridge isn't riding either.
        if raw > 0.5, dt > 0, dt < 30, walkingThrough == nil { movingSeconds += dt }

        track.append(TrackPoint(lat: loc.coordinate.latitude,
                                lon: loc.coordinate.longitude,
                                alt: loc.altitude.isFinite ? loc.altitude : (track.last?.alt ?? 0),
                                t: now.timeIntervalSince(startedAt),
                                speed: raw))

        follow(loc.coordinate, accuracy: loc.horizontalAccuracy, heading: loc.course)
    }

    // MARK: - The navigation loop

    /// Keep showing the raw position off route, without passing distant turns or sights.
    private func updateProgress(_ fix: CLLocationCoordinate2D, accuracy: Double) -> LineFollower.Match {
        // Wait for an accurate fix before choosing a leg. Allow extra misses while GPS warms up.
        // After 15 s take what there is, or weak GPS would freeze the guidance.
        let waited = latestGPS.map { $0.timestamp.timeIntervalSince(recordingSince) } ?? 0
        if restoring && accuracy > Self.goodAccuracy && waited < 15 { return .unsure }
        let heading = latestGPS.flatMap { $0.speed > 2 && (0..<360).contains($0.course) ? $0.course : nil }
        let match = follower.match(fix, accuracy: accuracy, along: distanceAlong, line: polyline, cumulative: cumulative,
                                   restoring: restoring, course: heading, waited: waited)
        guard case .on(let s) = match else { snapped = fix; return match }
        if restoring {
            LineFollower.dropPassedPins(&pinsAhead, from: distanceAlong, to: s.along, line: polyline, cumulative: cumulative)
            restoring = false
        }
        distanceAlong = s.along
        snapped = s.coordinate
        course = s.course
        advanceSteps(to: s.along)
        return match
    }

    private func follow(_ fix: CLLocationCoordinate2D, accuracy: Double = 5, heading: Double = -1) {
        guard polyline.count >= 2 else { return }
        let match = updateProgress(fix, accuracy: accuracy)
        // Compare GPS course with the follower's chosen leg, including after a turnaround.
        if case .on(let s) = match, speed > 2, (0..<360).contains(heading), Self.angle(heading, s.course) > 120 {
            reverseFixes += 1
        } else {
            reverseFixes = 0
        }
        // Tick off the next pin once ridden past (the finish always stays).
        if !restoring, pinsAhead.count > 1, Geo.distance(fix, pinsAhead[0].cl) < Self.pinPassed { pinsAhead.removeFirst() }
        if case .on(let s) = match { checkSights(at: s.along) }
        checkHazards(at: fix)

        // One bad fix should never trigger a reroute; a run of them should —
        // but only once the rider has actually joined the line. At the start
        // they sit a few metres off it, and that is not a wrong turn.
        var matched = false
        var shouldReroute = false
        switch match {
        case .unsure: break   // on another part of the line: a few more fixes decide
        case .off:
            if joinedRoute, !arrived {
                offRouteStreak += 1
                if offRouteStreak >= (restoring ? 6 : 3), !rerouting, lastAttempt.map({ Geo.distance($0, fix) >= 100 }) ?? true {
                    shouldReroute = true
                }
            }
        case .on:
            if automaticPlan { dropPendingPlans() }
            matched = true
            joinedRoute = true
            lastAttempt = nil
            offRouteStreak = 0
            if offRoute { offRoute = false }
            if rerouteBlockedReason != nil { rerouteBlockedReason = nil }
        }
        checkNoBike(at: fix, match: match, accuracy: accuracy)
        checkAlarms(at: fix, speed: speed, matched: matched)
        if shouldReroute { markOffRoute(from: fix) }
        if atParking, !parkAnnounced, let leg = walkLeg {
            parkAnnounced = true
            announce("\(leg.parkLine). \(leg.walkLine)")
        }
        // A loop can pass the door early. On short rides GPS error alone can pass halfway.
        checkArrival(at: fix, accuracy: accuracy, finalApproach: matched && !needsWalk
                     && remainingDistance <= Self.arriveRadius && distanceAlong > max(routeLength / 2, accuracy))
    }

    /// The banner always shows the turn the rider is riding towards, so the
    /// current step is whichever maneuver they have not reached yet. Deriving it
    /// from the distance rather than latching an index means a fix that arrives
    /// late, or a rider who doubles back, self-corrects instead of sticking.
    private func advanceSteps(to along: Double) {
        guard !steps.isEmpty else { return }
        stepIndex = steps.upcomingIndex(at: along)
        guard let step = currentStep else { return }
        distanceToManeuver = max(0, step.maneuverOffset - along)
    }


    /// Surface a sight as the rider reaches its closest approach — once each,
    /// within a 200 m window past it so one already well behind at the start
    /// doesn't pop, and never stacking a second over one still on screen.
    private func checkSights(at along: Double) {
        guard passingSight == nil else { return }
        for sight in sights where !passedSights.contains(sight.id)
            && along >= sight.offsetAlong && along <= sight.offsetAlong + 200 {
            passedSights.insert(sight.id)
            passingSight = sight
            return
        }
    }

    /// The expressway alarm (Figma v3 · 12). The planned line is no-bike-free by construction,
    /// so an entrance within `onLineMetres` of it is one the route passes legally (a slip road
    /// joining the road being ridden) and never alarms; nor does one the route clearly turns away
    /// from first, until the rider misses that turn. Otherwise it alarms within `entranceRadius`,
    /// closing, and heading into it: the entrance lies within `crossTrackMetres` of the rider's
    /// course line ahead. Riding past one to the side is normal. Once per approach,
    /// never for a silenced entrance. A showing alarm stays until a button, until the rider has
    /// really moved away (`awayMetres` beyond the closest point; GPS jitter while stopped isn't
    /// that), or until out of range.
    static let onLineMetres = 25.0, crossTrackMetres = 10.0, awayMetres = 15.0
    func checkNoBike(at fix: CLLocationCoordinate2D, match: LineFollower.Match = .off, accuracy: Double = 5) {
        let degLat = Self.entranceRearm / 111_195
        // Heading and closing distance must cover the same movement, even at walking speed.
        let previous = noBikeLastFix
        let moved = previous.map { Geo.distance($0, fix) } ?? 0
        let heading = moved > 2 ? previous.map { Geo.bearing(from: $0, to: fix) } : nil
        if moved > 2 || noBikeLastFix == nil { noBikeLastFix = fix }
        var seen: Set<String> = []
        for e in noBikeEntrances where abs(e.lat - fix.latitude) <= degLat && abs(e.lon - fix.longitude) <= degLat * 1.01 {
            let d = Geo.distance(fix, e.coordinate)
            guard d <= Self.entranceRearm else { continue }
            seen.insert(e.key)
            if noBikeAhead?.entrance.key == e.key {
                noBikeClosest = min(noBikeClosest, d)
                if d > noBikeClosest + Self.awayMetres { noBikeAhead = nil } else { noBikeAhead?.distance = d }
                continue
            }
            guard d <= Self.entranceRadius, let previous, let heading,
                  !silencedNoBike.contains(e.key), !entranceAlarmed.contains(e.key), noBikeAhead == nil else { continue }
            let prev = Geo.distance(previous, e.coordinate)
            guard prev <= Self.entranceRearm, d < prev - 1 else { continue }
            let off = Self.angle(heading, Geo.bearing(from: fix, to: e.coordinate)) * .pi / 180
            guard off < .pi / 2, d * sin(off) <= Self.crossTrackMetres else { continue }
            if let s = Geo.snap(e.coordinate, to: polyline, cumulative: cumulative) {
                if s.lateral <= Self.onLineMetres { continue }
                // A fix within GPS error of the corner doesn't show a missed turn yet.
                if s.t == 0 || s.t == 1, s.along > 0, let end = cumulative.last, s.along < end,
                   Geo.distance(fix, s.coordinate) <= min(accuracy, 5) + 0.01 { continue }
            }
            // Only trust a close match on the approach. The follower can still snap a rider
            // who missed the turn back to the corner, so compare the raw distance too.
            if case .on(let s) = match, accuracy <= Self.crossTrackMetres, s.lateral <= 5,
               Self.angle(heading, s.course) <= 25, let end = cumulative.last, end >= s.along + d {
                let passes = Geo.passes(e.coordinate, of: polyline, cumulative: cumulative,
                                        in: s.along...(s.along + d), lateral: d + 5)
                if passes.count == 1, let turn = passes.first, turn.along >= s.along,
                   turn.lateral > Self.onLineMetres, Geo.distance(turn.coordinate, e.coordinate) <= d,
                   let beyond = Geo.point(at: s.along + d, on: polyline, cumulative: cumulative),
                   Geo.distance(beyond, e.coordinate) > turn.lateral + 5 { continue }
            }
            entranceAlarmed.insert(e.key)
            noBikeAhead = (e, d)
            if fallPhase == .none { hazardSound(false) }
            noBikeClosest = d
            announce(e.kind == "expressway" ? "Stop. Expressway ahead. Bikes are not allowed." : "Stop. No bikes ahead.")
        }
        // Out of range: forget it, so the next approach alarms again.
        entranceAlarmed.formIntersection(seen)
        if let a = noBikeAhead, !seen.contains(a.entrance.key) { noBikeAhead = nil }
    }

    nonisolated static func angle(_ a: Double, _ b: Double) -> Double { let d = abs(a - b).truncatingRemainder(dividingBy: 360); return min(d, 360 - d) }

    func dismissNoBike() { noBikeAhead = nil }
    /// "It's not there": silence this entrance for the rest of the ride.
    func silenceNoBike() {
        if let a = noBikeAhead { silencedNoBike.insert(a.entrance.key) }
        noBikeAhead = nil
    }
    /// Off route with no new route on its way: offer "Reroute from here" instead of waiting for the next 100 m.
    var canReroute: Bool { offRoute && !rerouting && stage == .riding && phase == .running && !arrived }
    /// "Take the way round" and "Reroute from here": reroute from here now (a new no-bike crossing is refused).
    func rerouteNow() {
        guard stage == .riding else { return }
        noBikeAhead = nil
        guard let fix = location else { rerouteFailure = "No GPS fix yet, so I can't find a way round."; return }
        guard !rerouting else { return }   // one is already on its way; the banner says "Recalculating"
        rerouteFailure = nil; rerouteBlockedReason = nil   // an old refusal would hide that
        offRoute = false
        markOffRoute(from: fix, manual: true)
    }

    /// Enter at the circle’s edge and leave beyond the exit margin.
    /// A weak fix must also clear the zone by more than its accuracy.
    func checkWalk(at fix: CLLocationCoordinate2D, accuracy: Double = 5) {
        func outside(_ z: (circle: NoGoCircle, name: String)) -> Double { Geo.distance(fix, z.circle.coord.cl) - z.circle.radiusMeters }
        // A zone is many circles (Henderson Waves 6, Changi Boardwalk 84): stay in it while near any of them.
        let margin = accuracy > Self.goodAccuracy ? accuracy : Self.walkExit
        if let name = walkingThrough, walkZones.contains(where: { $0.name == name && outside($0) <= margin }) { return }
        let now = walkZones.first { outside($0) <= Self.walkEnter }?.name
        if now != walkingThrough {
            walkingThrough = now
            if now == nil { onWalkExit?() }
        }
    }

    /// Warn this far from a marked hazard; re-arm it once the rider is beyond `hazardRearm`.
    /// ponytail: straight-line distance, so a hazard on a parallel path also warns. Measure
    /// along the line if that's noisy on real rides.
    static let hazardWarn: Double = 150
    static let hazardRearm: Double = 250

    /// Distance to every marked hazard, from the raw fix, so it works on or off the route
    /// and after any reroute. Announces each one once per approach.
    func checkHazards(at fix: CLLocationCoordinate2D) {
        let near = hazards.map { (h: $0, d: Geo.distance(fix, $0.coordinate)) }
        for x in near where x.d > Self.hazardRearm { warnedHazards.remove(Self.key(x.h)) }
        guard let x = near.filter({ $0.d <= Self.hazardWarn }).min(by: { $0.d < $1.d }) else { nearHazard = nil; return }
        nearHazard = HazardAlert(kind: x.h.kind, distance: x.d, note: x.h.note)
        warnedHazards.insert(Self.key(x.h))
    }

    /// First sound + haptic this far out; the takeover comes within 12 s of riding, never under 100 m.
    static let warnDistance = 250.0
    static let alarmRearm = 300.0
    nonisolated static func takeoverDistance(speed: Double) -> Double { max(100, speed * 12) }

    /// Active closures and walk stretches whose circles the line passes through.
    nonisolated static func alarmZones(_ closures: [Closure], polyline: [CLLocationCoordinate2D],
                                       cumulative: [Double], on date: Date) -> [AlarmZone] {
        guard polyline.count >= 2 else { return [] }
        return closures.filter { $0.isActive(on: date) }.compactMap { c in
            let touching = c.noGoCircles.filter {
                (Geo.snap($0.coord.cl, to: polyline, cumulative: cumulative)?.lateral ?? .infinity) <= $0.radiusMeters
            }
            return touching.isEmpty ? nil
                : AlarmZone(key: "zone:\(c.id)", walk: c.kind == .noCycling, name: c.name, note: c.note, circles: touching)
        }
    }

    private func refreshWalkZones() {
        walkZones = (Closures.bundled() + footpaths).filter { $0.kind == .noCycling && $0.isActive(on: Closures.now) }
            .flatMap { c in c.noGoCircles.map { ($0, c.name) } }
    }

    private func refreshAlarmZones() {
        alarmZones = Self.alarmZones(Closures.bundled() + Closures.marked + footpaths, polyline: polyline, cumulative: cumulative, on: Closures.now)
        lineHazards = Hazards.along(polyline, cumulative: cumulative)
        alarmPass = [:]
    }

    /// Hazards, closures and walk stretches: warn once at `warnDistance`, take over once per
    /// approach inside `takeoverDistance`, nearest first, one at a time. A showing alarm follows
    /// the distance and clears itself once the rider is `awayMetres` past its closest point.
    func checkAlarms(at fix: CLLocationCoordinate2D, speed: Double, matched: Bool = true) {
        /// How far to the next of these passes, along the line: straight across, the way back can be
        /// 5 m off and still kilometres of riding away. nil when they're all behind the rider.
        func ahead(_ key: String, _ passes: [Double], to place: CLLocationCoordinate2D) -> Double? {
            let current = alarmPass[key]
            guard let next = passes.first(where: { $0 >= distanceAlong - Self.awayMetres && !($0 < current ?? 0 && $0 < distanceAlong) }) else { return nil }
            if let current, next > current + 1 { warnedAlarms.remove(key); shownAlarms.remove(key) }
            alarmPass[key] = next
            let straight = Geo.distance(fix, place)
            return onRidingLine ? max(straight, next - distanceAlong) : straight
        }
        var candidates = hazards.compactMap { h -> KitAlarm? in
            let passes = Hazards.merged(Geo.passes(h.coordinate, of: polyline, cumulative: cumulative, lateral: Self.hazardOnLine)).map(\.along)
            guard let d = polyline.count < 2 ? Geo.distance(fix, h.coordinate) : ahead(Self.key(h), passes, to: h.coordinate) else { return nil }
            return KitAlarm(key: Self.key(h), kind: .hazard(h.kind), title: h.kind.rawValue,
                            detail: h.note.isEmpty ? "Marked on this way. Slow down." : h.note,
                            distance: d, coordinate: Coord(h.coordinate))
        }
        for z in alarmZones {
            let edge = z.circles.map { (c: $0, d: max(0, Geo.distance(fix, $0.coord.cl) - $0.radiusMeters)) }.min { $0.d < $1.d }!
            candidates.append(KitAlarm(key: z.key, kind: z.walk ? .walk : .closure,
                                       title: z.walk ? "Walk your bike: \(z.name)" : "\(z.name) is closed",
                                       detail: z.walk ? "No cycling on this stretch." : (z.note.isEmpty ? "Closed ahead." : z.note),
                                       distance: edge.d, coordinate: edge.c.coord, radius: edge.c.radiusMeters))
        }
        var seen: Set<String> = []
        for x in lineHazards where x.along >= distanceAlong - Self.awayMetres && seen.insert(x.hazard.key).inserted {
            guard matched || x.hazard.mustWalk else { continue }
            guard let d = ahead(x.hazard.key, lineHazards.filter { $0.hazard.key == x.hazard.key }.map(\.along), to: x.at.cl) else { continue }
            // Stairs take over like a dismount; ramps, lifts and zones only warn, like a crossing.
            let dismount = x.hazard.mustWalk
            candidates.append(KitAlarm(key: x.hazard.key, kind: dismount ? .dismount : .crossing, title: x.hazard.title,
                                       detail: x.hazard.rideDetail,
                                       distance: d, coordinate: x.at, radius: dismount ? Self.dismountRadius : 0))
        }
        for c in candidates where c.distance > Self.alarmRearm { warnedAlarms.remove(c.key); shownAlarms.remove(c.key) }
        // Measured along the line, so the way back past a crossing doesn't count as near it. Off the line there's nothing to measure.
        crossingAhead = !matched ? nil : lineHazards.first {
            !$0.hazard.mustWalk && !silencedAlarms.contains($0.hazard.key)
                && $0.along >= distanceAlong - Self.awayMetres && $0.along - distanceAlong <= Self.warnDistance
        }.map { KitAlarm(key: $0.hazard.key, kind: .crossing, title: $0.hazard.title, detail: $0.hazard.rideDetail,
                         distance: max(0, $0.along - distanceAlong), coordinate: $0.at) }

        if let showing = obstacleAlarm {
            guard let now = candidates.first(where: { $0.key == showing.key }) else { obstacleAlarm = nil; return }
            alarmClosest = min(alarmClosest, now.distance)
            if now.distance > alarmClosest + Self.awayMetres { obstacleAlarm = nil } else { obstacleAlarm?.distance = now.distance; return }
        }
        let live = candidates.filter { !silencedAlarms.contains($0.key) }
        var warned = false
        for c in live where c.distance <= Self.warnDistance && warnedAlarms.insert(c.key).inserted {
            warned = true
            onAlarmWarn?(c)
            if c.kind == .crossing, fallPhase == .none { announce("\(c.title).") }   // warn-only: the voice says what the tap was
        }
        let reach = Self.takeoverDistance(speed: speed)
        // A busy crossing never takes over: a town centre would flood the screen.
        guard let next = live.filter({ $0.distance <= reach && $0.kind != .crossing && !shownAlarms.contains($0.key) }).min(by: { $0.distance < $1.distance })
        else {
            if warned, fallPhase == .none, noBikeAhead == nil { hazardSound(true) }
            return
        }
        if fallPhase == .none, noBikeAhead == nil { hazardSound(false) }
        shownAlarms.insert(next.key)
        obstacleAlarm = next
        alarmClosest = next.distance
        if fallPhase == .none { announce("\(next.title), \(max(10, Int((next.distance / 10).rounded()) * 10)) metres.") }
    }

    func dismissAlarm() { if noBikeAhead != nil { dismissNoBike() } else { obstacleAlarm = nil } }

    /// "It's not there": silent for the rest of the ride; a hazard also counts a false alarm.
    func silenceAlarm() {
        if noBikeAhead != nil { silenceNoBike(); return }
        guard let a = obstacleAlarm else { return }
        silencedAlarms.insert(a.key)
        hazards.first { Self.key($0) == a.key }?.falseAlarms += 1
        obstacleAlarm = nil
    }

    /// The filled button: route round it (or, on a walk stretch, walk it).
    func alarmPrimary() {
        guard let a = alarm else { return }
        switch a.kind {
        case .hazard: obstacleAlarm = nil; rerouteAround(closed: a.coordinate.cl)
        case .closure: obstacleAlarm = nil; rerouteNow()
        case .noBikes: rerouteNow()   // clears only the no-bike alarm; a hazard under it still shows
        case .walk, .dismount, .crossing: dismissAlarm()
        }
    }

    /// The second button: carry on, or find a way round the walk stretch. ("Show me on the map"
    /// for a no-bike entrance moves the camera, so the view handles it.)
    func alarmSecondary() {
        guard let a = alarm else { return }
        guard a.kind == .walk || a.kind == .dismount else { dismissAlarm(); return }
        obstacleAlarm = nil
        // Every circle of the stretch (Henderson Waves is 6, Changi Boardwalk 84), with room to spare.
        let circles = alarmZones.first { $0.key == a.key }?.circles ?? [NoGoCircle(coord: a.coordinate, radiusMeters: a.radius)]
        reroute(avoiding: circles.map { NoGoCircle(coord: $0.coord, radiusMeters: $0.radiusMeters + 20) })
    }

    private static func key(_ h: Obstacle) -> String { "\(h.latitude),\(h.longitude),\(h.reportedAt.timeIntervalSince1970)" }

    private func warnDeparture() {
        guard fallPhase == .none, alarm == nil else { return }
        departureSound()
    }

    /// Every bike reroute plans here, with the ride's own settings. nil when there's no way.
    private func planBike(through pins: [Coord], avoiding nogo: [NoGoCircle] = []) async -> (plan: RoutePlan, sharedCrossings: Bool)? {
        let plan = if let bikeReplan { await bikeReplan(pins, nogo, lit) } else {
            try? await Routing.plan(through: pins, mode: mode, closures: nogo, context: today, scenic: scenic, bike: plannedBike, level: riderLevel, lit: lit)
        }
        guard let plan, !plan.polyline.isEmpty else { return nil }
        guard !plan.noBikeCrossings.isEmpty else { return (plan, true) }
        // Always compare with the ride the rider accepted, never the last detour.
        let shared = await Task.detached { [acceptedCrossings] in
            NoBike.sharedCrossings(plan.noBikeCrossings, accepted: acceptedCrossings)
        }.value
        return (plan, shared)
    }

    /// `manual`: the rider asked for a way round, so a failed plan must say so (automatic ones stay quiet).
    private func markOffRoute(from fix: CLLocationCoordinate2D, manual: Bool = false) {
        if !manual && !offRoute { warnDeparture() }
        offRoute = true
        guard !pinsAhead.isEmpty, !rerouting else { return }
        rerouting = true
        automaticPlan = !manual
        lastAttempt = fix
        let ahead = pinsAhead, token = planToken
        Task { [weak self] in
            guard let self else { return }
            // Routing.plan always avoids every "Path closed" the rider has marked.
            let found = await self.planBike(through: [Coord(fix)] + ahead)
            guard token == self.planToken else { return }
            self.rerouting = false
            self.automaticPlan = false
            guard let (plan, shared) = found else {
                if manual { self.rerouteFailed("Couldn't find a way round from here. Keep to your route and go carefully.") }
                return
            }
            // Off route, snapped is the latest raw fix. Retry from there on the next fix.
            if !manual, let here = self.snapped, let start = plan.polyline.first,
               Geo.distance(here, start.cl) > LineFollower.tolerance {
                self.lastAttempt = nil
                return
            }
            _ = self.applyReroute(plan, sharedCrossings: shared)
        }
    }

    /// Reroute around a coordinate the rider just marked closed, from
    /// whichever start is best trusted right now — the snapped position, then
    /// the raw fix, then the route's own start if neither has arrived yet —
    /// through the pins still ahead. Keeps the current route on failure.
    /// The new mark is passed explicitly: the store's copy may not have reached
    /// `Closures.marked` yet. Every earlier mark is avoided by `Routing.plan` itself.
    func rerouteAround(closed coordinate: CLLocationCoordinate2D, radius: Double = Closures.markedRadius) {
        reroute(avoiding: [NoGoCircle(coord: Coord(coordinate), radiusMeters: radius)])
    }

    /// Re-plan from here through the pins still ahead, keeping clear of `nogo`; through `via`
    /// first when given (it becomes the next pin only once a route there is found).
    func reroute(avoiding nogo: [NoGoCircle], via: Coord? = nil, failure: String = "Couldn't find a way around that closure") {
        guard stage == .riding, !pinsAhead.isEmpty, let start = snapped ?? location ?? polyline.first else { return }
        guard !rerouting else { rerouteFailed("Already finding a new route. Try again in a moment."); return }
        rerouteFailure = nil
        rerouting = true
        let ahead = (via.map { [$0] } ?? []) + pinsAhead, token = planToken
        Task { [weak self] in
            guard let self else { return }
            let found = await self.planBike(through: [Coord(start)] + ahead, avoiding: nogo)
            guard token == self.planToken else { return }
            self.rerouting = false
            guard let (plan, shared) = found else {
                self.rerouteFailed(failure + ".")
                return
            }
            // On route, so a refused reroute isn't "turn back": say there's no safe way round.
            if !self.applyReroute(plan, sharedCrossings: shared, via: via) {
                self.rerouteBlockedReason = nil
                self.rerouteFailed(failure + " without an expressway or a no-bike way.")
            }
        }
    }

    /// "Nearest water" / "Nearest toilet" goes this far at most (bundled places, straight line).
    static let nearestRadius = 3000.0

    /// The closest bundled place of `category` within `nearestRadius` of `here`.
    nonisolated static func nearest(_ category: String, to here: CLLocationCoordinate2D, in places: [Sight]) -> Sight? {
        places.lazy.filter { $0.category == category }
            .map { ($0, Geo.distance(here, $0.coordinate)) }
            .filter { $0.1 <= nearestRadius }
            .min { $0.1 < $1.1 }?.0
    }

    /// Mid-ride: add the nearest water point or toilet as the next stop and re-plan through it.
    func rideToNearest(_ category: String, called what: String) {
        guard stage == .riding else { return }
        guard let here = location ?? snapped else { rerouteFailed("No GPS fix yet, so I can't find the nearest \(what)."); return }
        guard let place = Self.nearest(category, to: here, in: Discovery.places) else {
            rerouteFailed("No \(what) I know of within \(Int(Self.nearestRadius / 1000)) km."); return
        }
        let answer = "Nearest \(what): \(place.name), \(Int((Geo.distance(here, place.coordinate) / 10).rounded()) * 10) metres."
        kitNote = answer
        announce(answer)
        reroute(avoiding: [], via: Coord(place.coordinate), failure: "Couldn't find a way to \(place.name)")
    }

    func dismissRerouteFailure() { rerouteFailure = nil }
    /// Kit's answer has been read; let the banner go back to the route.
    func dismissKitNote() { kitNote = nil }
    private func rerouteFailed(_ why: String) { rerouteFailure = why; announce(why) }

    /// Swap in a freshly planned route, resetting the navigation state that
    /// tracked the old line. Shared by every reroute path so they never drift
    /// on which fields get reset.
    @discardableResult
    private func applyReroute(_ plan: RoutePlan, sharedCrossings: Bool = false, via: Coord? = nil) -> Bool {
        guard !plan.reversesOneWay, plan.noBikeCrossings.isEmpty || sharedCrossings else {
            rerouteBlockedReason = "Turn back to your route when it’s safe."
            return false
        }
        rerouteBlockedReason = nil
        if let via { pinsAhead.insert(via, at: 0) }
        polyline = plan.polyline.coordinates
        cumulative = Geo.cumulative(polyline)
        steps = plan.steps
        setRideEstimate(plan.expected, bike: plan.bike, walks: plan.walkSegments, footpath: plan.footpathMeters)
        resetProgress()
        // Re-measure the sights along the new line; ones it no longer passes drop out.
        // 150 m: these were already chosen when planning (routes saved before the 100 m rule used 150 m).
        // Places already passed stay passed (same IDs), so they don't pop up again.
        sights = Discovery.sightsAlong(sights, polyline: polyline, cumulative: cumulative, small: 150)
        passingSight = nil
        refreshWalkZones()
        refreshAlarmZones()
        checkpoint()
        onReroute?(plan)
        return true
    }

    nonisolated(unsafe) static var speechOff = false   // the launch self-checks stay quiet

    /// Ride alerts and answers are opt-in. Turn directions stay on screen.
    private func announce(_ text: String) {
        guard fallPhase == .none, !text.isEmpty else { return }
        say(text)
    }

    #if DEBUG

    /// Expressway alarm and walk-your-bike mode (plan 2b Task 4).
    static func selfCheckDeparture() async {
        let r = RideRecorder()
        let a = Coord(lat: 1.30, lon: 103.8), b = Coord(lat: 1.31, lon: 103.8)
        let away = Coord(lat: 1.30, lon: 103.802).cl
        var count = 0
        r.departureSound = { count += 1 }
        r.polyline = [a.cl, b.cl]
        r.cumulative = Geo.cumulative(r.polyline)
        func leave() { for _ in 0..<3 { r.follow(away) } }
        leave()
        assert(!r.offRoute && count == 0)
        r.follow(a.cl)
        leave()
        r.markOffRoute(from: b.cl)
        assert(r.offRoute && count == 1)
        // "Reroute from here": only while there's something to retry, and it plans from where the rider is.
        r.dropPendingPlans(); r.phase = .running; r.location = away; r.pinsAhead = [b]
        r.rerouteBlockedReason = "No"
        var from: Coord?
        r.bikeReplan = { pins, _, _ in from = pins.first; return nil }
        assert(r.canReroute)
        r.rerouteNow()
        assert(r.rerouting && !r.canReroute && r.rerouteBlockedReason == nil && count == 1, "says it's recalculating, without a second sound")
        while r.rerouting { await Task.yield() }
        assert(from == Coord(away) && r.canReroute && r.rerouteFailure != nil, "a failed try says so and can be tried again")
        r.phase = .paused
        assert(!r.canReroute, "no rerouting while paused")
        r.phase = .running; r.rerouteFailure = nil; r.pinsAhead = []
        r.follow(a.cl)
        leave()
        assert(count == 2)
        r.follow(a.cl)
        r.markOffRoute(from: away, manual: true)
        assert(count == 2)
        r.follow(a.cl)
        r.fallPhase = .asking(deadline: .now)
        leave()
        assert(r.offRoute && count == 2)
        r.fallPhase = .none
        assert(r.applyReroute(RoutePlan(polyline: [a, b])))
        r.lineHazards = []; r.alarmZones = []
        r.follow(a.cl)
        leave()
        assert(count == 3)
        r.walkLeg = WalkLeg(parking: ParkingSpot(name: "Rack", lat: a.lat, lon: a.lon, racks: 2, sheltered: true),
                            destination: b, destinationName: "Park", polyline: [a, b], steps: [], distance: 1100)
        r.walkReplan = { _, _ in nil }
        r.startWalking()
        r.followWalk(a.cl, accuracy: 5)
        for _ in 0..<6 { r.followWalk(away, accuracy: 5) }
        assert(r.offRoute && count == 4)
    }

    static func selfCheckRecovery() async {
        let now = Date.now
        func automatic(_ age: Double, background: Bool = false, attempts: Int = 0) -> Bool {
            shouldRestore(savedAt: now - age, now: now, background: background, attempts: attempts)
        }
        assert(automatic(1800, attempts: 1) && !automatic(1801) && automatic(3600, background: true))
        assert(!automatic(0, attempts: 2) && !automatic(0, background: true, attempts: 2))

        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let store = RideStore(folder: folder)
        defer { store.delete() }
        func at(_ n: Double) -> Coord { Coord(lat: 1.30 + n / 111195, lon: 103.8) }
        func recorder() -> RideRecorder {
            let r = RideRecorder()
            r.startSensors = { _ in }
            r.loadProfile = { RiderProfile() }
            r.saveProfile = { _ in }
            return r
        }
        func fix(_ r: RideRecorder, _ n: Double, _ seconds: Double) {
            r.consume(CLLocation(coordinate: at(n).cl, altitude: 8, horizontalAccuracy: 5,
                                 verticalAccuracy: 5, course: 0, speed: 5, timestamp: r.recordingSince + seconds),
                      autoPauseEnabled: false)
        }
        let line = [at(0), at(2000), at(0)]
        let steps = [StoredStep(maneuverOffset: 50), StoredStep(maneuverOffset: 2000)]
        let plan = RoutePlan(polyline: line, steps: steps, distance: 4000, expected: 950)
        let route = Route.make(name: "Loop", mode: .moderate, waypoints: [at(0), at(500), at(2000), at(0)], plan: plan)
        let container = try! ModelContainer(for: Route.self, Ride.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.insert(route)
        try! context.save()
        let r = recorder()
        r.store = store
        r.loadProfile = { RiderProfile(today: [.quiet]) }
        r.load(route: route)
        r.loadProfile = { RiderProfile() }
        r.start()
        fix(r, 0, 0)
        fix(r, 100, 10)
        r.silencedAlarms = ["closed"]; r.silencedNoBike = ["slip"]
        r.checkpoint()
        guard let saved = await store.read() else { assertionFailure("Missing ride"); return }
        let active = Trip()
        active.recorder.startSensors = { _ in }
        active.checking = true
        active.begin(route, bike: .regular, level: .regular)
        assert(active.route == nil)
        active.checking = false
        active.recorder.restore(saved)
        active.begin(route, bike: .regular, level: .regular)
        assert(active.recorder.phase == .running)
        active.recorder.pause()
        active.begin(route, bike: .regular, level: .regular)
        assert(active.recorder.phase == .paused)

        let fall = recorder()
        fall.store = store
        fall.startSound = { _ in }
        fall.stopSound = {}
        fall.notifyHelp = { _ in }
        fall.now = { now }
        fall.restore(saved)
        fall.fallDetected()
        guard var asking = await store.read() else { assertionFailure(); return }
        asking.savedAt = now - 3600
        fall.now = { now + 20 }
        fall.restore(asking)
        assert(fall.fallPhase == .asking(deadline: now + askSeconds))
        fall.imOK()
        let cancelled = await store.read()
        assert(cancelled?.fallPhase == FallPhase.none)
        fall.now = { now + 31 }
        fall.restore(asking)
        assert(fall.fallPhase == .ringing(since: now + 31))
        guard let ringing = await store.read() else { assertionFailure(); return }
        fall.now = { now + 60 }
        fall.restore(ringing)
        assert(fall.fallPhase == .ringing(since: now + 31))
        fall.stopHelp()
        let silenced = await store.read()
        assert(silenced?.fallPhase == FallPhase.none)
        asking.paused = true
        fall.restore(asking)
        assert(fall.phase == .paused && fall.fallPhase == .none)
        asking.paused = false
        assert(asking.shouldResume(background: false))
        asking.attempts = 2
        assert(!asking.shouldResume(background: true) && asking.activeFall)
        fall.reset()
        let blocked = Trip()
        blocked.recorder.store = store
        blocked.recorder.startSound = { _ in }
        blocked.recorder.stopSound = {}
        var alerts = 0
        blocked.recorder.notifyHelp = { _ in alerts += 1 }
        store.save(asking, fresh: false)
        await blocked.recover(from: store, in: context)
        assert(blocked.pending?.saved.activeFall == true && blocked.recorder.phase == .idle)
        blocked.ringHelp()
        assert(alerts == 1 && blocked.recorder.phase == .idle)
        blocked.stopHelp()
        let cleared = await store.read()
        assert(cleared?.fallPhase == FallPhase.none && cleared?.attempts == 2)

        let marked = await store.markAttempt(saved)
        let attempt = await store.read()
        assert(marked && attempt?.attempts == 1)
        let copy = recorder()
        copy.restore(saved)
        assert(copy.phase == .running && copy.today == [.quiet] && copy.routeID == r.routeID)
        assert(copy.polyline.map { Coord($0) } == line && copy.currentStep?.id == steps[1].id)
        assert(copy.distanceAlong == r.distanceAlong && copy.pinsAhead == r.pinsAhead)
        assert(copy.distance == r.distance && copy.movingSeconds == 10 && copy.startedAt == r.startedAt)
        assert(copy.estimate == r.estimate && copy.remainingSeconds == r.remainingSeconds)
        assert(copy.silencedAlarms == ["closed"] && copy.silencedNoBike == ["slip"])
        assert(copy.track.count == 2 && copy.track.last?.lat == at(100).lat && copy.track.last?.t == 10)
        var departures = 0
        copy.departureSound = { departures += 1 }
        for _ in 0..<3 { copy.follow(Coord(lat: 1.30, lon: 103.803).cl) }
        assert(!copy.rerouting && !copy.offRoute && departures == 0)
        copy.recordingSince = r.startedAt + 300
        fix(copy, 1100, 0)
        assert(abs(copy.distanceAlong - 1100) < 1 && copy.pinsAhead == [at(2000), at(0)])
        assert(copy.distance == r.distance && copy.movingSeconds == r.movingSeconds && !copy.offRoute)
        fix(copy, 1110, 2)
        assert(abs(copy.distance - r.distance - 10) < 1 && copy.movingSeconds == 12)
        func returning(_ seconds: Double, speed: Double, course: Double = 180) {
            copy.consume(CLLocation(coordinate: at(1100).cl, altitude: 8, horizontalAccuracy: 5, verticalAccuracy: 5,
                                    course: course, speed: speed, timestamp: copy.recordingSince + seconds), autoPauseEnabled: false)
        }
        copy.restore(saved)
        returning(1, speed: 5)
        assert(abs(copy.distanceAlong - 2900) < 1 && copy.pinsAhead == [at(0)], "course confirms the turn was passed")
        copy.restore(saved)
        returning(1, speed: 2)
        returning(2, speed: 5, course: -1)
        assert(copy.distanceAlong == saved.distanceAlong && copy.pinsAhead == saved.pins, "wait for direction")
        returning(15, speed: 0)
        assert(abs(copy.distanceAlong - 1100) < 1 && copy.pinsAhead == [at(2000), at(0)], "fall back after 15 seconds")
        copy.restore(saved)
        func weak(_ seconds: Double) {
            copy.consume(CLLocation(coordinate: at(300).cl, altitude: 8, horizontalAccuracy: 30, verticalAccuracy: 5,
                                    course: 0, speed: 5, timestamp: copy.recordingSince + seconds), autoPauseEnabled: false)
        }
        weak(1)
        assert(copy.distanceAlong == r.distanceAlong, "wait for a good fix first")
        weak(16)
        assert(abs(copy.distanceAlong - 300) < 1, "steady weak GPS must not freeze the guidance")
        copy.reset()

        r.autoPaused = true
        r.checkpoint()
        guard let stopped = await store.read() else { assertionFailure(); return }
        copy.restore(stopped)
        assert(copy.phase == .running && copy.autoPaused)
        r.pause()
        guard let paused = await store.read() else { assertionFailure(); return }
        copy.restore(paused)
        assert(paused.attempts == 0 && copy.phase == .paused && !copy.autoPaused)
        r.resume()
        let detour = [at(150), at(1900)]
        r.bikeReplan = { _, _, _ in RoutePlan(polyline: detour, steps: steps, expected: 1234) }
        r.reroute(avoiding: [], via: detour[0])
        while r.rerouting { await Task.yield() }
        guard let changed = await store.read() else { assertionFailure(); return }
        assert(changed.pins == [detour[0]] + paused.pins)
        copy.restore(changed)
        assert(copy.polyline.map { Coord($0) } == detour && copy.estimate == 1234 && copy.phase == .running)
        let walk = [at(1900), at(2100)]
        r.walkLeg = WalkLeg(parking: ParkingSpot(name: "Rack", lat: at(1900).lat, lon: 103.8, racks: 3, sheltered: true),
                            destination: at(2100), destinationName: "Park", polyline: walk, steps: [], distance: 200)
        r.startWalking()
        guard let walking = await store.read() else { assertionFailure(); return }
        copy.restore(walking)
        assert(copy.stage == .walking && copy.currentLine.map { Coord($0) } == walk)
        let a = r.finish(endedAt: walking.savedAt), b = copy.finish(endedAt: walking.savedAt)
        assert(b.endedAt == walking.savedAt && a.startedAt == b.startedAt && a.routeName == b.routeName)
        assert(a.distanceMeters == b.distanceMeters && a.movingSeconds == b.movingSeconds && a.maxSpeed == b.maxSpeed)
        assert(a.ascentMeters == b.ascentMeters && a.descentMeters == b.descentMeters && a.track.count == b.track.count)
        for (p, q) in zip(a.track, b.track) {
            assert(p.lat == q.lat && p.lon == q.lon && p.alt == q.alt && p.t == q.t && p.speed == q.speed)
        }

        context.delete(route)
        try! context.save()
        let trip = Trip()
        trip.recorder.loadProfile = { RiderProfile() }
        trip.recorder.saveProfile = { _ in }
        trip.end(in: context, saved: saved)
        trip.end(in: context, saved: saved)
        let finished = try! context.fetch(FetchDescriptor<Ride>())
        assert(!trip.saveFailed && finished.count == 1 && finished.first?.endedAt == saved.savedAt)

        let retry = Trip()
        retry.recorder.store = store
        retry.recorder.loadProfile = { RiderProfile() }
        retry.recorder.saveProfile = { _ in }
        retry.recorder.startSensors = { _ in }
        var second = saved
        second.startedAt += 0.001
        retry.recorder.restore(second)
        fix(retry.recorder, 200, 15)
        let end = Date.now
        let unsaved = retry.recorder.finish(endedAt: end)
        context.insert(unsaved)
        retry.finished = unsaved
        retry.saveFailed = true
        retry.showingTrip = true
        retry.keepForLater(in: context)
        context.insert(Ride(startedAt: second.startedAt, source: .gpx))
        try! context.save()
        let rides = try! context.fetch(FetchDescriptor<Ride>())
        assert(!retry.showingTrip && rides.filter { $0.source == .app }.count == 1)
        guard let later = await store.read() else { assertionFailure(); return }
        assert(later.savedAt == end && later.track.count == 3 && !later.shouldResume(background: true))
        assert(later.startedAt == second.startedAt)
        let relaunched = Trip()
        await relaunched.recover(from: store, in: context)
        assert(relaunched.pending?.saved.ended == true, "a nearby ride and an import are not duplicates")
        store.save(saved, fresh: true)
        let completed = Trip()
        await completed.recover(from: store, in: context)
        let duplicate = await store.read()
        assert(duplicate == nil && completed.pending == nil && !completed.showingTrip)
        store.save(saved, fresh: true)
        _ = await store.read()   // let the queued write finish before truncating the file

        do {
            let file = try FileHandle(forWritingTo: folder.appending(path: "track.bin"))
            try file.truncate(atOffset: 79)
            try file.close()
            let partial = await store.read()
            assert(partial?.track.count == 1)
            var newer = saved
            newer.version += 1
            store.save(newer, fresh: false)
            let future = await store.read()
            assert(future == nil)
            try Data("{".utf8).write(to: folder.appending(path: "state.json"))
            let corrupt = await store.read()
            assert(corrupt == nil)
            store.save(saved, fresh: true)
            store.delete()
            let deleted = await store.read()
            assert(deleted == nil && !FileManager.default.fileExists(atPath: folder.path))
        } catch { assertionFailure("Ride files: \(error)") }
    }

    static func selfCheckNoBike() {
        let r = RideRecorder()
        let metre = 1 / 111_195.0
        let slip = NoBikeEntrance(kind: "expressway", name: "Toy Expressway", lat: 1.3, lon: 103.8)
        let other = NoBikeEntrance(kind: "nobike", name: "Toy Lane", lat: 1.31, lon: 103.8)
        r.noBikeEntrances = [slip, other]
        func at(_ m: Double, _ e: NoBikeEntrance = slip) -> CLLocationCoordinate2D { .init(latitude: e.lat - m * metre, longitude: e.lon) }

        func step(_ c: CLLocationCoordinate2D) { r.checkNoBike(at: c) }
        // An entrance on the planned line (a slip road joining the road ridden): never.
        r.polyline = [at(300), CLLocationCoordinate2D(latitude: slip.lat + 300 * metre, longitude: slip.lon)]
        r.cumulative = Geo.cumulative(r.polyline)
        // Turn west 35 m short of the entrance.
        func approach() -> RideRecorder {
            let corner = RideRecorder(); corner.noBikeEntrances = [slip]
            corner.polyline = [at(100), at(35), .init(latitude: at(35).latitude, longitude: slip.lon - 100 * metre)]
            corner.cumulative = Geo.cumulative(corner.polyline)
            corner.follow(at(65)); corner.follow(at(55)); corner.follow(at(38))
            assert(corner.noBikeAhead == nil, "a clear turn before the entrance should stay quiet")
            return corner
        }
        for pace in [0.8, 1.5, 3, 6] {
            let missed = approach(), turned = approach()
            for m in stride(from: 38 - pace, through: 15, by: -pace) {
                r.follow(at(m))
                missed.follow(at(m))
                turned.follow(.init(latitude: at(max(35, m)).latitude, longitude: slip.lon - max(0, 35 - m) * metre))
                assert(r.noBikeAhead == nil, "an entrance on the planned line must never alarm")
                assert(turned.noBikeAhead == nil, "taking the turn must stay quiet")
            }
            assert(missed.noBikeAhead != nil, "missing the turn at \(pace) m per fix must alarm")
        }
        let precise = approach()
        precise.follow(at(32), accuracy: 2)
        assert(precise.noBikeAhead != nil, "continuing clearly past the turn must alarm")
        let stopped = approach()
        for m in [35.0, 32, 40, 30, 35] {
            stopped.follow(at(m))
            assert(stopped.noBikeAhead == nil, "5 m of drift while stopped at the turn must stay quiet")
        }
        // Off the line (the line runs elsewhere), heading at it, closing 50 → 30 m: alarm at about 30 m.
        r.reset(); r.noBikeEntrances = [slip, other]
        r.polyline = []; r.cumulative = []
        step(at(50)); step(at(30))
        assert(r.noBikeAhead?.entrance.key == slip.key && abs((r.noBikeAhead?.distance ?? 0) - 30) < 1, "approaching an entrance off route must alarm: \(String(describing: r.noBikeAhead))")
        assert(r.alarm?.kind == .noBikes(expressway: true) && r.alarm?.tone == .noAccess, "the no-bike alarm is a Kit alarm")
        // A successful reroute mid-approach must not switch the alarm off (the gate is this fix's position).
        var good = RoutePlan(); good.polyline = [Coord(lat: 1.29, lon: 103.79), Coord(lat: 1.29, lon: 103.80)]
        r.applyReroute(good); step(at(25))
        assert(r.noBikeAhead != nil, "a successful reroute switched the alarm off")
        // Once per approach: dismiss, keep closing, no second alarm; leave past 120 m, come back: again.
        r.dismissNoBike()
        step(at(20))
        assert(r.noBikeAhead == nil, "one alarm per approach")
        step(at(200)); step(at(50)); step(at(40))
        assert(r.noBikeAhead != nil, "a new approach alarms again")
        // Stopped with GPS jitter (±8 m): the alarm stays.
        step(at(46)); step(at(38)); step(at(47))
        assert(r.noBikeAhead != nil, "GPS jitter while stopped must not clear the alarm")
        // Really turning away (15 m past the closest point) clears it.
        step(at(60))
        assert(r.noBikeAhead == nil, "moving away from the entrance clears the alarm")
        // "It's not there": silent for the rest of the ride; a different entrance still alarms.
        step(at(200)); step(at(50)); step(at(40)); r.silenceNoBike()
        step(at(200)); step(at(50)); step(at(30))
        assert(r.noBikeAhead == nil && r.silencedNoBike.contains(slip.key), "a silenced entrance stays silent")
        step(at(50, other)); step(at(30, other))
        assert(r.noBikeAhead?.entrance.key == other.key, "another entrance still alarms")
        r.dismissNoBike()
        // Off the line, 50 m away and moving away: no alarm.
        let r2 = RideRecorder(); r2.noBikeEntrances = [slip]
        r2.checkNoBike(at: at(50)); r2.checkNoBike(at: at(55))
        assert(r2.noBikeAhead == nil, "moving away from an entrance must not alarm")
        // Riding north past an entrance 30 m to one side: closing, but not heading into it.
        let r3 = RideRecorder(); r3.noBikeEntrances = [slip]
        for side in [30.0, 20, 15] {
            r3.reset(); r3.noBikeEntrances = [slip]
            for m in [50.0, 35, 20, 5] {
                r3.checkNoBike(at: .init(latitude: 1.3 - m * metre, longitude: 103.8 + side * metre / cos(1.3 * .pi / 180)))
            }
            assert(r3.noBikeAhead == nil, "passing an entrance \(side) m to the side is not entering it")
        }

        // A fresh reroute that starts at the rider (and bends away) can't hide an entrance the rider keeps heading into.
        let r4 = RideRecorder(); r4.noBikeEntrances = [slip]
        var bend = RoutePlan(); bend.polyline = [Coord(at(55)), Coord(lat: slip.lat - 55 * metre, lon: slip.lon - 300 * metre)]
        r4.applyReroute(bend)
        r4.follow(at(55)); r4.follow(at(45)); r4.follow(at(35))
        assert(r4.noBikeAhead != nil, "a fresh reroute suppressed an alarm for an entrance the rider is heading into")

        // Walk mode, with hysteresis at the edge.
        let bridge = NoGoCircle(coord: Coord(lat: 1.28, lon: 103.81), radiusMeters: 50)
        r.walkZones = [(bridge, "Toy Waves")]
        func edge(_ outside: Double) -> CLLocationCoordinate2D { .init(latitude: 1.28 + (50 + outside) * metre, longitude: 103.81) }
        r.checkWalk(at: edge(-10))
        assert(r.walkingThrough == "Toy Waves", "inside a walk zone is walk mode")
        for o in [5.0, -2, 5, -2, 5] { r.checkWalk(at: edge(o)); assert(r.walkingThrough != nil, "GPS noise at the edge flipped walk mode") }
        r.checkWalk(at: edge(20))
        assert(r.walkingThrough == nil, "20 m outside ends walk mode")
        // A zone of two circles 90 m apart: crossing from one to the other with a 10 m wobble stays in walk mode.
        let second = NoGoCircle(coord: Coord(lat: 1.28 + 90 * metre, lon: 103.81), radiusMeters: 50)
        r.walkZones = [(bridge, "Toy Waves"), (second, "Toy Waves")]
        for m in stride(from: 0.0, through: 90, by: 10) {
            r.checkWalk(at: .init(latitude: 1.28 + m * metre, longitude: 103.81 + (m.truncatingRemainder(dividingBy: 20) == 0 ? 10 : -10) * metre))
            assert(r.walkingThrough == "Toy Waves", "walk mode flickered between two circles of one zone at \(m) m")
        }
        r.walkZones = [(bridge, "Toy Waves")]
        r.checkWalk(at: edge(30))
        // Moving time is paused while walking.
        r.phase = .running
        r.checkWalk(at: edge(-10))
        let t0 = Date.now
        func fix(_ dt: Double) -> CLLocation {
            CLLocation(coordinate: edge(-10), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 1.5, timestamp: t0.addingTimeInterval(dt))
        }
        r.consume(fix(0)); r.consume(fix(5))
        assert(r.movingSeconds == 0, "walking a bike is not moving time: \(r.movingSeconds)")
        // Control: the same fixes outside the zone do count.
        r.walkZones = []; r.checkWalk(at: edge(-10))
        r.consume(fix(10))
        assert(r.movingSeconds == 5, "outside a walk zone, moving time counts: \(r.movingSeconds)")
    }
    /// Plan 6 Task 1: one alarm model for hazards, closures and walk stretches.
    static func selfCheckAlarms() {
        let metre = 1 / 111_195.0
        let r = RideRecorder()
        var sounds: [Bool] = []
        r.hazardSound = { sounds.append($0) }
        var warned: [String] = []
        r.onAlarmWarn = { warned.append($0.key) }
        let pothole = Obstacle(kind: .pothole, at: .init(latitude: 1.3, longitude: 103.8))
        r.hazards = [pothole]
        func south(_ m: Double) -> CLLocationCoordinate2D { .init(latitude: 1.3 - m * metre, longitude: 103.8) }
        // Closing at 5 m/s: warned at 240 m, taken over at 90 m, cleared 20 m past.
        r.checkAlarms(at: south(240), speed: 5)
        assert(r.alarm == nil && r.warnedAlarms.count == 1 && warned.count == 1, "240 m: warn once, no takeover")
        r.checkAlarms(at: south(200), speed: 5)
        assert(warned.count == 1 && sounds == [true], "the warning sounds once per approach")
        r.checkAlarms(at: south(90), speed: 5)
        assert(r.alarm?.kind == .hazard(.pothole) && abs((r.alarm?.distance ?? 0) - 90) < 1 && r.alarm?.tone == .obstacle,
               "90 m at 5 m/s takes over: \(String(describing: r.alarm))")
        r.checkAlarms(at: south(40), speed: 5); r.checkAlarms(at: south(0), speed: 5)
        assert(sounds == [true, false], "one takeover sound despite distance updates")
        assert(abs((r.alarm?.distance ?? 99) - 0) < 1, "the takeover follows the distance")
        r.checkAlarms(at: south(-20), speed: 5)
        assert(r.alarm == nil, "20 m past and moving away clears it")
        // At 10 m/s the takeover reaches 120 m.
        assert(takeoverDistance(speed: 10) == 120 && takeoverDistance(speed: 3) == 100, "12 s of warning, never under 100 m")
        r.reset(); r.hazards = [pothole]
        sounds = []
        r.onAlarmWarn = nil
        r.checkAlarms(at: south(115), speed: 10)
        assert(sounds == [false], "a direct takeover sounds just once without the view")
        r.onAlarmWarn = { warned.append($0.key) }
        assert(r.alarm != nil, "115 m at 10 m/s takes over")

        // Two hazards 30 m apart: the nearer first; the other after a dismiss.
        let gravel = Obstacle(kind: .gravel, at: south(-30))
        r.reset(); r.hazards = [pothole, gravel]
        r.checkAlarms(at: south(90), speed: 5)
        assert(r.alarm?.kind == .hazard(.pothole), "the nearer hazard takes over")
        r.dismissAlarm()
        r.checkAlarms(at: south(60), speed: 5)
        assert(r.alarm?.kind == .hazard(.gravel), "after a dismiss the other shows on the next fix")
        r.dismissAlarm()

        // "Not there": silent for the ride, through a reroute; counts a false alarm; reset clears it.
        r.reset(); r.hazards = [pothole]
        r.checkAlarms(at: south(90), speed: 5)
        let before = pothole.falseAlarms
        r.silenceAlarm()
        assert(pothole.falseAlarms == before + 1, "Not there counts a false alarm")
        r.checkAlarms(at: south(400), speed: 5)
        var line = RoutePlan(); line.polyline = [Coord(south(500)), Coord(south(-500))]
        r.applyReroute(line)
        r.checkAlarms(at: south(90), speed: 5)
        assert(r.alarm == nil, "a silenced hazard stays silent after leaving and a reroute")
        r.reset(); r.hazards = [pothole]
        r.checkAlarms(at: south(90), speed: 5)
        assert(r.alarm != nil, "reset() clears the silences")

        // A closure the line touches and a walk stretch alarm; an expired closure doesn't.
        let poly = [south(1000), south(-1000)], cum = Geo.cumulative(poly)
        func closure(_ id: String, _ kind: Closure.Kind, at m: Double, until: String? = nil) -> Closure {
            Closure(id: id, name: id, circles: [.init(lat: 1.3 - m * metre, lon: 103.8, radiusM: 40, coordSource: "test")],
                    starts: nil, validUntil: until, note: "", sourceUrl: "", kind: kind)
        }
        let zones = alarmZones([closure("Shut", .closure, at: -300), closure("Waves", .noCycling, at: -700),
                                closure("Old", .closure, at: -500, until: "2020-01-01"),
                                Closure(id: "Far", name: "Far", circles: [.init(lat: 1.3, lon: 103.81, radiusM: 40, coordSource: "test")],
                                        starts: nil, validUntil: nil, note: "", sourceUrl: "", kind: .closure)],
                               polyline: poly, cumulative: cum, on: Closures.now)
        assert(zones.map(\.name) == ["Shut", "Waves"], "only active zones on the line: \(zones.map(\.name))")
        r.reset(); r.alarmZones = zones
        r.checkAlarms(at: south(-300 + 40 + 90), speed: 5)
        assert(r.alarm?.kind == .closure && r.alarm?.tone == .noAccess && abs((r.alarm?.distance ?? 0) - 90) < 1,
               "a closure on the line takes over, measured to its edge: \(String(describing: r.alarm))")
        r.dismissAlarm()
        r.checkAlarms(at: south(-700 + 40 + 90), speed: 5)
        assert(r.alarm?.kind == .walk && r.alarm?.buttons.primary == "I'll walk my bike", "a walk stretch takes over")
        r.dismissAlarm()

        // Out 1 km and back on one path: a dismount point and a marked pothole alarm once on each pass,
        // whether the turn is far away or so near that the rider never gets `alarmRearm` metres from them.
        for spot in [300.0, 900] {
            r.reset()
            r.polyline = [south(0), south(1000), south(0)]; r.cumulative = Geo.cumulative(r.polyline)
            let post = Hazard(kind: .dismount, name: "Toy Bridge", coord: Coord(south(spot)), roads: [])
            r.lineHazards = Hazards.along(r.polyline, cumulative: r.cumulative, in: [post])
            let mark = Obstacle(kind: .pothole, at: south(spot - 40))
            r.hazards = [mark]
            assert(r.lineHazards.map { $0.along.rounded() } == [spot, 2000 - spot])
            var shown: [String] = [], last: String?
            warned = []
            for m in stride(from: 0.0, through: 2000, by: 5) {
                r.follow(south(m <= 1000 ? m : 2000 - m))
                if let a = r.alarm, a.key != last { shown.append(a.kind == .dismount ? "walk" : "pothole"); r.dismissAlarm() }
                last = r.alarm?.key
            }
            assert(shown == ["pothole", "walk", "walk", "pothole"], "\(Int(1000 - spot)) m before the turn: \(shown)")
            assert(warned.count == 4, "one warning per pass: \(warned)")
            // "It's not there" covers the way back too.
            r.resetProgress(); r.shownAlarms = []; r.warnedAlarms = []; r.alarmPass = [:]; r.hazards = []
            for m in stride(from: 0.0, through: 2000, by: 5) {
                r.follow(south(m <= 1000 ? m : 2000 - m))
                assert(m < 1000 || r.alarm == nil, "silenced on the way out, still alarmed on the way back")
                r.silenceAlarm()
            }
        }
        r.reset()

        // Nearest water: the closest of that kind, never one past the radius.
        func place(_ category: String, north m: Double) -> Sight { Sight(name: "\(category) \(Int(m))", category: category, lat: 1.3 + m * metre, lon: 103.8) }
        let places = [place("drinkingWater", north: 900), place("toilets", north: 100), place("drinkingWater", north: 400), place("drinkingWater", north: -3500)]
        assert(nearest("drinkingWater", to: south(0), in: places)?.name == "drinkingWater 400", "the nearest water, not the nearest place")
        assert(nearest("drinkingWater", to: south(8000), in: places) == nil, "nothing within 3 km")

        // Bundled hazards (plan 9): a busy crossing warns once and never takes over; a dismount point takes over.
        r.reset(); r.hazards = []; warned = []
        let cross = Hazard(kind: .crossing, name: "Toy Road", coord: Coord(south(-300)), roads: [])
        let bridge = Hazard(kind: .dismount, name: "Toy Bridge", coord: Coord(south(-600)), roads: [])
        r.lineHazards = [(cross, 300, cross.coord), (bridge, 600, bridge.coord)]
        r.checkAlarms(at: south(-300 + 240), speed: 5)
        assert(warned == [cross.key] && r.alarm == nil, "a busy crossing warns at 240 m: \(warned)")
        for m in [90.0, 40, 5] { r.checkAlarms(at: south(-300 + m), speed: 5) }
        assert(r.alarm == nil && warned == [cross.key], "a busy crossing warns once and never takes over")
        r.checkAlarms(at: south(-600 + 90), speed: 5)
        assert(r.alarm?.kind == .dismount && r.alarm?.title == "Dismount: Toy Bridge" && r.alarm?.buttons.primary == "I'll walk my bike",
               "a dismount point takes over: \(String(describing: r.alarm))")
        r.dismissAlarm()

        // ...and shows on screen, with no callback and no speech, until it's behind.
        r.reset(); r.onAlarmWarn = nil
        r.polyline = [south(0), south(-1000)]; r.cumulative = Geo.cumulative(r.polyline)
        r.lineHazards = [(cross, 300, cross.coord)]
        r.follow(south(-40))
        assert(r.crossingAhead == nil, "260 m before a crossing is too early")
        r.follow(south(-250))
        assert(r.crossingAhead?.key == cross.key && abs((r.crossingAhead?.distance ?? 0) - 50) < 1,
               "50 m before a crossing it's on screen: \(String(describing: r.crossingAhead))")
        r.follow(south(-330))
        assert(r.crossingAhead == nil, "30 m past, it's gone")
        r.follow(south(-250)); r.phase = .running; _ = r.finish()
        assert(r.crossingAhead == nil, "a finished ride shows no crossing")

        // Both passes stay in warning range around a turn 100 m beyond the crossing.
        r.reset()
        r.polyline = [south(-200), south(-400), south(-200)]; r.cumulative = Geo.cumulative(r.polyline)
        r.lineHazards = [(cross, 100, cross.coord), (cross, 300, cross.coord)]
        r.follow(south(800))
        assert(r.crossingAhead == nil, "no crossing before joining the route")
        r.follow(south(-200))
        let outbound = r.crossingAnnouncementID
        assert(outbound != nil && r.crossingAhead?.key == cross.key)
        r.follow(south(-290))
        assert(r.crossingAnnouncementID == outbound, "no repeat on the same approach")
        r.follow(south(-330))
        assert(r.crossingAhead?.key == cross.key && r.crossingAnnouncementID != outbound,
               "VoiceOver announces the return pass of the same crossing")
        r.resetProgress()
        assert(r.crossingAhead == nil, "a new line clears the old crossing")

        // A hazard on a parallel path 90 m off the line doesn't take over; on the line it does.
        let east = 90 * metre / cos(1.3 * .pi / 180)
        let r5 = RideRecorder(); r5.hazards = [pothole]
        r5.polyline = [.init(latitude: 1.3 - 500 * metre, longitude: 103.8 + east), .init(latitude: 1.3 + 500 * metre, longitude: 103.8 + east)]
        r5.cumulative = Geo.cumulative(r5.polyline)
        r5.checkAlarms(at: .init(latitude: 1.3 - 80 * metre, longitude: 103.8 + east), speed: 5)
        assert(r5.alarm == nil, "a hazard off the line being ridden must not take over the screen")
        r5.polyline = [south(500), south(-500)]; r5.cumulative = Geo.cumulative(r5.polyline)
        r5.checkAlarms(at: south(80), speed: 5)
        assert(r5.alarm?.kind == .hazard(.pothole), "a hazard on the line takes over")

        // "Take the way round" on a no-bike alarm keeps the hazard alarm hidden under it.
        r5.noBikeAhead = (NoBikeEntrance(kind: "expressway", name: "", lat: 1.29, lon: 103.8), 30)
        assert(r5.alarm?.kind == .noBikes(expressway: true), "the no-bike alarm wins")
        r5.alarmPrimary()
        assert(r5.alarm?.kind == .hazard(.pothole), "the hazard under the no-bike alarm still shows after acting on it")

        // Pins are ticked off in order; the finish always stays, so a reroute goes through what's left.
        let r6 = RideRecorder();
        let a = south(400), b = south(0), c = south(-400)
        r6.polyline = [south(500), south(-500)]; r6.cumulative = Geo.cumulative(r6.polyline)
        r6.pinsAhead = [Coord(b), Coord(c), Coord(a)]
        r6.follow(c)
        assert(r6.pinsAhead.count == 3, "a later pin can't be ticked before the next one")
        r6.follow(b)
        assert(r6.pinsAhead.map(\.lat) == [Coord(c).lat, Coord(a).lat], "the next pin is ticked when passed")
        r6.follow(c); r6.follow(a)
        assert(r6.pinsAhead.count == 1, "the finish is never ticked off")
    }

    /// Fall → countdown → HELP alarm (plan 6 Task 4). Sound calls are swapped for
    /// recorders so these checks never touch the audio engine.
    static func selfCheckFall() {
        let r = RideRecorder()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        r.now = { t0 }
        var tones: [AlarmSound.Style] = []
        var notifications: [String] = [], speech: [String] = []
        r.notifyHelp = { notifications.append($0.identifier) }
        r.say = { speech.append($0) }
        r.stopSpeech = { speech.removeAll() }
        var silences = 0
        r.startSound = { tones.append($0) }
        r.stopSound = { silences += 1 }
        var profile = RiderProfile()
        r.loadProfile = { profile }
        r.saveProfile = { profile = $0 }

        func deadline(_ phase: FallPhase) -> Date? {
            if case .asking(let d) = phase { return d }
            return nil
        }
        func since(_ phase: FallPhase) -> Date? {
            if case .ringing(let s) = phase { return s }
            return nil
        }

        r.fallDetected()
        assert(r.fallPhase == .none && tones.isEmpty, "a fall while idle is ignored")

        r.phase = .running
        r.announce("Queued")
        assert(speech == ["Queued"])
        r.fallDetected()
        r.announce("Countdown")
        assert(speech.isEmpty && notifications.isEmpty, "cancel queued speech and block new speech while asking")
        assert(deadline(r.fallPhase) == t0.addingTimeInterval(Self.askSeconds),
               "a fall starts a 30 s countdown: \(String(describing: r.fallPhase))")
        assert(tones == [.rising] && silences == 0, "the countdown uses the rising tone")

        r.now = { t0.addingTimeInterval(Self.askSeconds - 1) }
        r.tickFall()
        assert(deadline(r.fallPhase) != nil, "the alarm must not ring before the deadline")
        r.now = { t0.addingTimeInterval(Self.askSeconds) }
        r.tickFall()
        assert(since(r.fallPhase) == r.now() && tones == [.rising, .help],
               "the deadline switches to HELP: \(tones)")
        r.tickFall()
        r.announce("Ringing")
        assert(speech.isEmpty && notifications == ["help"], "HELP posts once and keeps the audio session")
        r.stopHelp()
        r.announce("Clear")
        assert(speech == ["Clear"])
        assert(r.fallPhase == .none && silences == 1, "stopHelp silences and clears")

        // "I'm OK" also clears without waiting for the deadline.
        r.fallDetected()
        r.imOK()
        assert(r.fallPhase == .none && silences == 2, "I'm OK cancels the countdown")

        // The red button skips the wait.
        r.fallDetected()
        r.ringNow()
        assert(since(r.fallPhase) == r.now() && tones.last == .help, "ringNow goes straight to HELP")
        r.stopHelp()

        // Pause and finish tear the alarm down; a paused ride can't detect a fall.
        r.fallDetected()
        r.pause()
        assert(r.fallPhase == .none && silences == 4, "pause clears the countdown")
        r.fallDetected()
        assert(r.fallPhase == .none, "a paused ride cannot detect a fall")
        r.phase = .running
        r.fallDetected()
        _ = r.finish()
        assert(r.fallPhase == .none && silences == 5, "finish clears the countdown")
        r.reset()
        assert(r.fallPhase == .none, "reset clears the countdown")

        // start() and resume() (re)start the fall monitor with the rider's sensitivity.
        var starts: [FallSensitivity] = []
        r.startSensors = { starts.append($0) }
        profile.fallSensitivity = .high
        r.start()
        assert(starts == [.high], "start() starts the fall monitor: \(starts)")
        r.pause()
        r.resume()
        assert(starts == [.high, .high] && r.phase == .running, "resume() restarts the fall monitor")
        r.fallDetected()
        assert(deadline(r.fallPhase) != nil, "a resumed ride detects falls again")
        _ = r.finish()
        r.reset()

        // Old profiles stored before this field existed still use Normal.
        let json = "{\"likes\":[],\"today\":[],\"level\":\"regular\",\"weights\":{}}"
        assert(RiderProfile.decode(json)?.fallSensitivity == .normal, "an old profile defaults to Normal")
        assert(RiderProfile.decode(profile.encoded)?.fallSensitivity == profile.fallSensitivity,
               "sensitivity round-trips")
    }

    /// The bugs this guards: a reroute mid-ride kept the old route's ETA, and
    /// a reset between rides kept the old ride's rolling pace and last GPS
    /// fix — so a new ride could inherit a prior ride's pace or distance.
    /// Park and walk (plan 12 Task 4): the park card, walking without ride stats, walk re-plans, arrival.
    static func selfCheckWalk() async {
        let m = 1 / PCNGraph.metresPerDegree
        func at(_ north: Double, east: Double = 0) -> Coord { Coord(lat: 1.30 + north * m, lon: 103.80 + east * m) }
        // Ride north 1 km to the parking, then walk 300 m on north to the place.
        let parking = ParkingSpot(name: "Racks", lat: at(1000).lat, lon: at(1000).lon, racks: 8, sheltered: true)
        let walk = (0...6).map { at(1000 + Double($0) * 50) }
        let leg = WalkLeg(parking: parking, destination: at(1300), destinationName: "Cafe", polyline: walk,
                          steps: PCNRouting.steps(from: walk), distance: 300)
        var plan = RoutePlan(); plan.polyline = [at(0), at(1000)]; plan.walk = leg
        plan.distance = 1000; plan.bike = .rental; plan.footpathMeters = 500
        let route = Route.make(name: "t", mode: .fast, waypoints: [at(0), at(1000)], plan: plan)

        let r = RideRecorder()
        r.startSensors = { _ in }; r.loadProfile = { RiderProfile() }; r.saveProfile = { _ in }
        var t = Date.now
        func fix(_ c: Coord, speed: Double = 4, accuracy: Double = 5) {
            t += 10
            r.consume(CLLocation(coordinate: c.cl, altitude: 5, horizontalAccuracy: accuracy, verticalAccuracy: 5, course: 0, speed: speed, timestamp: t))
        }
        r.load(route: route, level: .beginner)
        let planned = 500 * 3.6 / 17 + 180 + 480.0
        assert(abs(r.remainingSeconds - planned) < 0.01, "before starting, count rental time once")
        r.start()
        assert(abs(r.remainingSeconds - (planned - 300)) < 0.01, "starting removes only bike search")
        for n in stride(from: 0.0, through: 950, by: 50) { fix(at(n)) }
        assert(!r.atParking, "40+ m short of the parking: no card yet")
        fix(at(975))
        assert(r.atParking, "25 m from the parking: the card")
        assert((180..<200).contains(r.remainingSeconds), "live pace still includes three minutes to park")
        let (distance, moving, maxSpeed, track) = (r.distance, r.movingSeconds, r.maxSpeed, r.track.count)

        var bikeRerouted = false, replanned: (Coord, Coord)?
        r.onReroute = { _ in bikeRerouted = true }
        r.walkReplan = { a, b in replanned = (a, b); return [a, b] }
        var refused = RoutePlan()
        refused.noBikeCrossings = [at(990)]
        assert(!r.applyReroute(refused))
        r.rerouteFailure = "No detour"
        r.kitNote = "Water nearby"
        r.startWalking()
        assert(r.rerouteBlockedReason == nil && r.rerouteFailure == nil && r.kitNote == nil,
               "bike reroute messages must not cover walking directions")
        assert(r.stage == .walking && !r.atParking && r.routeLength > 290, "walking follows the walk line")
        r.rerouteAround(closed: at(1100).cl)
        assert(!r.rerouting, "a closed path must not start a bike plan on foot")
        r.rideToNearest("drinkingWater", called: "water")
        r.rideToNearest("toilets", called: "toilet")
        assert(!r.rerouting && r.kitNote == nil && r.rerouteFailure == nil, "bike stops are unavailable on foot")
        r.rerouteNow()
        assert(!r.rerouting && !r.offRoute, "a bike detour must not interrupt the walk")
        assert(abs(r.remainingSeconds - 216) < 0.01, "the bike is parked: only the 300 m walk remains")
        // A marked hazard on the walk: ride warnings stay quiet on foot.
        r.hazards = [Obstacle(kind: .pothole, at: at(1100).cl)]
        for n in stride(from: 1000.0, through: 1200, by: 50) { fix(at(n), speed: 9) }
        assert(r.distance == distance && r.movingSeconds == moving && r.maxSpeed == maxSpeed && r.track.count == track,
               "walking adds nothing to the ride's stats")
        assert(r.nearHazard == nil, "no hazard warnings while walking")
        // Three fixes 100 m off the walk: a walk re-plan to the place, never a bike reroute. (Review Focus 4)
        for _ in 0..<3 { fix(at(1200, east: 100)) }
        try? await Task.sleep(for: .milliseconds(300))
        assert(replanned?.1 == leg.destination && !bikeRerouted, "off the walk: walkReplan to the place, not the bike router")
        assert(!r.arrived)
        fix(at(1285), speed: 0)
        assert(r.arrived, "15 m from the place: arrived")
        r.reset()
        assert(r.stage == .riding && !r.arrived && r.walkLeg == nil, "reset clears the walk")

        // A 30 m path to a door only 10 m away does not need a walking stage.
        plan.walk = WalkLeg(parking: parking, destination: at(1010), destinationName: "Cafe",
                            polyline: [at(1000), at(990), at(1010)], steps: [], distance: 30)
        r.load(route: Route.make(name: "t", mode: .fast, waypoints: plan.polyline, plan: plan))
        r.start()
        fix(at(985))
        assert(!r.atParking && !r.arrived, "no walk prompt or early arrival 25 m from the door")
        r.startWalking()
        fix(at(1000), speed: 0)
        assert(r.stage == .riding && r.arrivalMessage == "You've arrived at Cafe\n\(leg.parkLine)")
        r.reset()

        plan.walk = nil
        plan.polyline = [at(0), at(1000), at(0)]
        r.load(route: Route.make(name: "To Cafe", mode: .fast, waypoints: plan.polyline, plan: plan))
        r.start()
        fix(at(0))
        assert(!r.arrived, "starting a loop at its finish is not arrival")
        for n in stride(from: 50.0, through: 1000, by: 50) { fix(at(n)) }
        for n in stride(from: 950.0, through: 50, by: -50) { fix(at(n)) }
        assert(!r.arrived)
        fix(at(15), speed: 0)
        assert(r.arrivalMessage == "You've arrived at Cafe", "ride to the door uses the arrival card")
        r.reset()
        plan.polyline = [at(0), at(1000)]
        r.load(route: Route.make(name: "t", mode: .fast, waypoints: plan.polyline, plan: plan))
        r.start()
        fix(at(955))
        fix(at(985), accuracy: 40)
        assert(!r.arrived, "a weak fix cannot end navigation")
        fix(at(955))
        assert(!r.arrived)
        fix(at(985))
        assert(!r.arrived, "confirm a single moving fix")
        fix(at(955))
        assert(!r.arrived)
        r.bikeReplan = { _, _, _ in nil }
        r.rerouteNow()
        assert(r.rerouting)
        fix(at(985), speed: 0)
        assert(r.arrived && !r.rerouting, "stopping just inside the radius is enough")
        fix(at(1050), accuracy: 40)
        assert(r.arrived, "poor indoor GPS must not undo arrival")
        fix(at(1050))
        assert(!r.arrived, "riding on resumes navigation")
        r.reset()

        plan.polyline = [at(0), at(15)]
        plan.distance = 15
        r.load(route: Route.make(name: "t", mode: .fast, waypoints: plan.polyline, plan: plan))
        r.start()
        fix(at(8), speed: 0, accuracy: 10)
        assert(!r.arrived, "GPS uncertainty at departure must not end a short ride")
        fix(at(8), accuracy: 10)
        fix(at(8), accuracy: 10)
        assert(!r.arrived, "repeating an uncertain fix is not progress")
        fix(at(0), speed: 0)
        fix(at(0), speed: 0)
        assert(!r.arrived, "a short ride still needs progress")
        fix(at(13))
        fix(at(15))
        assert(r.arrived && !r.rerouting)
        r.reset()
        print("RideRecorder walk check passed")
    }

    /// A route asked for by one ride or stage must never land on the next (late reroutes).
    static func selfCheckLateReroutes() async {
        let m = 1 / PCNGraph.metresPerDegree
        func at(_ north: Double, east: Double = 0) -> Coord { Coord(lat: 1.30 + north * m, lon: 103.80 + east * m) }
        func ride(_ north: Double) -> Route {
            var plan = RoutePlan(); plan.polyline = [at(north), at(north + 1000)]; plan.distance = 1000
            plan.walk = WalkLeg(parking: ParkingSpot(name: "Racks", lat: at(north + 1000).lat, lon: 103.80, racks: 8, sheltered: true),
                                destination: at(north + 1300), destinationName: "Cafe", polyline: [at(north + 1000), at(north + 1300)], steps: [], distance: 300)
            return Route.make(name: "t", mode: .fast, waypoints: [at(north), at(north + 1000)], plan: plan)
        }
        var late = RoutePlan(); late.polyline = [at(0, east: 500), at(1000, east: 500)]
        for found in [late, nil] {
            for next in ["walk", "reset", "load"] {
                for ask in ["water", "off route"] {
                    let r = RideRecorder(); r.startSensors = { _ in }; r.loadProfile = { RiderProfile() }; r.saveProfile = { _ in }
                    var answers: [CheckedContinuation<RoutePlan?, Never>] = []
                    r.bikeReplan = { _, _, _ in await withCheckedContinuation { answers.append($0) } }
                    r.load(route: ride(0)); r.location = at(900).cl
                    func start() { if ask == "water" { r.reroute(avoiding: [], via: at(500, east: 500)) } else { r.markOffRoute(from: at(900).cl, manual: true) } }
                    start()
                    while answers.count < 1 { await Task.yield() }
                    switch next { case "walk": r.startWalking(); case "reset": r.reset(); r.load(route: ride(5000)); default: r.load(route: ride(5000)) }
                    let line = r.polyline.map(\.latitude), pins = r.pinsAhead
                    assert(!r.rerouting, "\(next) must free the recorder to plan again")
                    // A second request in the new ride must not be unlocked by the first one's answer.
                    if next != "walk" { start(); while answers.count < 2 { await Task.yield() } }
                    answers[0].resume(returning: found)
                    try? await Task.sleep(for: .milliseconds(20))
                    assert(r.polyline.map(\.latitude) == line && r.pinsAhead == pins && r.rerouteFailure == nil,
                           "a late answer (\(ask), then \(next)) changed the new line")
                    assert(r.rerouting == (next != "walk"), "a late answer unlocked the new ride's own reroute")
                    if answers.count > 1 { answers[1].resume(returning: found); try? await Task.sleep(for: .milliseconds(20)); assert(!r.rerouting && (r.polyline.map(\.latitude) != line) == (found != nil), "the current request still lands") }
                }
            }
        }
        // Rejoin and pass a pin while the planner still has the old list.
        for ask in ["automatic", "way round", "water", "closure"] {
            let r = RideRecorder()
            r.loadProfile = { RiderProfile() }
            r.load(route: ride(0))
            r.pinsAhead = [at(500), at(1000)]
            r.follow(at(400).cl)
            r.location = at(400).cl
            r.bikeReplan = { [unowned r] _, _, _ in
                r.follow(at(500).cl)
                return late
            }
            switch ask {
            case "automatic": for _ in 0..<3 { r.follow(at(400, east: 100).cl) }
            case "way round": r.rerouteNow()
            case "water": r.reroute(avoiding: [], via: at(600, east: 100))
            default: r.rerouteAround(closed: at(700).cl)
            }
            assert(r.rerouting)
            while r.rerouting { await Task.yield() }
            assert(!r.pinsAhead.contains(at(500)))
            assert((r.polyline.first?.longitude == late.polyline.first?.lon) == (ask != "automatic"),
                   "only an automatic plan expires on rejoining")
        }
        // Keep riding away while the planner is finding a way back.
        for moved in [60.0, 100.0] {
            let r = RideRecorder(), here = at(400, east: 60 + moved)
            r.loadProfile = { RiderProfile() }
            r.load(route: ride(0))
            var starts: [Coord] = []
            r.bikeReplan = { [unowned r] pins, _, _ in
                starts.append(pins[0])
                if starts.count == 1 { r.follow(here.cl) }
                var plan = RoutePlan()
                plan.polyline = [pins[0], at(400), at(1000)]
                return plan
            }
            r.follow(at(400).cl)
            for _ in 0..<3 { r.follow(at(400, east: 60).cl) }
            while r.rerouting { await Task.yield() }
            assert(r.offRoute && r.joinedRoute && r.polyline.count == 2, "a stale start must not replace the route")
            r.follow(here.cl)
            r.follow(here.cl)
            while r.rerouting { await Task.yield() }
            assert(starts == [at(400, east: 60), here] && !r.offRoute, "retry once from the new position")
        }
        // A refusal holds the line until the next attempt 100 m away. Keep
        // comparing against the original crossing even after accepting a detour.
        let bike = RideRecorder(), original = ride(0)
        original.lit = true
        original.noBikeData = Blob.encode([at(500)])
        bike.loadProfile = { RiderProfile() }
        bike.load(route: original)
        var requests = 0
        bike.bikeReplan = { pins, _, lit in
            requests += 1
            assert(lit)
            var plan = RoutePlan()
            plan.polyline = [pins[0], at(500), at(1000)]
            plan.noBikeCrossings = [at(requests == 2 ? 520 : 540)]
            return plan
        }
        bike.follow(at(100).cl)
        for _ in 0..<3 { bike.follow(at(100, east: 100).cl) }
        while bike.rerouting { await Task.yield() }
        assert(requests == 1 && bike.rerouteBlockedReason != nil && bike.polyline.count == 2)
        bike.follow(at(100, east: 180).cl)
        assert(!bike.rerouting)
        bike.follow(at(100, east: 210).cl)
        while bike.rerouting { await Task.yield() }
        assert(requests == 2 && bike.rerouteBlockedReason == nil && bike.polyline.count == 3)
        bike.reroute(avoiding: [])
        while bike.rerouting { await Task.yield() }
        assert(requests == 3 && bike.rerouteFailure != nil, "a shared crossing cannot drift by 20 m per reroute")
        let road = NoBikeLine(kind: "expressway", name: "Test", pts: [at(510, east: -40), at(510, east: 40)])
        let slips = [NoBikeLine(kind: "expressway", name: "Test", pts: [at(500, east: -40), at(500, east: 40)]), road]
        let originalLeg = [at(490), at(505)], replacement = [at(450), at(490), at(500), at(520)]
        let accepted = NoBike.crossings(inOffSegments: [originalLeg], lines: slips)
        let proposed = NoBike.crossings(inOffSegments: [replacement], lines: slips)
        assert(!NoBike.sharedCrossings(proposed, accepted: accepted, lines: slips),
               "a connector starting on one slip road crosses another 10 m away")
        assert(!NoBike.sharedCrossings(proposed, accepted: accepted + [at(510, east: 35)], lines: slips),
               "a crossing of the second slip road elsewhere cannot cover this one")
        assert(NoBike.sharedCrossings(proposed, accepted: proposed, lines: slips))
        let path = NoBikeLine(kind: "nobike", name: "Test", pts: slips[0].pts)
        let warnings = NoBike.crossings(of: [at(490), at(520)], lines: [path, road])
        assert(!NoBike.sharedCrossings(warnings, accepted: [at(500)], lines: [path, road]),
               "a nearby accepted crossing cannot hide a new expressway")

        // The same for a walk re-plan.
        let r = RideRecorder(); r.startSensors = { _ in }; r.loadProfile = { RiderProfile() }
        var answer: CheckedContinuation<[Coord]?, Never>?
        r.walkReplan = { _, _ in await withCheckedContinuation { answer = $0 } }
        r.load(route: ride(0)); r.startWalking(); r.replanWalk(from: at(1100).cl, to: at(1300))
        while answer == nil { await Task.yield() }
        r.load(route: ride(5000)); r.startWalking()
        let line = r.polyline.map(\.latitude)
        answer?.resume(returning: [at(0), at(1300)])
        try? await Task.sleep(for: .milliseconds(20))
        assert(r.polyline.map(\.latitude) == line, "a late walk re-plan replaced the next ride's walk")
        print("Late reroutes check passed")
    }

    private static func selfCheckRecording() {
        let r = RideRecorder()
        r.startSensors = { _ in }
        r.loadProfile = { RiderProfile() }
        func point(_ north: Double, east: Double = 0) -> CLLocationCoordinate2D {
            .init(latitude: 1.3 + north / 111195, longitude: 103.8 + east / 111195)
        }
        func fix(_ seconds: Double, _ north: Double, east: Double = 0, accuracy: Double = 5, speed: Double = 5) {
            r.consume(CLLocation(coordinate: point(north, east: east), altitude: 10, horizontalAccuracy: accuracy,
                                 verticalAccuracy: 5, course: 0, speed: speed, timestamp: r.recordingSince + seconds))
        }
        r.polyline = [point(0), point(1000)]
        r.cumulative = Geo.cumulative(r.polyline)
        r.steps = [StoredStep(), StoredStep(maneuverOffset: 100), StoredStep(maneuverOffset: 1000)]
        r.resetProgress()
        assert(r.stepIndex == 1 && r.distanceToManeuver == 100)
        r.start()
        fix(-1, 500)
        fix(0, 0)
        fix(2, 10)
        fix(2, 400, speed: 30)
        fix(1, 500)
        fix(3, 600, accuracy: 100)
        assert(r.track.count == 2 && r.location?.latitude == point(10).latitude && r.maxSpeed == 5)
        fix(4, 20)
        assert(r.movingSeconds == 4 && abs(r.distance - 20) < 1)
        r.pause()
        fix(5, 200, speed: 50)
        assert(r.speed == 0 && r.track.count == 3)
        r.resume()
        // Simulate a minute away from the bike without waiting on the clock.
        r.recordingSince = r.startedAt + 64
        fix(-1, 350)
        fix(0, 500)
        fix(2, 510)
        assert(r.track.map(\.t) == [0, 2, 4, 64, 66] && r.movingSeconds == 6 && abs(r.distance - 30) < 1)
        fix(4, 50, east: 150)
        assert(r.stepIndex == 2 && abs(r.distanceAlong - 510) < 1 && r.snapped?.longitude == point(50, east: 150).longitude)
        fix(6, 50)
        assert(r.stepIndex == 1 && abs(r.distanceToManeuver - 50) < 1)
        r.reset()
        assert(r.location == nil && r.snapped == nil && r.distanceToManeuver == 0 && r.routeLength == 0)

        r.polyline = [point(0), point(250), point(0)]
        r.cumulative = Geo.cumulative(r.polyline)
        r.follow(point(122))
        assert(abs(r.distanceAlong - 122) < 1)
        r.follow(point(248))
        r.speed = 5
        for n in [242.0, 237, 232, 227, 222, 122] {
            r.follow(point(n), heading: 180)
            assert(!r.wrongWay, "the return leg is the right direction")
        }
        assert(abs(r.distanceAlong - 378) < 1 && abs(r.course - 180) < 1)
        r.reset()

        for spacing in [2.2, 2, 5] {
            for turn in [975.0, 1000] {
                r.polyline = [point(0), point(1000), point(0)]
                r.cumulative = Geo.cumulative(r.polyline)
                r.speed = max(2.2, spacing)
                r.follow(point(turn))
                for i in 1...8 {
                    r.follow(point(turn - Double(i) * spacing), heading: 180)
                    assert(!r.wrongWay, "a return at \(turn) m with \(spacing) m fixes triggered a warning at fix \(i)")
                }
                assert(r.distanceAlong > 1000)
                r.reset()
            }
            r.polyline = [point(0), point(1000), point(1000, east: 300), point(0, east: 300), point(0)]
            r.cumulative = Geo.cumulative(r.polyline)
            r.speed = max(2.2, spacing)
            r.follow(point(975))
            for i in 1...6 { r.follow(point(975 - Double(i) * spacing), heading: 180) }
            assert(r.wrongWay, "doubling back on a loop should still warn")
            r.reset()
        }

        r.polyline = [point(0), point(1000)]
        r.cumulative = Geo.cumulative(r.polyline)
        r.speed = 1
        for _ in 0..<5 { r.follow(point(300), heading: 180) }
        assert(!r.wrongWay)
        r.speed = 5
        for n in [295.0, 290, 285, 280] { r.follow(point(n), heading: 180) }
        assert(r.wrongWay)
        r.follow(point(285), heading: 0)
        assert(!r.wrongWay)
        r.reset()

        // The correct segment is outside the local window, 50 m beyond its end.
        r.polyline = (0...120).map { point(Double($0) * 5) }
        r.cumulative = Geo.cumulative(r.polyline)
        r.follow(point(450))
        assert(abs(r.distanceAlong - 450) < 1 && r.onRidingLine)
        r.resetProgress()
        r.follow(point(200, east: 100))
        assert(r.approachingRoute && !r.onRidingLine, "hide turn cues before joining the route")
    }

    private static func selfCheckAutoPause() {
        let r = RideRecorder()
        r.startSensors = { [unowned r] _ in r.task = Task { @MainActor in } }
        r.startSound = { _ in }
        r.stopSound = {}
        r.loadProfile = { RiderProfile() }
        r.start()
        let start = r.recordingSince
        func fix(_ seconds: Double, _ speed: Double, accuracy: Double = 5,
                 north: Double = 0, enabled: Bool = true) {
            let point = CLLocationCoordinate2D(latitude: 1.3 + north / 111195, longitude: 103.8)
            r.consume(CLLocation(coordinate: point, altitude: 5, horizontalAccuracy: accuracy,
                                 verticalAccuracy: 5, course: 0, speed: speed, timestamp: start + seconds),
                      autoPauseEnabled: enabled)
        }
        assert(r.gpsStatus(at: start) == "Waiting for GPS")
        fix(0, 0, enabled: false)
        fix(6, 0, enabled: false)
        assert(!r.autoPaused && r.track.count == 2)
        assert(r.gpsStatus(at: start + 6) == "GPS ±5 m" && r.gpsStatus(at: start + 17) == "Weak GPS")
        fix(7, 0)
        fix(11, 0, accuracy: 80)
        fix(10, 0)
        assert(r.gpsStatus(at: start + 11) == "Weak GPS")
        fix(12, 0)
        fix(16, 0.9)
        fix(17, 0)
        fix(21, 0)
        assert(!r.autoPaused, "weak fixes and creeping break the stop streak")
        let count = r.track.count
        let moving = r.movingSeconds
        fix(22, 0)
        assert(r.autoPaused && r.phase == .running)
        r.fallDetected()
        assert(r.fallPhase != .none)
        fix(23, 4, north: 30)
        fix(24, 0.9)
        fix(25, 4)
        fix(27, 4, accuracy: 35)
        let slowRide = 5.0 / 3.6
        fix(28, slowRide, north: 37)
        fix(29, slowRide, north: 38.5)
        assert(r.autoPaused && r.track.count == count && r.speed == 0 && r.maxSpeed < 4)
        fix(30, slowRide, north: 40)
        assert(!r.autoPaused, "two seconds at 5 km/h resumes recording")
        assert(r.distance == 0 && r.movingSeconds == moving && r.fallPhase != .none)
        r.imOK()
        fix(31, 4, north: 44)
        assert(abs(r.distance - 4) < 1 && r.movingSeconds == moving + 1)
        fix(32, 0)
        fix(37, 0)
        assert(r.autoPaused)
        guard let listener = r.task, !listener.isCancelled else { assertionFailure(); return }
        r.pause()
        assert(listener.isCancelled && r.task == nil && r.backgroundSession == nil)
        fix(38, 5)
        fix(41, 5)
        assert(r.phase == .paused && !r.autoPaused)
        r.resume()
        assert(r.task?.isCancelled == false)
        assert(r.phase == .running && !r.autoPaused && r.gpsStatus(at: .now) == "Waiting for GPS")
        r.reset()
    }

    private static func selfCheckPushing() {
        let r = RideRecorder()
        r.startSensors = { _ in }; r.loadProfile = { RiderProfile() }
        func at(_ n: Double) -> Coord { Coord(lat: 1.3 + n / 111195, lon: 103.8) }
        var plan = RoutePlan()
        plan.polyline = [at(0), at(400), at(600), at(2000)]
        plan.steps = [StoredStep(instruction: "Turn left", maneuverOffset: 550)]
        plan.distance = 2000; plan.bike = .pab; plan.footpathMeters = 200
        plan.walkSegments = [[at(400), at(600)]]
        r.load(route: Route.make(name: "Push", mode: .moderate, waypoints: plan.polyline, plan: plan))
        var exits = 0
        r.onWalkExit = { exits += 1 }
        r.start()
        var time = r.recordingSince
        func fix(_ n: Double, _ speed: Double, east: Double = 0, accuracy: Double = 5) {
            time += 1
            var point = at(n).cl
            point.longitude += east / 111195
            r.consume(CLLocation(coordinate: point, altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                                 course: 0, speed: speed, timestamp: time), autoPauseEnabled: false)
        }
        fix(200, 5)
        let before = r.remainingSeconds
        assert(abs(before - (1600 / 5.0 + 144)) < 1)
        for _ in 0..<60 { fix(200, 0) }
        assert(abs(r.remainingSeconds - before) <= 60)
        for n in 400...500 { fix(Double(n), 1.4) }
        let message = BannerMessage.pick(failure: nil, blocked: nil, walking: r.walkingThrough, hazard: nil, passing: nil)
        assert(message?.kind == .walking && message?.subtitle == nil && message?.headline == nil)
        assert(r.currentStep?.instruction == "Turn left" && abs(r.distanceToManeuver - 50) < 1)
        assert(abs(r.remainingSeconds - (1400 / 5.0 + 72)) < 1 && exits == 0)
        fix(500, 1.4, east: 35, accuracy: 40)
        assert(r.walkingThrough != nil && exits == 0 && r.rollingSpeed == 5, "a weak fix must not end pushing")
        fix(500, 0, east: 45, accuracy: 25)
        assert(r.walkingThrough == nil && exits == 1, "clear of the path even with steady 25 m accuracy")
        for n in 650...680 { fix(Double(n), 6) }
        assert(exits == 1 && abs(r.remainingSeconds - 220) < 1, "back to live pace with no pushing left")
        r.reset()
    }

    static func selfCheckState() {
        selfCheckPushing()
        selfCheckAutoPause()
        selfCheckRecording()
        let r = RideRecorder()

        r.rollingSpeed = 8
        r.lastRecorded = CLLocation(latitude: 1.3, longitude: 103.8)
        r.offRouteStreak = 2
        r.reset()
        assert(r.rollingSpeed == 0, "reset() left a stale rolling speed for the next ride")
        assert(r.lastRecorded == nil, "reset() left a stale GPS fix for the next ride")
        assert(r.offRouteStreak == 0, "reset() left a stale off-route streak for the next ride")

        r.plannedDuration = 1000
        var plan = RoutePlan()
        plan.polyline = [Coord(lat: 1.3, lon: 103.8), Coord(lat: 1.31, lon: 103.8)]
        plan.expected = 42
        // "Near the old line" sits ~120 m off: the planning corridor was 150 m before, so a reroute keeps it.
        r.sights = [Sight(name: "On the new line", lat: 1.305, lon: 103.8), Sight(name: "Near the old line", lat: 1.306, lon: 103.8011),
                    Sight(name: "Far away", lat: 1.305, lon: 103.9)]
        r.applyReroute(plan)
        assert(r.plannedDuration == 42, "applyReroute() did not refresh plannedDuration from the new plan")
        assert(r.sights.map(\.name) == ["On the new line", "Near the old line"] && r.sights[0].offsetAlong > 500,
               "a reroute must keep the sights on the new line, re-measured: \(r.sights.map(\.name))")
        // A place already passed doesn't pop up again on the new line.
        r.passedSights = [r.sights[0].id]
        r.applyReroute(plan)
        r.checkSights(at: r.sights[0].offsetAlong)
        assert(r.passingSight == nil, "a passed place must not pop up again after a reroute")

        // Kit learns once per kind of place per ride, however many cafés are skipped.
        var saved = RiderProfile()
        r.loadProfile = { saved }
        r.saveProfile = { saved = $0 }
        let cafe1 = Sight(name: "Café one", category: "cafe", lat: 1.3, lon: 103.8), cafe2 = Sight(name: "Café two", category: "cafe", lat: 1.3, lon: 103.8)
        r.kitVerdict(cafe1, stopped: false)
        r.kitVerdict(cafe2, stopped: false)
        r.kitVerdict(cafe1, stopped: false)
        assert(saved.weights["cafe"] == -0.25, "one step per kind per ride: \(saved.weights)")

        // A marked hazard warns on approach, clears once passed, and warns again next time.
        let pothole = Obstacle(kind: .pothole, at: .init(latitude: 1.3, longitude: 103.8))
        r.hazards = [pothole]
        let metre = 1 / 111_195.0
        r.checkHazards(at: .init(latitude: 1.3 - 400 * metre, longitude: 103.8))
        assert(r.nearHazard == nil, "400 m away is not near")
        r.checkHazards(at: .init(latitude: 1.3 - 100 * metre, longitude: 103.8))
        assert(r.nearHazard?.kind == .pothole && abs((r.nearHazard?.distance ?? 0) - 100) < 2, "100 m away must warn: \(String(describing: r.nearHazard))")
        assert(r.warnedHazards.count == 1, "announced once")
        r.checkHazards(at: .init(latitude: 1.3 + 300 * metre, longitude: 103.8))
        assert(r.nearHazard == nil && r.warnedHazards.isEmpty, "passed and clear must re-arm")
        r.checkHazards(at: .init(latitude: 1.3 + 50 * metre, longitude: 103.8))
        assert(r.nearHazard != nil && r.warnedHazards.count == 1, "coming back must warn again")
        // Hazards outlive a reroute and the next ride.
        r.applyReroute(plan)
        r.reset()
        assert(r.hazards.count == 1, "a reroute or a new ride forgot the marked hazards")

        // A new no-bike crossing is refused: the old line stays, the
        // banner says why, and the rider stays off route (no immediate second reroute).
        r.applyReroute(plan)
        let before = r.polyline
        r.offRoute = true
        var bad = RoutePlan()
        bad.polyline = [Coord(lat: 1.4, lon: 103.9), Coord(lat: 1.41, lon: 103.9)]
        bad.noBikeCrossings = [Coord(lat: 1.405, lon: 103.9)]
        assert(!r.applyReroute(bad), "applyReroute must report a refused plan, so rerouteAround can say so")
        assert(r.polyline.map(\.latitude) == before.map(\.latitude), "a reroute across a no-bike way replaced the line")
        assert(r.rerouteBlockedReason == "Turn back to your route when it’s safe.", "blocked reroute must say why")
        assert(r.offRoute, "a blocked reroute must not count as rejoining, or it would reroute again at once")
        bad.noBikeCrossings = []; bad.reversesOneWay = true
        assert(!r.applyReroute(bad), "never reroute against traffic")
        r.applyReroute(plan)
        assert(r.rerouteBlockedReason == nil, "a good reroute clears the reason")
    }
    #endif
}

/// The marked hazard the rider is closing on, for the navigation banner.
struct HazardAlert: Equatable {
    let kind: ObstacleKind
    let distance: Double
    let note: String
}

/// Spoken guidance the way Maps does it: a playback session in voice-prompt mode, active
/// only while Kit speaks, so it plays with the screen locked and in the background, ducks
/// music for the sentence, and hands the audio back afterwards. Without a session the
/// utterances queued up and only came out once the ride ended.
final class VoicePrompt: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
    }

    @MainActor func say(_ text: String) {
        AlarmSound.shared.speech = synth
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        let u = AVSpeechUtterance(string: text)
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
    }

    func stop() { synth.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { release(s) }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { release(s) }

    /// Last sentence done: un-duck the rider's music. A ringing alarm keeps its own session.
    nonisolated private func release(_ s: AVSpeechSynthesizer) {
        Task { @MainActor in
            guard !s.isSpeaking, !AlarmSound.shared.isPlaying else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
