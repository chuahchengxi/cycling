//
//  RideLink.swift
//  CyclingWatch
//
//  What the iPhone says about the ride (keys match cyclingskibidi/…/WatchLink.swift),
//  and the taps on the wrist. Works with no internet: the phone–watch link is local.
//

import Foundation
import WatchConnectivity
import WatchKit
import HealthKit
import Observation

@Observable
final class RideLink: NSObject, WCSessionDelegate {
    static let shared = RideLink()

    enum Phase: String { case waiting, riding, paused, ended }
    private(set) var phase: Phase = .waiting
    private(set) var symbol = "arrow.up"
    private(set) var instruction = ""
    private(set) var road = ""
    private(set) var toTurn = 0
    private(set) var left = 0
    /// A hazard, closure or no-bike way ahead; clears itself after a few seconds.
    private(set) var warning: (title: String, detail: String)?

    @ObservationIgnored private var step = -1
    @ObservationIgnored private var maneuver = "straight"
    /// Taps already given for the current step ("ahead", "now").
    @ObservationIgnored private var tapped: Set<String> = []
    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private var session: HKWorkoutSession?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: Staying on the wrist

    /// A workout session keeps the app awake and in front for the ride. No builder:
    /// nothing is written to Health (the iPhone keeps the ride).
    func startSession(_ config: HKWorkoutConfiguration) {
        guard session == nil else { return }
        store.requestAuthorization(toShare: [HKObjectType.workoutType()], read: []) { ok, _ in
            guard ok else { return }
            Task { @MainActor in
                guard RideLink.shared.session == nil,
                      let s = try? HKWorkoutSession(healthStore: RideLink.shared.store, configuration: config) else { return }
                RideLink.shared.session = s
                s.startActivity(with: .now)
            }
        }
    }

    private func endSession() {
        session?.end()
        session = nil
    }

    // MARK: Messages

    func apply(_ m: [String: Any]) {
        if let title = m["warn"] as? String {
            warning = (title, m["detail"] as? String ?? "")
            play(.notification)
            Task { try? await Task.sleep(for: .seconds(6)); if warning?.title == title { warning = nil } }
            return
        }
        guard let p = (m["phase"] as? String).flatMap(Phase.init) else { return }
        if p != phase {
            if p == .riding && phase == .waiting { play(.start) }
            if p == .ended { endSession(); play(.stop) }
        }
        phase = p
        symbol = m["symbol"] as? String ?? symbol
        instruction = m["instruction"] as? String ?? ""
        road = m["road"] as? String ?? ""
        toTurn = m["toTurn"] as? Int ?? toTurn
        left = m["left"] as? Int ?? left
        maneuver = m["maneuver"] as? String ?? maneuver
        let newStep = m["step"] as? Int ?? step
        if newStep != step { step = newStep; tapped = [] }
        guard phase == .riding else { return }
        for tap in Self.due(toTurn: toTurn, maneuver: maneuver, tapped: tapped) {
            tapped.insert(tap)
            play(Self.haptic(for: maneuver))
        }
    }

    /// Two taps per turn: a heads-up at 150 m, then at the turn (30 m). Riding straight on
    /// never taps, so a tap always means "do something".
    nonisolated static func due(toTurn: Int, maneuver: String, tapped: Set<String>) -> [String] {
        guard !["straight", "depart"].contains(maneuver) else { return [] }
        if toTurn <= 30 { return tapped.contains("now") ? [] : ["now"] }
        if toTurn <= 150 { return tapped.contains("ahead") ? [] : ["ahead"] }
        return []
    }

    /// Apple Maps' own wrist patterns, so riders who know them know these.
    nonisolated static func haptic(for maneuver: String) -> WKHapticType {
        switch maneuver {
        case "left", "slightLeft", "sharpLeft", "uTurn": .navigationLeftTurn
        case "right", "slightRight", "sharpRight": .navigationRightTurn
        case "arrive": .success
        default: .navigationGenericManeuver
        }
    }

    private func play(_ type: WKHapticType) { WKInterfaceDevice.current().play(type) }

    static func selfCheck() {
        assert(due(toTurn: 400, maneuver: "left", tapped: []).isEmpty, "far away: no tap")
        assert(due(toTurn: 140, maneuver: "left", tapped: []) == ["ahead"], "heads-up at 150 m")
        assert(due(toTurn: 120, maneuver: "left", tapped: ["ahead"]).isEmpty, "the heads-up taps once")
        assert(due(toTurn: 20, maneuver: "left", tapped: ["ahead"]) == ["now"], "then at the turn")
        assert(due(toTurn: 20, maneuver: "right", tapped: []) == ["now"], "a late start still gets the turn")
        assert(due(toTurn: 10, maneuver: "straight", tapped: []).isEmpty, "straight on never taps")
        assert(haptic(for: "sharpLeft") == .navigationLeftTurn && haptic(for: "right") == .navigationRightTurn, "left and right differ")
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ s: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = s.receivedApplicationContext
        Task { @MainActor in RideLink.shared.apply(context) }
    }
    nonisolated func session(_ s: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in RideLink.shared.apply(message) }
    }
    nonisolated func session(_ s: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in RideLink.shared.apply(context) }
    }
}
