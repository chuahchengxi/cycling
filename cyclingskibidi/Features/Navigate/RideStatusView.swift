import SwiftUI

struct RideStatusView: View {
    let recorder: RideRecorder
    let batterySaver: Bool
    @AppStorage(AppSettings.turnHaptics) private var turnHaptics = true
    @State private var notified: UUID?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { tick in
            HStack(spacing: 8) {
                if recorder.phase == .paused {
                    Label("Paused", systemImage: "pause.fill")
                } else {
                    if recorder.autoPaused { Label("Auto-paused", systemImage: "pause.fill") }
                    Label(recorder.gpsStatus(at: tick.date), systemImage: "location.fill")
                }
                if batterySaver { Image(systemName: "battery.75percent").accessibilityLabel("Battery saver") }
            }
            .font(.caption.bold()).monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
        }
        .task(id: turnAlert) {
            guard let step = recorder.currentStep, turnAlert == step.id, notified != step.id else { return }
            let taps: Int
            switch step.maneuver {
            case .left, .slightLeft, .sharpLeft: taps = 1
            case .right, .slightRight, .sharpRight: taps = 2
            case .uTurn: taps = 3
            default: return
            }
            notified = step.id
            let generator = UIImpactFeedbackGenerator(style: .heavy)
            for i in 0..<taps {
                if i > 0 { try? await Task.sleep(for: .milliseconds(220)) }
                guard !Task.isCancelled else { return }
                generator.impactOccurred()
            }
        }
    }

    private var turnAlert: UUID? {
        guard turnHaptics, recorder.phase == .running, !recorder.autoPaused,
              recorder.onRidingLine, !recorder.rerouting,
              recorder.alarm == nil, recorder.fallPhase == .none,
              recorder.distanceToManeuver > 0,
              recorder.distanceToManeuver <= max(20, min(65, recorder.rollingSpeed * 7)) else { return nil }
        return recorder.currentStep?.id
    }
}
