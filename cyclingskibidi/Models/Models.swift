//
//  Models.swift
//  cyclingskibidi
//
//  SwiftData models stored on this device.
//

import Foundation
import SwiftData
import CoreLocation

// MARK: - Blob value types

/// A single point on a route. Stored inside a blob rather than as its own
/// @Model: a 90 km route is ~5000 points, so one blob avoids 5000 persistence
/// records per route.
nonisolated struct Coord: Codable, Hashable, Sendable {
    var lat: Double
    var lon: Double
    var alt: Double
    /// A waypoint on the route can stand in for a place whose centre is unreachable: that place's
    /// OSM id as a number (`stopNumber`). Not a String: planning copies millions of these, and that cost 25 %.
    var stopID: Int?

    /// "w692147571" as one number: the id, then which of node, way or relation it is.
    static func stopNumber(_ osmID: String?) -> Int? {
        guard let osmID, let kind = "nwr".firstIndex(of: osmID.first ?? " "), let id = Int(osmID.dropFirst()) else { return nil }
        return id * 3 + "nwr".distance(from: "nwr".startIndex, to: kind)
    }

    init(lat: Double, lon: Double, alt: Double = 0) {
        self.lat = lat; self.lon = lon; self.alt = alt
    }
    init(_ c: CLLocationCoordinate2D, alt: Double = 0) {
        lat = c.latitude; lon = c.longitude; self.alt = alt
    }
    var cl: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

/// One recorded GPS fix.
struct TrackPoint: Codable, Sendable {
    var lat: Double
    var lon: Double
    var alt: Double
    /// Seconds since the ride started.
    var t: Double
    /// Metres per second.
    var speed: Double

    var cl: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

extension Array where Element == Coord {
    nonisolated var coordinates: [CLLocationCoordinate2D] { map(\.cl) }
}

/// Codable <-> Data, so blobs are one line at the call site.
enum Blob {
    static func encode<T: Encodable>(_ value: T) -> Data? { try? JSONEncoder().encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data?) -> T? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - Enums

enum Difficulty: String, Codable, CaseIterable, Identifiable, Sendable {
    case easy = "Easy", medium = "Medium", hard = "Hard"
    var id: String { rawValue }

    /// Flat-equivalent effort: 10 m of climbing costs about 1 km of flat road.
    /// ponytail: fixed thresholds, swap for a rider-fitness model if the ratings
    /// ever feel wrong for a real user.
    static func rated(distanceMeters: Double, ascentMeters: Double) -> Difficulty {
        let score = distanceMeters / 1000 + ascentMeters / 10
        if score <= 12 { return .easy }
        if score <= 45 { return .medium }
        return .hard
    }

    var tint: String { self == .easy ? "green" : self == .medium ? "orange" : "red" }
}

enum RideMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fast = "Fast", moderate = "Moderate", leisure = "Leisure"
    var id: String { rawValue }

    func subtitle(for bike: BikeType, level: RiderLevel) -> String {
        let speed = Routing.speedKmh(self, bike, level).formatted(.number.precision(.fractionLength(0...1)))
        switch self {
        case .fast:     return "Fastest way there — roads allowed, higher risk. ~\(speed) km/h."
        case .moderate: return "A balance of speed and safety. ~\(speed) km/h."
        case .leisure:  return "Scenic and relaxed — connectors and sights. ~\(speed) km/h."
        }
    }

    /// Planning speed used to estimate route duration — not a target, just
    /// the assumption `Routing.plan` bakes into the ETA for this mode.
    nonisolated var planningSpeedKmh: Double {
        switch self {
        case .fast:     return 20
        case .moderate: return 18
        case .leisure:  return 12.5 // midpoint of the 10-15 km/h leisure range
        }
    }
    var symbol: String {
        switch self {
        case .fast:     return "bolt.fill"
        case .moderate: return "bicycle"
        case .leisure:  return "leaf.fill"
        }
    }

    static func selfCheck() {
        // Raw values round-trip (they are persisted in Route.modeRaw).
        for m in RideMode.allCases { assert(RideMode(rawValue: m.rawValue) == m) }
        // Unknown raw value falls back at the call site, never crashes.
        assert(RideMode(rawValue: "Nonsense") == nil)
        assert(RideMode.allCases.count == 3)
    }
}

enum ObstacleKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case pothole = "Pothole"
    case gravel = "Loose gravel"
    case roadworks = "Roadworks"
    case traffic = "Heavy traffic"
    case glass = "Glass / debris"
    case flooding = "Flooding"
    case closed = "Path closed"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .pothole:   return "circle.bottomhalf.filled"
        case .gravel:    return "aqi.medium"
        case .roadworks: return "cone.fill"
        case .traffic:   return "car.fill"
        case .glass:     return "exclamationmark.triangle.fill"
        case .flooding:  return "water.waves"
        case .closed:    return "xmark.octagon.fill"
        }
    }
}

enum RideSource: String, Codable, Sendable {
    case app = "cyclingskibidi"
    case garmin = "Garmin"
    case coros = "COROS"
    case wahoo = "Wahoo"
    case health = "Apple Health"
    case gpx = "GPX file"

    /// HealthKit hands us the writing app's name; map it onto a provider.
    static func from(sourceName: String) -> RideSource {
        let n = sourceName.lowercased()
        if n.contains("garmin") { return .garmin }
        if n.contains("coros")  { return .coros }
        if n.contains("wahoo")  { return .wahoo }
        if n.contains("cycling") { return .app }
        return .health
    }

    var symbol: String {
        switch self {
        case .app:    return "bicycle"
        case .garmin, .coros, .wahoo: return "applewatch.side.right"
        case .health: return "heart.fill"
        case .gpx:    return "doc.text"
        }
    }
}

// MARK: - Models

@Model
final class Route {
    var name: String = "Untitled route"
    var createdAt: Date = Date.now
    var difficultyRaw: String = Difficulty.easy.rawValue
    var modeRaw: String = RideMode.moderate.rawValue
    var distanceMeters: Double = 0
    /// Nil for routes saved before footpath timing.
    var footpathMeters: Double?
    /// Requested lit ways, even when the detour was too long. Nil on older routes means no.
    var lit: Bool?
    /// Routing engine's own estimate, in seconds.
    var expectedSeconds: Double = 0
    var ascentMeters: Double = 0
    var descentMeters: Double = 0
    /// The points the rider tapped.
    var waypointData: Data?
    /// The road-snapped line between them.
    var polylineData: Data?
    /// Straight fallback segments over the snap tolerance, as [[Coord]]. Nil for none or older saves.
    var fallbackData: Data?
    /// Turn list, as [StoredStep].
    var stepData: Data?
    /// Down-sampled elevation profile, as [Double] metres.
    var elevationData: Data?
    /// Leisure sights within a corridor of the line, as [Sight]. Filled once on
    /// the route brief and reused by the ride; nil until then.
    var sightData: Data?
    /// Where a straight leg crosses a no-bike way, as [Coord]; nil = none (and on older saves).
    var noBikeData: Data?
    /// Rest stops along the line, as [RestStop]; nil until the route brief finds them (and on older saves).
    var restStopData: Data?
    /// Direct (0) ↔ Scenic (1) for Leisure; nil on older saves, read as the midway default.
    var scenicRaw: Double?
    /// Built to ride now, not kept: hidden from Routes, listed under Statistics → Quick routes until saved.
    var isQuick: Bool = false
    /// The bike it was planned for (`BikeType`); nil = planned before bike types, read as a bicycle.
    var bikeRaw: String?
    var bike: BikeType { bikeRaw.flatMap(BikeType.init(rawValue:)) ?? .regular }
    /// Footpath stretches to push the bike along, as [[Coord]]; nil = none (and on older saves).
    var walkData: Data?
    var walkSegments: [[Coord]] { Blob.decode([[Coord]].self, walkData) ?? [] }
    /// Park and walk: the walk from the bike parking (where the line ends) to the place, as WalkLeg.
    /// nil = ride to the door (and on older saves).
    var walkLegData: Data?
    var walkLeg: WalkLeg? { Blob.decode(WalkLeg.self, walkLegData) }
    /// Each walked stretch as a walk-your-bike zone, so the brief lists it and the ride warns
    /// before it and pauses the moving time on it, as for a bundled no-cycling zone.
    var walkClosures: [Closure] { Self.walkClosures(walkSegments) }
    nonisolated static func walkClosures(_ segments: [[Coord]]) -> [Closure] {
        segments.compactMap { seg in
            guard let start = seg.first else { return nil }
            // ponytail: 15 m circles every 20 m along the stretch; fine for alarms, rough at its ends.
            let line = seg.map(\.cl), cum = Geo.cumulative(line), total = cum.last ?? 0
            let circles = stride(from: 0, through: total, by: 20).compactMap { d -> Closure.Circle? in
                guard let k = cum.lastIndex(where: { $0 <= d }) else { return nil }
                let n = min(k + 1, seg.count - 1), span = cum[n] - cum[k], t = span > 0 ? (d - cum[k]) / span : 0
                return Closure.Circle(lat: seg[k].lat + (seg[n].lat - seg[k].lat) * t, lon: seg[k].lon + (seg[n].lon - seg[k].lon) * t,
                                      radiusM: 15, coordSource: "route")
            }
            let id = String(format: "footpath-%.5f,%.5f", start.lat, start.lon)
            return Closure(id: id, name: "Footpath", circles: circles, starts: nil, validUntil: nil,
                           note: "Power-assisted bikes can't ride on footpaths. Push it here.", sourceUrl: "", kind: .noCycling)
        }
    }
    static let defaultScenic = 0.5
    var scenic: Double {
        get { scenicRaw ?? Self.defaultScenic }
        set { scenicRaw = newValue }
    }

    init(name: String = "Untitled route") {
        self.name = name
    }

    var difficulty: Difficulty {
        get { Difficulty(rawValue: difficultyRaw) ?? .easy }
        set { difficultyRaw = newValue.rawValue }
    }
    var mode: RideMode {
        get { RideMode(rawValue: modeRaw) ?? .moderate }
        set { modeRaw = newValue.rawValue }
    }
    var waypoints: [Coord] { Blob.decode([Coord].self, waypointData) ?? [] }
    var polyline: [Coord] { Blob.decode([Coord].self, polylineData) ?? [] }
    var steps: [StoredStep] { Blob.decode([StoredStep].self, stepData) ?? [] }
    var elevations: [Double] { Blob.decode([Double].self, elevationData) ?? [] }
    var sights: [Sight] { Blob.decode([Sight].self, sightData) ?? [] }
    var noBikeCrossings: [Coord] { Blob.decode([Coord].self, noBikeData) ?? [] }
    var restStops: [RestStop] { Blob.decode([RestStop].self, restStopData) ?? [] }

    var distanceKM: Double { distanceMeters / 1000 }
}

/// A hazard saved on this device for offline route briefs and navigation.
@Model
final class Obstacle {
    var kindRaw: String = ObstacleKind.pothole.rawValue
    var latitude: Double = 0
    var longitude: Double = 0
    var note: String = ""
    var reportedAt: Date = Date.now
    var confirmations: Int = 0
    /// "It's not there" taps on its alarm: a mark that keeps being wrong is worth clearing.
    var falseAlarms: Int = 0
    /// Last day the mark applies, Singapore time; nil = until the rider removes it.
    var expiresAt: Date? = nil

    init(kind: ObstacleKind, at c: CLLocationCoordinate2D, note: String = "") {
        kindRaw = kind.rawValue
        self.latitude = c.latitude
        self.longitude = c.longitude
        self.note = note
    }

    var kind: ObstacleKind { ObstacleKind(rawValue: kindRaw) ?? .pothole }
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    /// Still in force today: routes avoid it and rides warn about it.
    var isActive: Bool {
        guard let expiresAt else { return true }
        return Closures.marked(id: "", lat: 0, lon: 0, note: "", until: Closures.dayString(expiresAt)).isActive(on: Closures.now)
    }

    /// "Until 28 Nov", "Ended 20 Nov" or "Until you remove it".
    var expiryText: String { expiryText(style: .dateTime) }

    private func expiryText(style: Date.FormatStyle) -> String {
        guard let expiresAt else { return "Until you remove it" }
        var style = style
        style.calendar = Closures.sg
        style.timeZone = Closures.sg.timeZone
        let day = expiresAt.formatted(style.day().month(.abbreviated))
        return isActive ? "Until \(day)" : "Ended \(day)"
    }

    /// Stable identity for map pins and warnings.
    var pinID: String { "\(latitude),\(longitude),\(reportedAt.timeIntervalSince1970)" }

    /// A "Path closed" mark as a closure every route avoids; nil for other kinds.
    var asClosure: Closure? {
        kind == .closed ? Closures.marked(id: "\(reportedAt.timeIntervalSince1970)", lat: latitude, lon: longitude, note: note,
                                          until: expiresAt.map(Closures.dayString)) : nil
    }
}

#if DEBUG
extension Route {
    static func selfCheckWalkClosures() {
        let a = [Coord(lat: 1.353268, lon: 103.945287), Coord(lat: 1.3534, lon: 103.9453)]
        let b = [Coord(lat: 1.348207, lon: 103.949350), Coord(lat: 1.3483, lon: 103.9494)]
        let before = walkClosures([a, b]), after = walkClosures([b])
        assert(before[0].id != after[0].id, "a different footpath at the same index needs its own alarm")
        assert(before[1].id == after[0].id, "the same footpath keeps its alarm after a reroute")

        // RouteDetailView's `gone` relies on this.
        let context = ModelContext(try! ModelContainer(for: Route.self, configurations: .init(isStoredInMemoryOnly: true)))
        let route = Route(name: "x")
        context.insert(route); try! context.save()
        assert(route.modelContext != nil)
        context.delete(route); try! context.save()
        assert(route.modelContext == nil, "a deleted route must be recognisable")
    }
}

extension Obstacle {
    static func selfCheck() {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: Obstacle.self, configurations: configuration)
        let context = ModelContext(container)
        context.insert(Obstacle(kind: .flooding,
                                at: .init(latitude: 1.3496, longitude: 103.7494),
                                note: "ankle-deep"))
        try! context.save()

        let saved = try! ModelContext(container).fetch(FetchDescriptor<Obstacle>())
        assert(saved.count == 1, "a reported obstacle should survive a context reload")
        assert(saved[0].kind == .flooding && saved[0].note == "ankle-deep")

        // Expiry: the last day is inclusive; yesterday's mark is over; no date never ends.
        let today = Obstacle(kind: .closed, at: .init(latitude: 1.3, longitude: 103.8))
        today.expiresAt = Closures.now
        let past = Obstacle(kind: .closed, at: .init(latitude: 1.3, longitude: 103.8))
        past.expiresAt = Closures.sg.date(byAdding: .day, value: -1, to: Closures.now)
        let forever = Obstacle(kind: .closed, at: .init(latitude: 1.3, longitude: 103.8))
        assert(today.isActive && today.asClosure?.isActive(on: Closures.now) == true, "a mark ending today is still on")
        assert(!past.isActive && past.asClosure?.isActive(on: Closures.now) == false, "yesterday's mark must be over")
        assert(forever.isActive && forever.expiryText == "Until you remove it", "no date must never end")
        assert(past.expiryText.hasPrefix("Ended"), "ended text wrong: \(past.expiryText)")

        let utc = Date.FormatStyle(timeZone: TimeZone(secondsFromGMT: 0)!).day().month(.abbreviated)
        let midnight = Closures.day("2026-01-01")!
        today.expiresAt = midnight
        let noon = midnight.addingTimeInterval(12 * 3600)
        assert(today.expiryText(style: utc).hasSuffix(noon.formatted(utc)),
               "Singapore midnight must still show 1 January on a UTC phone")
    }
}
#endif

@Model
final class Ride {
    var startedAt: Date = Date.now
    var endedAt: Date = Date.now
    var distanceMeters: Double = 0
    /// Excludes time spent stopped at lights.
    var movingSeconds: Double = 0
    var ascentMeters: Double = 0
    var descentMeters: Double = 0
    var maxSpeed: Double = 0
    var sourceRaw: String = RideSource.app.rawValue
    var routeName: String = ""
    /// Set when this ride came from HealthKit / a file, so re-importing is a no-op.
    var externalID: String = ""
    /// [TrackPoint], JSON.
    var trackData: Data?

    init(startedAt: Date = .now, routeName: String = "", source: RideSource = .app) {
        self.startedAt = startedAt
        self.routeName = routeName
        self.sourceRaw = source.rawValue
    }

    var source: RideSource { RideSource(rawValue: sourceRaw) ?? .app }
    var track: [TrackPoint] { Blob.decode([TrackPoint].self, trackData) ?? [] }
    var distanceKM: Double { distanceMeters / 1000 }
    /// Metres per second.
    var averageSpeed: Double { movingSeconds > 0 ? distanceMeters / movingSeconds : 0 }
}

// MARK: - Formatting

extension String {
    /// A typed name without the spaces round it: one of only spaces is no name.
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum Fmt {
    static func km(_ metres: Double) -> String {
        if metres < 1000 { return "\(Int(metres.rounded())) m" }
        // A decimal matters at 3.2 km and is noise at 90 km.
        return metres < 10_000 ? String(format: "%.1f km", metres / 1000)
                               : "\(Int((metres / 1000).rounded())) km"
    }

    /// "1:05 H" for long rides, "15:00" for short ones — matches the board.
    static func duration(_ seconds: Double) -> String {
        let m = seconds > 0 ? max(1, Int((seconds / 60).rounded())) : 0
        return m >= 60 ? String(format: "%d h %02d", m / 60, m % 60) : "\(m) min"
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// m/s -> km/h.
    static func speed(_ mps: Double) -> String { String(format: "%.1f km/h", mps * 3.6) }

    static func eta(_ seconds: Double) -> String {
        Date.now.addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened)
    }
}
