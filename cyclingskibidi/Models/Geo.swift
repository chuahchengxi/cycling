//
//  Geo.swift
//  cyclingskibidi
//
//  The navigation maths. This is the "Google Maps algorithm" part: snap the raw
//  GPS fix perpendicularly onto the route line, measure how far along the route
//  that lands, advance the turn list off that distance, and call the rider
//  off-route when the perpendicular offset stays large. Maneuver arrows are
//  classified from the turn angle between consecutive legs, the same way a
//  routing engine derives them, because MKRouteStep does not hand them over.
//
//  Geo.selfCheck() at the bottom is the runnable check for all of it.
//

import Foundation
import CoreLocation

// MARK: - Maneuvers

enum Maneuver: String, Codable, Sendable {
    case depart, arrive, straight
    case slightLeft, left, sharpLeft
    case slightRight, right, sharpRight
    case uTurn

    /// The arrow drawn in the guidance banner.
    var glyph: String {
        switch self {
        case .depart:      return "📍"
        case .arrive:      return "📍"
        case .straight:    return "↑"
        case .slightLeft:  return "↖"
        case .left:        return "↰"
        case .sharpLeft:   return "↙"
        case .slightRight: return "↗"
        case .right:       return "↱"
        case .sharpRight:  return "↘"
        case .uTurn:       return "⤺"
        }
    }

    var symbol: String {
        switch self {
        case .depart:      return "location.fill"
        case .arrive:      return "mappin.circle.fill"
        case .straight:    return "arrow.up"
        case .slightLeft:  return "arrow.up.left"
        case .left:        return "arrow.turn.up.left"
        case .sharpLeft:   return "arrow.down.left"
        case .slightRight: return "arrow.up.right"
        case .right:       return "arrow.turn.up.right"
        case .sharpRight:  return "arrow.down.right"
        case .uTurn:       return "arrow.uturn.left"
        }
    }

    /// MapKit never exposes a maneuver type, only the sentence it generated —
    /// but that sentence *is* the router's maneuver, and it knows things the
    /// geometry cannot (which side of a fork, a signalled junction). So read the
    /// wording first and fall back to the turn angle.
    /// ponytail: Apple's English phrasing only. Any other language falls through
    /// to geometry, which is right about left-vs-right and vague about degree.
    static func read(_ instruction: String) -> Maneuver? {
        let t = instruction.lowercased()
        if t.contains("u-turn") || t.contains("u turn") { return .uTurn }
        if t.contains("sharp left") { return .sharpLeft }
        if t.contains("sharp right") { return .sharpRight }
        for hint in ["slight left", "bear left", "keep left", "slide left", "veer left"] where t.contains(hint) {
            return .slightLeft
        }
        for hint in ["slight right", "bear right", "keep right", "slide right", "veer right"] where t.contains(hint) {
            return .slightRight
        }
        if t.contains("turn left") || t.contains("left onto") || t.contains("left on ") { return .left }
        if t.contains("turn right") || t.contains("right onto") || t.contains("right on ") { return .right }
        if t.contains("continue") || t.contains("straight") { return .straight }
        return nil
    }

    /// Signed turn angle in degrees, positive to the right.
    static func classify(turn deg: Double) -> Maneuver {
        let a = abs(deg)
        if a < 15  { return .straight }
        if a > 170 { return .uTurn }
        if deg > 0 {
            if a < 45  { return .slightRight }
            if a < 135 { return .right }
            return .sharpRight
        } else {
            if a < 45  { return .slightLeft }
            if a < 135 { return .left }
            return .sharpLeft
        }
    }
}

/// One turn, flattened for storage. Offsets are metres from the route start.
struct StoredStep: Codable, Identifiable, Sendable {
    var id: UUID = UUID()
    var instruction: String = ""
    /// Street the step travels along, when the routing engine names one.
    var road: String = ""
    /// How far the rider travels along this step after performing it.
    var distance: Double = 0
    /// Distance from the route start to where this instruction is carried out.
    ///
    /// A routing engine's step describes the turn that *begins* it — "turn right
    /// onto Portsdown Rd" is performed where that step's line starts, then
    /// followed for `distance`. Anchoring to the end instead announces every
    /// turn one street late.
    var maneuverOffset: Double = 0
    var maneuverRaw: String = Maneuver.straight.rawValue
    var lat: Double = 0
    var lon: Double = 0

    var maneuver: Maneuver { Maneuver(rawValue: maneuverRaw) ?? .straight }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

extension Array where Element == StoredStep {
    /// Index of the maneuver the rider is riding towards: the first one still
    /// ahead of them, or the arrival once they are past them all.
    ///
    /// Strictly ahead — a turn 1 m away is still the turn being announced, not
    /// one already taken.
    func upcomingIndex(at along: Double) -> Int {
        firstIndex { $0.maneuverOffset > along } ?? Swift.max(count - 1, 0)
    }
}

/// A leisure point of interest sitting near the route line, flattened for
/// storage. `offsetAlong` is metres from the route start at the sight's closest
/// approach — it orders the list and fires the pass-by card.
nonisolated struct Sight: Codable, Identifiable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    /// A places.json category ("park", "hawker"…); older saves hold an MKPointOfInterestCategory rawValue.
    var category: String = ""
    var lat: Double = 0
    var lon: Double = 0
    var offsetAlong: Double = 0
    var address: String = ""
    var phone: String = ""
    var url: String = ""
    /// places.json id ("n123", "w123", "r123") or a hand-added overlay key ("x-…"); nil on saves made before it existed.
    var osmID: String? = nil
    /// Kit's one line on why this place (from our data, or a grounded model note); nil on older saves.
    var note: String? = nil

    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

// MARK: - Geometry

enum Geo {
    static let earthRadius = 6_371_008.8

    nonisolated static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(la1) * cos(la2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadius * atan2(sqrt(h), sqrt(1 - h))
    }

    /// Flat local frame in metres, east/north of `origin`. Good to a centimetre
    /// over the few hundred metres a snap ever spans, and it turns the snap into
    /// plain 2D vector maths.
    nonisolated static func project(_ c: CLLocationCoordinate2D, origin: CLLocationCoordinate2D) -> (x: Double, y: Double) {
        let lat0 = origin.latitude * .pi / 180
        let x = (c.longitude - origin.longitude) * .pi / 180 * earthRadius * cos(lat0)
        let y = (c.latitude - origin.latitude) * .pi / 180 * earthRadius
        return (x, y)
    }

    /// Compass bearing in degrees, 0 = north, clockwise.
    nonisolated static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let la1 = a.latitude * .pi / 180, la2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(la2)
        let x = cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return deg < 0 ? deg + 360 : deg
    }

    /// Heading over the first `span` metres of a line.
    ///
    /// Routing polylines carry vertices a metre or two apart, and the bearing
    /// between one such pair is mostly GPS-grid noise. Measuring across a real
    /// baseline is what makes a turn angle mean anything.
    static func entryBearing(_ coords: [CLLocationCoordinate2D], span: Double = 20) -> Double? {
        guard let first = coords.first, coords.count >= 2 else { return nil }
        var travelled = 0.0
        for i in 1..<coords.count {
            let length = distance(coords[i - 1], coords[i])
            if length > 0, travelled + length >= span {
                let sample = interpolate(coords[i - 1], coords[i], (span - travelled) / length)
                return bearing(from: first, to: sample)
            }
            travelled += length
        }
        return bearing(from: first, to: coords[coords.count - 1])
    }

    /// Heading over the last `span` metres of a line.
    static func exitBearing(_ coords: [CLLocationCoordinate2D], span: Double = 20) -> Double? {
        guard let last = coords.last, coords.count >= 2 else { return nil }
        var travelled = 0.0
        for i in stride(from: coords.count - 2, through: 0, by: -1) {
            let length = distance(coords[i + 1], coords[i])
            if length > 0, travelled + length >= span {
                let sample = interpolate(coords[i + 1], coords[i], (span - travelled) / length)
                return bearing(from: sample, to: last)
            }
            travelled += length
        }
        return bearing(from: coords[0], to: last)
    }

    /// Difference between two bearings, folded into -180...180. Positive = right.
    nonisolated static func turn(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    /// Running distance to each vertex. `cumulative[i]` is the distance from the
    /// start of the line to `poly[i]`, so `cumulative.last` is the route length.
    nonisolated static func cumulative(_ poly: [CLLocationCoordinate2D]) -> [Double] {
        guard !poly.isEmpty else { return [] }
        var out = [0.0]
        out.reserveCapacity(poly.count)
        for i in 1..<poly.count { out.append(out[i - 1] + distance(poly[i - 1], poly[i])) }
        return out
    }

    nonisolated struct Snap: Sendable {
        /// Index of the segment the fix landed on.
        var index: Int
        /// Where along that segment, 0...1.
        var t: Double
        /// The fix pulled onto the line — this is what the map puck should show.
        var coordinate: CLLocationCoordinate2D
        /// Perpendicular offset from the line, in metres. Drives off-route.
        var lateral: Double
        /// Distance from the route start to the snapped point.
        var along: Double
        /// Direction of travel along the route at this point, in degrees.
        var course: Double
    }

    /// Pull `p` onto the polyline.
    ///
    /// Only segments `from ..< from + window` are considered, because a route
    /// that loops back on itself would otherwise snap a rider on lap two onto
    /// lap one. Callers pass the last matched segment as `from`; a full rescan
    /// is the caller's job when the result comes back far off the line.
    nonisolated static func snap(_ p: CLLocationCoordinate2D,
                     to poly: [CLLocationCoordinate2D],
                     cumulative cum: [Double],
                     from: Int = 0,
                     window: Int = .max) -> Snap? {
        guard poly.count >= 2, cum.count == poly.count else { return nil }
        let lower = Swift.max(0, Swift.min(from, poly.count - 2))
        let upper = window == .max ? poly.count - 1
                                   : Swift.min(poly.count - 1, lower + window)
        guard lower < upper else { return nil }

        var best: (i: Int, t: Double, lateral: Double)?
        for i in lower..<upper {
            let c = closest(p, a: poly[i], b: poly[i + 1])
            if best == nil || c.lateral < best!.lateral { best = (i, c.t, c.lateral) }
        }
        return best.map { snap(at: $0.i, t: $0.t, lateral: $0.lateral, poly, cum) }
    }

    /// The nearest point to `p` on segment a-b: how far along it (0...1), and how far away in metres.
    nonisolated private static func closest(_ p: CLLocationCoordinate2D, a: CLLocationCoordinate2D, b: CLLocationCoordinate2D) -> (t: Double, lateral: Double) {
        let ab = project(b, origin: a), ap = project(p, origin: a)
        let len2 = ab.x * ab.x + ab.y * ab.y
        let t = len2 > 0 ? Swift.max(0, Swift.min(1, (ap.x * ab.x + ap.y * ab.y) / len2)) : 0
        return (t, hypot(ap.x - ab.x * t, ap.y - ab.y * t))
    }

    nonisolated private static func snap(at i: Int, t: Double, lateral: Double, _ poly: [CLLocationCoordinate2D], _ cum: [Double]) -> Snap {
        let a = poly[i], b = poly[i + 1]
        return Snap(index: i, t: t,
                    coordinate: .init(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                      longitude: a.longitude + (b.longitude - a.longitude) * t),
                    lateral: lateral, along: cum[i] + (cum[i + 1] - cum[i]) * t, course: bearing(from: a, to: b))
    }

    /// Every place the line comes nearest to `p`: one per pass, so both legs of an out-and-back count.
    /// Only segments that reach into `range` (metres along the line), and only within `lateral`; on a
    /// long segment the point itself can lie outside the range.
    nonisolated static func passes(_ p: CLLocationCoordinate2D, of poly: [CLLocationCoordinate2D], cumulative cum: [Double],
                                   in range: ClosedRange<Double> = 0...(.infinity), lateral limit: Double) -> [Snap] {
        guard poly.count >= 2, cum.count == poly.count else { return [] }
        var found: [Snap] = [], last = Double.infinity, low: (i: Int, t: Double, lateral: Double)?
        func close() { if let l = low, l.lateral <= limit { found.append(snap(at: l.i, t: l.t, lateral: l.lateral, poly, cum)) }; low = nil }
        for i in 0..<(poly.count - 1) where cum[i + 1] > cum[i] && cum[i + 1] >= range.lowerBound && cum[i] <= range.upperBound {
            let c = closest(p, a: poly[i], b: poly[i + 1])
            if c.lateral < last - 0.01 { low = (i, c.t, c.lateral) }   // 1 cm: the shared corner measures the same from both sides
            last = c.t < 1 ? distance(p, poly[i + 1]) : c.lateral
            if last > c.lateral { close() }
        }
        close()
        return found
    }

    /// Coordinate at `metres` along the line, for placing maneuver pins.
    nonisolated static func point(at metres: Double, on poly: [CLLocationCoordinate2D], cumulative cum: [Double]) -> CLLocationCoordinate2D? {
        guard let last = cum.last, !poly.isEmpty else { return nil }
        if metres <= 0 { return poly.first }
        if metres >= last { return poly.last }
        var i = 0
        while i + 1 < cum.count && cum[i + 1] < metres { i += 1 }
        let span = cum[i + 1] - cum[i]
        let t = span > 0 ? (metres - cum[i]) / span : 0
        return interpolate(poly[i], poly[i + 1], t)
    }

    private nonisolated static func interpolate(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ t: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                               longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    /// Ascent and descent from an altitude series.
    ///
    /// The threshold is the whole trick: barometric and GPS altitude both
    /// wander by a metre or two standing still, and summing every wobble
    /// invents hundreds of metres of climbing on a flat ride. Only count a
    /// direction change once it has been sustained.
    /// ponytail: fixed 3 m gate, the same number Strava-style trackers use.
    /// Make it a setting if a user's barometer is noisier than that.
    static func climb(_ altitudes: [Double], threshold: Double = 3) -> (up: Double, down: Double) {
        guard altitudes.count > 1 else { return (0, 0) }
        var up = 0.0, down = 0.0
        var anchor = altitudes[0]
        for alt in altitudes.dropFirst() {
            let d = alt - anchor
            if d >= threshold { up += d; anchor = alt }
            else if d <= -threshold { down -= d; anchor = alt }
        }
        return (up, down)
    }

    /// Moving average before `climb`: raw GPS altitude wanders by metres even while
    /// standing still, so a 3 m gate on unfiltered fixes invents a flat ride's climb.
    static func smooth(_ altitudes: [Double], window: Int = 5) -> [Double] {
        guard window > 1, altitudes.count > window else { return altitudes }
        let half = window / 2
        return altitudes.indices.map { i in
            let lo = max(0, i - half), hi = min(altitudes.count - 1, i + half)
            return (lo...hi).reduce(0) { $0 + altitudes[$1] } / Double(hi - lo + 1)
        }
    }

    /// Evenly spaced sample of a line, for elevation lookups and graphs.
    nonisolated static func sample(_ poly: [CLLocationCoordinate2D], count: Int) -> [CLLocationCoordinate2D] {
        guard poly.count > count, count > 1 else { return poly }
        let cum = cumulative(poly)
        guard let total = cum.last, total > 0 else { return poly }
        return (0..<count).compactMap { point(at: total * Double($0) / Double(count - 1), on: poly, cumulative: cum) }
    }
}

// MARK: - Self check

extension Geo {
    /// Runnable check for everything above. Called from the app's init in DEBUG.
    static func selfCheck() {
        // Known distance: 1 degree of latitude is ~111.2 km.
        let d = distance(.init(latitude: 1.30, longitude: 103.80),
                         .init(latitude: 1.31, longitude: 103.80))
        assert(abs(d - 1111.9) < 2, "haversine off: \(d)")
        let flat = (0..<40).map { $0 % 2 == 0 ? 9.5 : 13.5 }   // a flat ride with ±4 m GPS jitter
        assert(climb(flat).up > 20 && climb(smooth(flat)).up < 1, "smoothing must remove invented climb")

        // A due-east line, and a fix 20 m north of its midpoint.
        let a = CLLocationCoordinate2D(latitude: 1.30, longitude: 103.80)
        let b = CLLocationCoordinate2D(latitude: 1.30, longitude: 103.81)
        let poly = [a, b]
        let cum = cumulative(poly)
        let north = CLLocationCoordinate2D(latitude: 1.30 + 20 / 111_195.0, longitude: 103.805)
        guard let s = snap(north, to: poly, cumulative: cum) else { assertionFailure("snap failed"); return }
        assert(abs(s.lateral - 20) < 0.5, "lateral off: \(s.lateral)")
        assert(abs(s.along - cum[1] / 2) < 1, "along off: \(s.along)")
        assert(abs(turn(from: 0, to: s.course) - 90) < 0.5, "east bearing off: \(s.course)")

        // Clamping: a fix past the end of the line snaps to the end, not beyond.
        let past = CLLocationCoordinate2D(latitude: 1.30, longitude: 103.82)
        let sp = snap(past, to: poly, cumulative: cum)!
        assert(abs(sp.t - 1) < 1e-9 && abs(sp.along - cum[1]) < 0.01, "no clamp at end")

        // Bearing over a baseline ignores a jittery first pair. This line
        // wobbles one metre west, then runs 100 m due east.
        let jitter = [
            CLLocationCoordinate2D(latitude: 1.30, longitude: 103.80),
            CLLocationCoordinate2D(latitude: 1.30, longitude: 103.79999),
            CLLocationCoordinate2D(latitude: 1.30, longitude: 103.80090),
        ]
        let entry = entryBearing(jitter, span: 20)!
        assert(abs(turn(from: 90, to: entry)) < 5, "entry bearing followed the jitter: \(entry)")

        // Go 10 m east, then 20 m north before bending west at 30 m.
        // Sampling at 20 m gives equal east and north components.
        let bend = [a, CLLocationCoordinate2D(latitude: 1.30, longitude: 103.80009),
                    CLLocationCoordinate2D(latitude: 1.30018, longitude: 103.80009),
                    CLLocationCoordinate2D(latitude: 1.30018, longitude: 103.799)]
        assert(abs(entryBearing(bend)! - 45) < 1, "entry sampled the second bend")
        assert(abs(exitBearing(Array(bend.reversed()))! - 225) < 1, "exit sampled the second bend")

        // The wording wins where it is unambiguous, geometry covers the rest.
        assert(Maneuver.read("Cross Portsdown Rd and bear left") == .slightLeft)
        assert(Maneuver.read("Turn right onto Ayer Rajah Ave") == .right)
        assert(Maneuver.read("Make a U-turn") == .uTurn)
        assert(Maneuver.read("Slide right") == .slightRight)
        assert(Maneuver.read("Prendre à gauche") == nil, "unknown wording must fall through")

        // Turn folding across north, and the arrow it produces.
        assert(abs(turn(from: 350, to: 10) - 20) < 1e-9, "turn should fold to +20")
        assert(Maneuver.classify(turn: 20) == .slightRight)
        assert(Maneuver.classify(turn: -90) == .left)
        assert(Maneuver.classify(turn: 179) == .uTurn)
        assert(Maneuver.classify(turn: 5) == .straight)

        // Climb ignores noise, counts the real hill.
        assert(climb([10, 11, 10, 11, 10]).up == 0, "noise counted as ascent")
        let hill = climb([0, 20, 5])
        assert(hill.up == 20 && hill.down == 15, "hill wrong: \(hill)")

        // point(at:) is the inverse of the cumulative table.
        let mid = point(at: cum[1] / 2, on: poly, cumulative: cum)!
        assert(abs(mid.longitude - 103.805) < 1e-6, "point(at:) off")

        // Step advancement. Depart at 0, turn at 300, turn at 900, arrive at 1500.
        let steps = [0.0, 300, 900, 1500].map {
            StoredStep(distance: 0, maneuverOffset: $0)
        }
        // Rolling off the line, the first turn is still ahead — never the depart.
        assert(steps.upcomingIndex(at: 0) == 1, "should point at the first turn")
        // Still announcing the turn right up to the junction.
        assert(steps.upcomingIndex(at: 299) == 1, "turn dropped a metre early")
        // And moving on once it is behind them.
        assert(steps.upcomingIndex(at: 301) == 2, "turn not counted as taken")
        assert(steps.upcomingIndex(at: 901) == 3, "should be riding to the arrival")
        // Past the end it sticks on the arrival rather than running off the array.
        assert(steps.upcomingIndex(at: 9999) == 3, "index escaped the step list")
        LineFollower.selfCheck()
    }
}

/// Which part of the line the rider is on, fix by fix. Where a route passes close to itself, the
/// nearest line is often the wrong leg once GPS is a few metres out, so this weighs how far a match is
/// from the fix against how far along the line it is from where the rider should be.
nonisolated struct LineFollower {
    enum Match { case on(Geo.Snap), unsure, off }

    // ponytail: hand-set for 1 Hz phone GPS in simulated rides; retune on recorded real rides.
    /// Further from the line than this is off the route.
    static let tolerance = 40.0
    /// Slack on top of the distance really moved, for GPS error and bends between fixes.
    static let slack = 30.0
    /// Another leg must be this much nearer than the one being followed before it's considered.
    static let clearlyNearer = 15.0
    /// Fixes in a row that must agree before jumping to a far part of the line.
    static let agreeing = 12
    /// Movement along the line that GPS error alone doesn't explain.
    static let clearMove = 10.0
    /// Turning round this far before the line does still counts as the turnaround.
    static let earlyTurn = 40.0

    /// The furthest along the line so far, on this leg.
    private var peak = 0.0
    private var lastMatch: CLLocationCoordinate2D?
    private var firstAmbiguousFix: CLLocationCoordinate2D?
    private var far: (at: CLLocationCoordinate2D, along: Double, start: Double, count: Int)?

    mutating func match(_ fix: CLLocationCoordinate2D, accuracy: Double = 5, along: Double,
                        line: [CLLocationCoordinate2D], cumulative cum: [Double], restoring: Bool = false,
                        course: Double? = nil, waited: Double = 0) -> Match {
        func passes(_ range: ClosedRange<Double>) -> [Geo.Snap] { Geo.passes(fix, of: line, cumulative: cum, in: range, lateral: Self.tolerance) }
        let clear = max(Self.clearlyNearer, accuracy)

        // Near: no further along than the rider has really moved. Before the first match, anywhere.
        let moved = lastMatch.map { Geo.distance($0, fix) } ?? 0
        let reach = lastMatch == nil ? .infinity : moved + max(Self.slack, 2 * accuracy)
        func cost(_ s: Geo.Snap) -> Double { s.lateral + abs(s.along - along - moved) / 2 }
        let candidates = passes(max(0, along - reach)...(along + reach))
        var near = candidates.min { cost($0) < cost($1) }
        // Across a restart the distance travelled is unknown. Among equally plausible legs
        // take the first one ahead, allowing for a little GPS drift at the saved position.
        if restoring, let closest = candidates.map(\.lateral).min() {
            let plausible = candidates.filter { $0.lateral <= closest + clear }
            let ahead = plausible.filter { $0.along >= along - clear }
            near = ahead.first ?? plausible.last
            if ahead.count > 1 {
                var direction = course
                if direction == nil, let firstAmbiguousFix, Geo.distance(firstAmbiguousFix, fix) >= 5 {
                    direction = Geo.bearing(from: firstAmbiguousFix, to: fix)
                }
                if let direction {
                    near = ahead.min { abs(Geo.turn(from: direction, to: $0.course)) < abs(Geo.turn(from: direction, to: $1.course)) }
                } else if waited < 15 {
                    if firstAmbiguousFix == nil { firstAmbiguousFix = fix }
                    return .unsure
                }
            }
        }

        // Going backwards just before the line itself turns round: that's the way back, not doubling back.
        let furthest = 2 * peak - (near?.along ?? peak) + 2 * Self.earlyTurn
        if let n = near, n.along < peak - Self.clearMove,
           let back = passes(peak...furthest).filter({ $0.along > peak && $0.along <= furthest && $0.lateral <= n.lateral + clear })
            .min(by: { $0.lateral < $1.lateral }) { near = back; peak = back.along }

        if let near {
            peak = max(peak, near.along)
            lastMatch = fix
            if near.lateral <= clear { far = nil; return .on(near) }
        }

        // Far: skipped ahead, or restarted mid-route. One fix is never enough; a run that agrees, and
        // moves forward along that part, is. (Backwards is most likely the other leg of an out-and-back.)
        var others = passes(0...(.infinity)).filter { abs($0.along - along) > reach && $0.lateral + clear < near?.lateral ?? .infinity }
        if let far {
            let same = others.filter { abs($0.along - far.along) <= Geo.distance(far.at, fix) + Self.slack }
            if same.isEmpty { self.far = nil } else { others = same }
        }
        guard let s = others.min(by: { $0.lateral < $1.lateral }) else {
            far = nil
            return near.map { .on($0) } ?? .off
        }
        let run = (fix, s.along, start: far?.start ?? s.along, count: (far?.count ?? 0) + 1)
        far = run
        if run.count >= Self.agreeing, s.along - run.start >= Self.clearMove || (near == nil && run.count >= 2 * Self.agreeing) {
            lastMatch = fix; far = nil; peak = s.along
            return .on(s)
        }
        return near.map { .on($0) } ?? .unsure
    }

    /// Locate each remaining pin in order, including repeat visits on a return leg.
    /// Keep the destination even when the rider has already reached it.
    static func dropPassedPins(_ pins: inout [Coord], from saved: Double, to matched: Double,
                               line: [CLLocationCoordinate2D], cumulative cum: [Double]) {
        var cursor = saved
        while pins.count > 1 {
            let passes = Geo.passes(pins[0].cl, of: line, cumulative: cum, lateral: .infinity)
            guard let nearest = passes.min(by: { $0.lateral < $1.lateral }) else { break }
            let pin = passes.first { $0.along >= cursor && $0.lateral <= nearest.lateral + 1 } ?? nearest
            guard pin.along < matched else { break }
            cursor = pin.along + 1
            pins.removeFirst()
        }
    }
}

nonisolated extension LineFollower {
    static func selfCheck() {
        func at(_ north: Double, _ east: Double = 0) -> CLLocationCoordinate2D { .init(latitude: 1.3 + north / 111_195, longitude: 103.8 + east / 111_195) }
        /// Rides `fixes` along `line` and returns the distance along it after each one.
        func ride(_ line: [CLLocationCoordinate2D], _ fixes: [CLLocationCoordinate2D]) -> [Double] {
            let cum = Geo.cumulative(line)
            var f = LineFollower(), along = 0.0
            return fixes.map { if case .on(let s) = f.match($0, along: along, line: line, cumulative: cum) { along = s.along }; return along }
        }
        func every(_ step: Double, _ from: Double, _ to: Double) -> [Double] { Array(stride(from: from, through: to, by: from < to ? step : -step)) }

        // Out 1 km and back on the same path, turning round before the end.
        let outBack = [at(0), at(1000), at(0)]
        let cum = Geo.cumulative(outBack)
        var returning = LineFollower()
        guard case .unsure = returning.match(at(756), along: 600, line: outBack, cumulative: cum, restoring: true),
              case .on(let home) = returning.match(at(750), along: 600, line: outBack, cumulative: cum, restoring: true),
              abs(home.along - 1250) < 1 else { assertionFailure("wait for movement on the return leg"); return }
        for (saved, expected) in [(100.0, 400.0), (600, 1600)] {
            var follower = LineFollower()
            guard case .on(let s) = follower.match(at(400), along: saved, line: outBack, cumulative: cum, restoring: true, waited: 15)
            else { assertionFailure("resume after the deadline"); return }
            assert(abs(s.along - expected) < 1, "resume on the first leg ahead")
        }
        var pins = [Coord(at(300)), Coord(at(1000)), Coord(at(300)), Coord(at(0))]
        dropPassedPins(&pins, from: 100, to: 1600, line: outBack, cumulative: cum)
        assert(pins == [Coord(at(300)), Coord(at(0))], "keep the return visit and the finish")
        assert(Geo.passes(at(400, 3), of: outBack, cumulative: Geo.cumulative(outBack), lateral: 25).map { $0.along.rounded() } == [400, 1600], "one pass per leg")
        for (early, step) in [0.0, 8, 15, 30].flatMap({ e in [3.0, 5, 8].map { (e, $0) } }) {
            let end = ride(outBack, (every(step, 0, 1000 - early) + every(step, 1000 - early, 500)).map { at($0) }).last!
            assert(abs(end - 1500) < 10, "turned \(early) m early, fixes every \(step) m: \(end)")
        }
        // GPS lost for 25 m either side of the turn.
        assert(abs(ride(outBack, (every(5, 0, 975) + every(5, 975, 500)).map { at($0) }).last! - 1500) < 10, "GPS gap across the turn")
        // Really doubling back mid-leg, well short of the end, stays on the way out.
        assert(abs(ride(outBack, (every(5, 0, 600) + every(5, 600, 300)).map { at($0) }).last! - 300) < 10, "a real mid-leg reversal")
        assert(abs(ride(outBack, (every(5, 0, 600) + every(5, 600, 100)).map { at($0) }).last! - 100) < 10, "a long mid-leg reversal")

        // Up one side of a road, back down the other, 8 m apart, with 6 m of wandering GPS error.
        let road = [at(0), at(1000), at(1000, 8), at(0, 8)]
        var seed: UInt64 = 7
        func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (Double(seed >> 33) / Double(UInt32.max >> 1) - 0.5) * 3.46 }   // spread 1
        for _ in 0..<20 {
            var n = 0.0, e = 0.0
            let truth = every(5, 0, 1995)
            let got = ride(road, truth.map { m in
                n = 0.98 * n + 0.85 * noise(); e = 0.98 * e + 0.85 * noise()   // about 4.3 m each way
                return m <= 1000 ? at(m + n, e) : at(2008 - m + n, 8 + e)
            })
            let worst = zip(truth, got).map { abs($0 - $1) }.max()!
            assert(worst < 100, "parallel legs mixed up: \(worst) m")
        }

        // A real shortcut: a loop 1 km up, 300 m over and back down, cut across at 400 m.
        let loop = [at(0), at(1000), at(1000, 300), at(0, 300)]
        let cut = every(5, 0, 400).map { at($0) } + every(5, 0, 300).map { at(400, $0) }
        let short = ride(loop, cut + every(5, 400, 200).map { at($0, 300) })
        assert(abs(short.last! - 2100) < 10, "a shortcut must catch up: \(short.last!)")
        assert(short[cut.count - 10] < 500, "and not before the rider is there")
        // One wild fix on the far side changes nothing.
        assert(abs(ride(loop, every(5, 0, 400).map { at($0) } + [at(400, 300), at(405)]).last! - 405) < 10, "one bad fix jumped")
    }
}
