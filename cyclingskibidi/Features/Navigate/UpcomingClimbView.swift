import CoreLocation
import SwiftUI

extension EnvironmentValues {
    /// NavigateView's displayed polyline, including any reroute.
    @Entry var climbRouteLine: [CLLocationCoordinate2D] = []
}

struct UpcomingClimbView: View {
    let recorder: RideRecorder
    @Environment(\.climbRouteLine) private var line
    @State private var climbs: [RouteClimb] = []

    var body: some View {
        ZStack {
            if recorder.stage == .riding, !recorder.arrived, !recorder.atParking,
               !recorder.offRoute, !recorder.rerouting,
               let climb = climbs.first(where: { $0.end > recorder.distanceAlong }),
               climb.start - recorder.distanceAlong <= 1000 {
                preview(climb, along: recorder.distanceAlong)
            }
        }
        .onChange(of: line.map { Coord($0) }, initial: true) {
            climbs = RouteClimb.profile(line)
        }
    }

    private func preview(_ climb: RouteClimb, along: Double) -> some View {
        let ahead = climb.start - along
        let title = ahead > 0 ? "Climb in \(Fmt.km(ahead))" : "\(Fmt.km(climb.end - along)) to crest"
        let grade = climb.grade.formatted(.percent.precision(.fractionLength(1)))
        return VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: "mountain.2.fill").font(.headline)
            Text("\(grade) avg · ↑ \(Int(climb.gain.rounded())) m over \(Fmt.km(climb.end - climb.start))")
                .font(.subheadline)
        }
        .monospacedDigit()
        .foregroundStyle(KitColor.ink)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(KitColor.paper, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }
}

struct RouteClimb {
    let start, end, gain: Double
    var grade: Double { gain / (end - start) }

    /// Sample by distance at roughly the resolution of the terrain grid.
    /// The route's stored vertices can be unevenly spaced or kilometres apart.
    static func profile(_ line: [CLLocationCoordinate2D]) -> [Self] {
        let cumulative = Geo.cumulative(line)
        guard let length = cumulative.last, length >= 100 else { return [] }
        let intervals = Int(ceil(length / 100))
        let spacing = length / Double(intervals)
        var heights: [Double] = []
        var segment = 1
        for i in 0...intervals {
            let offset = min(length, Double(i) * spacing)
            while segment < line.count - 1 && cumulative[segment] < offset { segment += 1 }
            let a = line[segment - 1], b = line[segment]
            let span = cumulative[segment] - cumulative[segment - 1]
            let t = span > 0 ? (offset - cumulative[segment - 1]) / span : 0
            let point = CLLocationCoordinate2D(latitude: a.latitude + t * (b.latitude - a.latitude),
                                             longitude: a.longitude + t * (b.longitude - a.longitude))
            guard let height = Elevation.at(point) else { return [] }
            heights.append(height)
        }
        return detect(heights, spacing: spacing)
    }

    /// Ignore gentle approaches and grid noise. Keep a brief dip within
    /// one climb, ending at the highest sample before the descent.
    static func detect(_ heights: [Double], spacing: Double) -> [Self] {
        var climbs: [Self] = []
        var base = 0, peak = 0
        func finish() {
            guard peak > base else { return }
            let climb = Self(start: Double(base) * spacing, end: Double(peak) * spacing,
                             gain: heights[peak] - heights[base])
            if climb.gain >= 5 && climb.grade >= 0.02 { climbs.append(climb) }
        }
        for i in heights.indices.dropFirst() {
            if peak == base && heights[i] - heights[base] < spacing * 0.01 {
                base = i
                peak = i
            } else if heights[i] > heights[peak] {
                peak = i
            } else if heights[peak] - heights[i] >= 2 || i - peak >= 2 || heights[i] <= heights[base] {
                finish()
                base = i
                peak = i
            }
        }
        finish()
        return climbs
    }
}
