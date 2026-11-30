//
//  WatchLink.swift
//  cyclingskibidi
//
//  The ride on the wrist. The next turn goes to the watch app over the phone–watch
//  link (Bluetooth or local Wi-Fi, never the internet); the watch shows it and taps
//  the turn. Message keys match CyclingWatch/RideLink.swift.
//

import Foundation
import WatchConnectivity
import HealthKit

final class WatchLink: NSObject, WCSessionDelegate {
    static let shared = WatchLink()
    /// What was last sent, so a fix that changes nothing on the watch sends nothing.
    private var lastSent = ""

    func activate() {
        guard WCSession.isSupported(), WCSession.default.activationState == .notActivated else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private var ready: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated
            && WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
    }

    /// Opens the watch app in an outdoor cycling session, which keeps it on the wrist for
    /// the whole ride. Nothing is saved to Health: the session only keeps the app awake.
    func rideStarted() {
        lastSent = ""
        guard ready else { return }
        let config = HKWorkoutConfiguration()
        config.activityType = .cycling
        config.locationType = .outdoor
        HKHealthStore().startWatchApp(with: config) { _, _ in }
    }

    /// The turn the rider is riding towards. Distances are rounded (10 m to the turn,
    /// 100 m left), so the watch hears a few times a minute, not on every GPS fix.
    func update(phase: RideRecorder.Phase, step: StoredStep?, stepIndex: Int, toTurn: Double, left: Double) {
        let m = step?.maneuver ?? .straight
        let state: [String: Any] = [
            "phase": phase == .running ? "riding" : phase == .paused ? "paused" : "ended",
            "step": stepIndex, "maneuver": m.rawValue, "symbol": m.symbol,
            "instruction": step?.instruction ?? "", "road": step?.road ?? "",
            "toTurn": Int((toTurn / 10).rounded()) * 10, "left": Int((left / 100).rounded()) * 100,
        ]
        let signature = state.keys.sorted().map { "\($0)=\(state[$0]!)" }.joined(separator: ";")
        guard signature != lastSent else { return }
        lastSent = signature
        deliver(state)
    }

    /// A hazard, closure or no-bike way ahead: the watch taps it in. Only live: a stale
    /// warning delivered later would be wrong.
    func warn(_ alarm: KitAlarm) { warn(alarm.title, detail: alarm.detail) }

    func warn(_ title: String, detail: String) {
        guard ready, WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["warn": title, "detail": detail], replyHandler: nil)
    }

    private func deliver(_ state: [String: Any]) {
        guard ready else { return }
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(state, replyHandler: nil)
        } else {
            // Not awake yet (the app is still opening): the latest state waits for it.
            try? WCSession.default.updateApplicationContext(state)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }   // the rider switched watches
}
