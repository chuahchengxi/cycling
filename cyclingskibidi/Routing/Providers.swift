//
//  Providers.swift
//  cyclingskibidi
//
//  Pulling rides in from other head units.
//
//  Garmin and COROS both mirror every ride into Apple Health, including the GPS
//  route, so HealthKit is the import path: it needs no developer-program
//  approval, no OAuth, no API key, and it covers Wahoo, Peloton and the Watch
//  for free. GPX import is the escape hatch for anything that only exports files.
//

import Foundation
import HealthKit
import CoreLocation
import SwiftData

@MainActor
enum Providers {

    static let store = HKHealthStore()

    static var healthAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    #if DEBUG
    static func selfCheck() {
        let p = [TrackPoint(lat: 0, lon: 0, alt: 0, t: 0, speed: 5),
                 TrackPoint(lat: 0, lon: 0, alt: 0, t: 10, speed: 5),
                 TrackPoint(lat: 0, lon: 0, alt: 0, t: 70, speed: 5),   // a 60 s GPS gap
                 TrackPoint(lat: 0, lon: 0, alt: 0, t: 80, speed: 5),
                 TrackPoint(lat: 0, lon: 0, alt: 0, t: 90, speed: 0)]
        assert(movingTime(from: p) == 30, "moving time drops the GPS gap but keeps the interval up to the stop")

        let edge = Date(timeIntervalSinceReferenceDate: 36_000)
        let b = UUID(), c = UUID(), d = UUID()
        var seen = Set<UUID>()
        let newer = [(UUID(), edge.addingTimeInterval(120)), (UUID(), edge.addingTimeInterval(60))]
        let first = mergePage(newer + [(b, edge)], limit: 3, seen: &seen)
        // The 09:59–10:29 ride overlaps the 10:00 boundary. Only its start matters.
        let overlap = DateInterval(start: edge.addingTimeInterval(-60), duration: 1800)
        assert(first.end.map { edge < $0 && overlap.start < $0 && overlap.end > $0 } == true)
        let next = [(b, edge), (c, edge), (d, overlap.start)]
        let second = mergePage(next, limit: 3, seen: &seen)
        assert(second.indices == [1, 2], "keep the other ride with the same start and the overlapping ride")
        let repeated = mergePage(next, limit: 3, seen: &seen)
        assert(repeated.indices.isEmpty && repeated.end == nil, "stop on a full page of repeats")
    }
    #endif

    /// Sampled time actually moving (speed > 0.5 m/s, GPS gaps cut off) — the same
    /// rule the live recorder uses. Workout.duration includes stops at lights.
    static func movingTime(from points: [TrackPoint]) -> Double {
        guard points.count > 1 else { return 0 }
        var total = 0.0
        for i in 1..<points.count {
            let dt = points[i].t - points[i - 1].t
            guard dt > 0, dt < 30, max(points[i].speed, points[i - 1].speed) > 0.5 else { continue }
            total += dt
        }
        return total
    }

    static func requestAuthorization() async throws {
        guard healthAvailable else { return }
        let types: Set = [
            HKObjectType.workoutType(),
            HKSeriesType.workoutRoute(),
            HKQuantityType(.distanceCycling),
        ]
        try await store.requestAuthorization(toShare: [], read: types as Set<HKObjectType>)
    }

    /// HealthKit excludes the upper bound. Include the oldest start again so ties
    /// can span pages, and discard workouts already seen in this sync.
    private nonisolated static func mergePage(_ page: [(id: UUID, start: Date)], limit: Int,
                                              seen: inout Set<UUID>) -> (indices: [Int], end: Date?) {
        let indices = page.indices.filter { seen.insert(page[$0].id).inserted }
        guard !indices.isEmpty, page.count == limit, let oldest = page.last?.start else {
            return (indices, nil)
        }
        return (indices, Date(timeIntervalSinceReferenceDate: oldest.timeIntervalSinceReferenceDate.nextUp))
    }

    /// Imports every cycling workout not already stored. Returns how many were new.
    @discardableResult
    static func importRides(into context: ModelContext, limit: Int = 100) async throws -> Int {
        guard healthAvailable else { return 0 }
        try await requestAuthorization()

        // Page through the whole history: a single 100-workout batch left every
        // older ride out of "All" forever, because each sync re-skipped that batch.
        var workouts: [HKWorkout] = []
        var seen = Set<UUID>()
        var pageLimit = limit
        var end: Date?
        while true {
            let cycling = HKQuery.predicateForWorkouts(with: .cycling)
            let when = end.map { HKQuery.predicateForSamples(withStart: nil, end: $0, options: [.strictStartDate]) }
            let predicate = when.map { NSCompoundPredicate(andPredicateWithSubpredicates: [$0, cycling]) } ?? cycling
            let descriptor = HKSampleQueryDescriptor(
                predicates: [HKSamplePredicate.workout(predicate)],
                sortDescriptors: [SortDescriptor(\HKWorkout.startDate, order: .reverse)],
                limit: pageLimit)
            let batch: [HKWorkout] = try await descriptor.result(for: store)
            let page = mergePage(batch.map { ($0.uuid, $0.startDate) }, limit: pageLimit, seen: &seen)
            workouts.append(contentsOf: page.indices.map { batch[$0] })
            guard let next = page.end else { break }
            end = next
            // Make room for older rides even if the entire page shares one start.
            pageLimit = batch.first?.startDate == batch.last?.startDate ? pageLimit + limit : limit
        }

        let existing = Set((try? context.fetch(FetchDescriptor<Ride>()))?.map(\.externalID) ?? [])
        var imported = 0

        for workout in workouts {
            let key = workout.uuid.uuidString
            guard !existing.contains(key) else { continue }

            let source = RideSource.from(sourceName: workout.sourceRevision.source.name)
            let ride = Ride(startedAt: workout.startDate,
                            routeName: "\(source.rawValue) ride",
                            source: source)
            ride.externalID = key
            ride.endedAt = workout.endDate
            ride.movingSeconds = workout.duration
            ride.distanceMeters = workout.statistics(for: HKQuantityType(.distanceCycling))?
                .sumQuantity()?.doubleValue(for: .meter()) ?? 0

            let locations = try await locations(for: workout)
            if !locations.isEmpty {
                let t0 = locations[0].timestamp
                let track = locations.map {
                    TrackPoint(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude,
                               alt: $0.altitude, t: $0.timestamp.timeIntervalSince(t0),
                               speed: max(0, $0.speed))
                }
                ride.trackData = Blob.encode(track)
                let moving = Self.movingTime(from: track)
                if moving > 0 { ride.movingSeconds = moving }   // otherwise keep the workout duration
                ride.maxSpeed = locations.map { max(0, $0.speed) }.max() ?? 0
                if ride.distanceMeters == 0 {
                    ride.distanceMeters = zip(locations, locations.dropFirst())
                        .reduce(0) { $0 + $1.1.distance(from: $1.0) }
                }
                let climb = Geo.climb(Geo.smooth(locations.map(\.altitude)), threshold: 4)
                ride.ascentMeters = climb.up
                ride.descentMeters = climb.down
            }
            // The watch's barometer beats anything derived from GPS altitude.
            if let ascent = workout.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity {
                ride.ascentMeters = ascent.doubleValue(for: .meter())
            }

            context.insert(ride)
            imported += 1
        }
        if imported > 0 { try? context.save() }
        return imported
    }

    /// Recent cycling workouts, newest first — the source list for building a Route
    /// from a past ride. Does not import anything; read-only.
    static func recentCyclingWorkouts(limit: Int = 30) async throws -> [HKWorkout] {
        guard healthAvailable else { return [] }
        try await requestAuthorization()
        let descriptor = HKSampleQueryDescriptor(
            predicates: [HKSamplePredicate.workout(HKQuery.predicateForWorkouts(with: .cycling))],
            sortDescriptors: [SortDescriptor(\HKWorkout.startDate, order: .reverse)],
            limit: limit)
        return try await descriptor.result(for: store)
    }

    /// A workout's GPS trace, thinned to the handful of waypoints the router needs.
    static func waypoints(for workout: HKWorkout, max count: Int = 12) async throws -> [Coord] {
        let locs = try await locations(for: workout)
        let coords = locs.map(\.coordinate)
        return Geo.sample(coords, count: Swift.min(count, coords.count)).map { Coord($0) }
    }

    /// A workout's GPS trace, stitched back together from its route series.
    static func locations(for workout: HKWorkout) async throws -> [CLLocation] {
        let routeDescriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [HKSamplePredicate.workoutRoute(HKQuery.predicateForObjects(from: workout))],
            anchor: nil)
        let routes: [HKWorkoutRoute] = try await routeDescriptor.result(for: store).addedSamples

        var all: [CLLocation] = []
        for route in routes {
            all.append(contentsOf: try await locations(in: route))
        }
        return all.sorted { $0.timestamp < $1.timestamp }
    }

    /// HKWorkoutRouteQuery streams a long route in batches and only stops when
    /// it says `done`, so the continuation has to survive several callbacks.
    private static func locations(in route: HKWorkoutRoute) async throws -> [CLLocation] {
        try await withCheckedThrowingContinuation { continuation in
            var collected: [CLLocation] = []
            var finished = false
            let query = HKWorkoutRouteQuery(route: route) { _, batch, done, error in
                guard !finished else { return }
                if let error {
                    finished = true
                    continuation.resume(throwing: error)
                    return
                }
                collected.append(contentsOf: batch ?? [])
                if done {
                    finished = true
                    continuation.resume(returning: collected)
                }
            }
            store.execute(query)
        }
    }
}

// MARK: - GPX / TCX

/// Minimal GPX reader: track points for a recorded ride, route/waypoints for a
/// planned one. Handles the `<trkpt>`, `<rtept>` and `<wpt>` forms every head
/// unit exports.
/// ponytail: XML only. Garmin's raw `.fit` is a binary container and needs a
/// real parser — add one if riders start dropping .fit files in.
final class GPXParser: NSObject, XMLParserDelegate {
    private(set) var points: [TrackPoint] = []
    private(set) var name = ""

    private var priority = 0
    private var text = ""
    private var lat: Double?, lon: Double?
    private var ele = 0.0
    private var time: Date?
    private var firstTime: Date?
    private var inPoint = false
    private var readingName = false

    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ url: URL) throws -> GPXParser {
        // Files handed over by the document picker are security-scoped.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let parser = GPXParser()
        let xml = XMLParser(data: try Data(contentsOf: url))
        xml.delegate = parser
        guard xml.parse() else { throw xml.parserError ?? CocoaError(.fileReadCorruptFile) }
        if parser.name.isEmpty { parser.name = url.deletingPathExtension().lastPathComponent }
        return parser
    }

    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String] = [:]) {
        text = ""
        switch e {
        case "trkpt", "rtept", "wpt", "Trackpoint":
            inPoint = true
            lat = Double(attrs["lat"] ?? "")
            lon = Double(attrs["lon"] ?? "")
            ele = 0
            time = nil
        case "name" where !inPoint && name.isEmpty:
            readingName = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch e {
        case "ele", "AltitudeMeters": ele = Double(value) ?? 0
        case "time", "Time":
            time = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        case "LatitudeDegrees":  lat = Double(value)
        case "LongitudeDegrees": lon = Double(value)
        case "name" where readingName:
            name = value
            readingName = false
        case "trkpt", "rtept", "wpt", "Trackpoint":
            inPoint = false
            guard let lat, let lon, lat.isFinite, lon.isFinite,
                  (-90...90).contains(lat), (-180...180).contains(lon),
                  lat != 0 || lon != 0 else { return }
            // Keep only the best valid series seen so far, including its own time origin.
            let rank = e == "wpt" ? 1 : (e == "rtept" ? 2 : 3)
            guard rank >= priority else { return }
            if rank > priority {
                priority = rank
                points.removeAll()
                firstTime = nil
            }
            if firstTime == nil { firstTime = time }
            let offset = (time?.timeIntervalSince(firstTime ?? time ?? .now)) ?? Double(points.count)
            points.append(TrackPoint(lat: lat, lon: lon, alt: ele, t: offset, speed: 0))
        default: break
        }
        text = ""
    }

    /// Fills in the speeds GPX leaves out, then builds a Ride.
    func makeRide() -> Ride {
        let ride = Ride(startedAt: firstTime ?? .now, routeName: name, source: .gpx)
        ride.externalID = "gpx:\(name):\(points.first?.t ?? 0):\(points.count)"

        var filled = points
        var distance = 0.0
        for i in 1..<max(points.count, 1) {
            let a = CLLocation(latitude: filled[i - 1].lat, longitude: filled[i - 1].lon)
            let b = CLLocation(latitude: filled[i].lat, longitude: filled[i].lon)
            let d = b.distance(from: a)
            distance += d
            let dt = filled[i].t - filled[i - 1].t
            filled[i].speed = dt > 0 ? d / dt : 0
        }
        let climb = Geo.climb(Geo.smooth(filled.map(\.alt)), threshold: 4)
        ride.distanceMeters = distance
        ride.movingSeconds = Providers.movingTime(from: filled)
        ride.ascentMeters = climb.up
        ride.descentMeters = climb.down
        ride.maxSpeed = filled.map(\.speed).max() ?? 0
        ride.endedAt = ride.startedAt.addingTimeInterval(ride.movingSeconds)
        ride.trackData = Blob.encode(filled)
        return ride
    }

    /// The same file read as a plannable route: thinned to the waypoints the
    /// router actually needs rather than every logged fix.
    func makeWaypoints(max count: Int = 12) -> [Coord] {
        let coords = points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
        return Geo.sample(coords, count: Swift.min(count, coords.count)).map { Coord($0) }
    }

    #if DEBUG
    static func selfCheck() {
        func read(_ body: String) -> [TrackPoint] {
            let parser = GPXParser()
            let xml = XMLParser(data: Data("<gpx>\(body)</gpx>".utf8))
            xml.delegate = parser
            assert(xml.parse())
            return parser.points
        }
        let bad = """
            <trkpt lat="1e20" lon="103.8"/><trkpt lat="1.3" lon="nan"/>
            <trkpt lat="oops" lon="103.8"/><trkpt lat="1.3"/><trkpt lat="1.3" lon="181"/><trkpt lat="0" lon="0"/>
            """
        let landmarks = #"<wpt lat="1.2" lon="103.8"/><wpt lat="1.25" lon="103.8"/>"#
        let route = #"<rtept lat="1.28" lon="103.8"/>"#
        let track = """
            <trk><trkseg><trkpt lat="1.3" lon="103.8"><ele>12</ele></trkpt>
            <trkpt lat="1.31" lon="103.81"/></trkseg></trk>
            """
        assert(read(bad).isEmpty)
        assert(read(landmarks).map(\.lat) == [1.2, 1.25])
        assert(read(landmarks + route + bad).map(\.lat) == [1.28])
        let mixed = read(landmarks + route + track + landmarks)
        assert(mixed.map(\.lat) == [1.3, 1.31] && mixed.map(\.t) == [0, 1])
        let normal = read(track)
        assert(normal.map(\.lon) == [103.8, 103.81] && normal.first?.alt == 12)
        let tcx = "<Trackpoint><Position><LatitudeDegrees>1.3</LatitudeDegrees><LongitudeDegrees>103.8</LongitudeDegrees></Position></Trackpoint>"
        assert(read(route + tcx).map(\.lat) == [1.3])
    }
    #endif
}
