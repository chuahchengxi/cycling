//
//  Sun.swift
//  cyclingskibidi
//
//  Offline sunrise/sunset: NOAA solar equations computed on the phone.
//

import Foundation

/// NOAA solar equations, computed on the phone. Times are absolute `Date`s (UTC inside),
/// so the phone's own time zone never matters; display them with `Closures.sg`.
nonisolated enum Sun {
    private static let d2r = Double.pi / 180

    /// Julian day at 00:00 UTC of a Gregorian date (integer parts are Int division).
    private static func julianDay(_ y: Int, _ m: Int, _ d: Int) -> Double {
        let a = (14 - m) / 12, yy = y + 4800 - a, mm = m + 12 * a - 3
        let days: Int = d + (153 * mm + 2) / 5 + 365 * yy
        let leaps: Int = yy / 4 - yy / 100 + yy / 400
        return Double(days + leaps - 32045) - 0.5
    }

    /// Solar noon in UTC minutes, plus rise/set minutes; nil when the sun never sets/rises.
    private static func times(on day: Date, at c: Coord) -> (rise: Double, set: Double)? {
        let p = Closures.sg.dateComponents([.year, .month, .day], from: day)
        let t = (julianDay(p.year!, p.month!, p.day!) - 2451545.0) / 36525.0
        let l0 = (280.46646 + t * (36000.76983 + t * 0.0003032)) * d2r
        let m = (357.52911 + t * (35999.05029 - 0.0001537 * t)) * d2r
        let e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let c1 = sin(m) * (1.914602 - t * (0.004817 + 0.000014 * t))
               + sin(2 * m) * (0.019993 - 0.000101 * t) + sin(3 * m) * 0.000289
        let omega = (23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60) * d2r
        let obliq = omega + 0.00256 * cos((125.04 - 1934.136 * t) * d2r)
        let dec = asin(sin(obliq) * sin(l0 + c1 * d2r - (0.00569 + 0.00478 * sin((125.04 - 1934.136 * t) * d2r)) * d2r))
        let y = tan(obliq / 2) * tan(obliq / 2)
        let eq = 4 / d2r * (y * sin(2 * l0) - 2 * e * sin(m) + 4 * e * y * sin(m) * cos(2 * l0)
                            - 0.5 * y * y * sin(4 * l0) - 1.25 * e * e * sin(2 * m))
        let lat = c.lat * d2r
        let cosH = cos(90.833 * d2r) / (cos(lat) * cos(dec)) - tan(lat) * tan(dec)
        guard cosH >= -1, cosH <= 1 else { return nil }  // polar day/night
        let ha = acos(cosH) / d2r, noon = 720 - 4 * c.lon - eq
        return (noon - 4 * ha, noon + 4 * ha)
    }

    /// Absolute UTC instant; the calendar day is the SG day containing `day`.
    private static func date(on day: Date, at c: Coord, setting: Bool) -> Date? {
        guard let t = times(on: day, at: c) else { return nil }
        let p = Closures.sg.dateComponents([.year, .month, .day], from: day)
        var utc = DateComponents()
        utc.timeZone = TimeZone(secondsFromGMT: 0)
        utc.year = p.year; utc.month = p.month; utc.day = p.day
        let midnight = Calendar(identifier: .gregorian).date(from: utc)!
        return midnight.addingTimeInterval((setting ? t.set : t.rise) * 60)
    }

    static func sunrise(on day: Date, at c: Coord) -> Date? { date(on: day, at: c, setting: false) }
    static func sunset(on day: Date, at c: Coord) -> Date? { date(on: day, at: c, setting: true) }

    static func selfCheck() {
        let sg = Closures.sg, sing = Coord(lat: 1.3521, lon: 103.8198)
        func minutes(_ d: Date?) -> Int {
            guard let d else { return -1 }
            let p = sg.dateComponents([.hour, .minute], from: d)
            return p.hour! * 60 + p.minute!
        }
        let jun = Closures.day("2026-06-21")!, nov = Closures.day("2026-11-30")!
        let junSet = sunset(on: jun, at: sing), novSet = sunset(on: nov, at: sing)
        assert(abs(minutes(junSet) - 19 * 60 - 10) <= 5, "June sunset: \(minutes(junSet))")
        assert(abs(minutes(novSet) - 19 * 60) <= 8, "Nov sunset: \(minutes(novSet))")
        assert(sunrise(on: jun, at: sing)! < junSet!, "sunrise must precede sunset")
        assert(sunrise(on: nov, at: sing)! < novSet!, "sunrise must precede sunset")
        assert(sunset(on: jun, at: Coord(lat: 78.2, lon: 15.6)) == nil, "Svalbard midnight sun")
    }
}

extension Sun {
    /// Now, or in DEBUG the `-nightAt HH:mm` launch argument (today, Singapore time), for night screenshots.
    static var now: Date {
        #if DEBUG
        if let s = UserDefaults.standard.string(forKey: "nightAt"), case let p = s.split(separator: ":").compactMap({ Int($0) }), p.count == 2,
           let d = Closures.sg.date(bySettingHour: p[0], minute: p[1], second: 0, of: .now) { return d }
        #endif
        return .now
    }
}
