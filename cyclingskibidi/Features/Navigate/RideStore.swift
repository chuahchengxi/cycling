import Foundation
import SwiftData

/// All file operations, including discard, run in submission order.
nonisolated final class RideStore: Sendable {
    struct Saved: Codable, Sendable {
        var version = 1
        var attempts = 0
        var savedAt: Date
        var routeID: PersistentIdentifier
        var routeName: String
        var line: [Coord]
        var steps: [StoredStep]
        var distanceAlong: Double
        var pins: [Coord]
        var joined, offRoute: Bool
        var estimate: Double
        var walks: [[Coord]]
        var footpath: Double?
        var bike: BikeType
        var level: RiderLevel
        var mode: RideMode
        var scenic: Double
        var lit: Bool
        var crossings: [Coord]
        var sights: [Sight]
        var passed: Set<UUID>
        var walking: Bool
        var leg: WalkLeg?
        var startedAt: Date
        var distance, movingSeconds, maxSpeed, rollingSpeed: Double
        var paused, autoPaused: Bool
        var fallPhase: RideRecorder.FallPhase
        var ended: Bool
        var activeFall: Bool { !paused && fallPhase != .none }

        func shouldResume(background: Bool) -> Bool {
            !ended && RideRecorder.shouldRestore(savedAt: savedAt, now: .now,
                                                background: background || activeFall, attempts: attempts)
        }

        var silenced, silencedNoBike: Set<String>
        var kitBefore: RiderProfile
        var answers: Set<String>
        var sunsetNudged, isDark, parkAnnounced: Bool
        var today: Set<RideContext>
        var trackCount: Int
        var track: [TrackPoint] = []

        private enum CodingKeys: String, CodingKey {
            case version, attempts, savedAt, routeID, routeName, line, steps, distanceAlong, pins, joined, offRoute
            case estimate, walks, footpath, bike, level, mode, scenic, lit, crossings, sights, passed, walking, leg
            case startedAt, distance, movingSeconds, maxSpeed, rollingSpeed, paused, autoPaused, fallPhase, ended, silenced, silencedNoBike
            case kitBefore, answers, sunsetNudged, isDark, parkAnnounced, today, trackCount
        }
    }

    private let queue = DispatchQueue(label: "ride.checkpoints", qos: .utility)
    private let folder: URL
    private var state: URL { folder.appending(path: "state.json") }
    private var points: URL { folder.appending(path: "track.bin") }
    private let stride = 5 * MemoryLayout<Double>.size

    init(folder: URL = URL.applicationSupportDirectory.appending(path: "CurrentRide")) {
        self.folder = folder
    }

    private func write(_ saved: Saved) throws {
        try JSONEncoder().encode(saved).write(to: state, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func save(_ saved: Saved, fresh: Bool) {
        queue.async { [self] in
            do {
                var directory = folder
                if fresh || !FileManager.default.fileExists(atPath: points.path) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try directory.setResourceValues(values)
                    try Data().write(to: points, options: .completeFileProtectionUntilFirstUserAuthentication)
                }
                let file = try FileHandle(forWritingTo: points)
                defer { try? file.close() }
                let size = Int(try file.seekToEnd())
                let count = min(size / stride, saved.track.count)
                if size != count * stride { try file.truncate(atOffset: UInt64(count * stride)) }
                var data = Data()
                for p in saved.track.dropFirst(count) {
                    for var value in [p.lat, p.lon, p.alt, p.t, p.speed] {
                        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
                    }
                }
                try file.write(contentsOf: data)
                try write(saved)
            } catch { /* Keep recording and retry from the last complete point. */ }
        }
    }

    func read() async -> Saved? {
        await withCheckedContinuation { result in
            queue.async { [self] in
                guard let data = try? Data(contentsOf: state),
                      var saved = try? JSONDecoder().decode(Saved.self, from: data),
                      saved.version == 1, saved.trackCount >= 0 else { result.resume(returning: nil); return }
                if let bytes = try? Data(contentsOf: points) {
                    // A crash can leave a partial point or an append ahead of the atomic state.
                    let count = min(bytes.count / stride, saved.trackCount)
                    bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                        for i in 0..<count {
                            func value(_ n: Int) -> Double {
                                raw.loadUnaligned(fromByteOffset: i * stride + n * 8, as: Double.self)
                            }
                            saved.track.append(TrackPoint(lat: value(0), lon: value(1), alt: value(2), t: value(3), speed: value(4)))
                        }
                    }
                    if bytes.count != count * stride, let file = try? FileHandle(forWritingTo: points) {
                        try? file.truncate(atOffset: UInt64(count * stride))
                        try? file.close()
                    }
                }
                result.resume(returning: saved)
            }
        }
    }

    func markAttempt(_ saved: Saved) async -> Bool {
        await withCheckedContinuation { result in
            queue.async { [self] in
                var next = saved
                next.attempts += 1
                result.resume(returning: (try? write(next)) != nil)
            }
        }
    }

    func delete() {
        queue.async { [folder] in try? FileManager.default.removeItem(at: folder) }
    }
}
