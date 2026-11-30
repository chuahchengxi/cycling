//
//  CyclingWatchApp.swift
//  CyclingWatch
//
//  The ride on the wrist: the next turn, big, and a tap for every turn and hazard.
//  The iPhone opens this app with a cycling workout when a ride starts.
//

import SwiftUI
import WatchKit
import HealthKit

@main
struct CyclingWatchApp: App {
    @WKApplicationDelegateAdaptor private var delegate: WatchDelegate

    var body: some Scene {
        WindowGroup { RideView(link: RideLink.shared) }
    }
}

final class WatchDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        #if DEBUG
        RideLink.selfCheck()
        #endif
        RideLink.shared.activate()
    }

    /// `HKHealthStore.startWatchApp` on the iPhone lands here.
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        RideLink.shared.startSession(workoutConfiguration)
    }
}
