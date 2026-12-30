//
//  StatsView.swift
//  cyclingskibidi
//
//  Riding statistics across every ride in the store, whether it was recorded
//  here or pulled in off a Garmin or COROS.
//

import SwiftUI
import SwiftData

struct StatsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    @Query(sort: \Ride.startedAt, order: .reverse) private var rides: [Ride]
    @Query(filter: #Predicate<Route> { $0.isQuick }, sort: \Route.createdAt, order: .reverse) private var quickRoutes: [Route]
    /// Opens a quick route on the Routes screen (a sheet closes first; a tab just switches).
    var onOpenRoute: (Route) -> Void = { _ in }
    /// As a main tab there is no sheet to dismiss, so the Done button is hidden.
    var embedded = false

    @State private var window: Window = .month
    @State private var importing = false

    enum Window: String, CaseIterable, Identifiable {
        case week = "Week", month = "Month", year = "Year", all = "All"
        var id: String { rawValue }

        var start: Date {
            let cal = Closures.sg   // ride dates are Singapore instants; the phone's timezone must not shift the window
            switch self {
            case .week:  return cal.date(byAdding: .day, value: -7, to: .now) ?? .distantPast
            case .month: return cal.date(byAdding: .month, value: -1, to: .now) ?? .distantPast
            case .year:  return cal.date(byAdding: .year, value: -1, to: .now) ?? .distantPast
            case .all:   return .distantPast
            }
        }
    }

    private var scoped: [Ride] { rides.filter { $0.startedAt >= window.start } }
    private var totalDistance: Double { scoped.reduce(0) { $0 + $1.distanceMeters } }
    private var totalTime: Double { scoped.reduce(0) { $0 + $1.movingSeconds } }
    private var totalAscent: Double { scoped.reduce(0) { $0 + $1.ascentMeters } }
    private var averageSpeed: Double { totalTime > 0 ? totalDistance / totalTime : 0 }
    private var longest: Ride? { scoped.max { $0.distanceMeters < $1.distanceMeters } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    periodPicker
                    totalsGrid
                    chartSection
                    quickSection
                    ridesSection
                }
                .padding(.vertical, 16)
                .scenePadding(.horizontal)   // in line with the large title on every iPhone
            }
            .kitScreen()
            .navigationDestination(for: Ride.self) { RideDetailView(ride: $0) }
            .navigationTitle("Statistics")
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(importing ? "Syncing…" : "Sync") { syncNow() }
                        .disabled(importing)
                }
            }
        }
    }

    /// One bordered box with ink dividers; the chosen segment is ink-filled.
    private var periodPicker: some View {
        HStack(spacing: 0) {
            ForEach(Array(Window.allCases.enumerated()), id: \.element.id) { index, option in
                Button { window = option } label: {
                    Text(option.rawValue)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(window == option ? KitColor.paper : KitColor.ink)
                        .background(window == option ? KitColor.ink : KitColor.paper)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(window == option ? AccessibilityTraits.isSelected : AccessibilityTraits())
                if index < Window.allCases.count - 1 {
                    Rectangle().fill(KitColor.ink).frame(width: 2, height: 44)
                }
            }
        }
        .background(KitColor.paper)
        .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)   // four labels share one row
    }

    private var totalsGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2),
                  spacing: 12) {
            let distance = splitValueUnit(Fmt.km(totalDistance))
            statTile(caption: "Distance", value: distance.0, unit: distance.1)

            let moving = totalTime
            statTile(caption: "Moving", value: moving > 0 ? Fmt.duration(moving) : "0 min")

            let speed = splitValueUnit(Fmt.speed(averageSpeed))
            statTile(caption: "Avg speed", value: speed.0, unit: speed.1)

            statTile(caption: "Climbed", value: "\(Int(totalAscent))", unit: "m")
            statTile(caption: "Rides", value: "\(scoped.count)")
            if let longest {
                let longestDistance = splitValueUnit(Fmt.km(longest.distanceMeters))
                statTile(caption: "Longest", value: longestDistance.0, unit: longestDistance.1)
            }
        }
    }

    @ViewBuilder
    private func statTile(caption: String, value: String, unit: String = "") -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(caption).font(.caption2).lineLimit(2).foregroundStyle(KitColor.muted)
            (Text(value).font(.kitNumber(.title))
                + Text(unit.isEmpty ? "" : " \(unit)").font(.footnote).foregroundStyle(KitColor.muted))
                .lineLimit(2).minimumScaleFactor(0.6)
                .accessibilityLabel("\(caption): \(value) \(unit)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .kitCard(KitColor.board, padding: 12)
        .accessibilityElement(children: .combine)
    }

    private func splitValueUnit(_ text: String) -> (String, String) {
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : (text, "")
    }

    /// Days that actually cover ground — the cells worth colouring in.
    private var ridingDays: Int { daily.filter { $0.km > 0 }.count }

    /// Distance summed per calendar day, for the heatmap. All rides: the grid is always 20 weeks.
    private var daily: [(day: Date, km: Double)] {
        let cal = Calendar.current
        let grouped = Dictionary(grouping: rides) { cal.startOfDay(for: $0.startedAt) }
        return grouped
            .map { (day: $0.key, km: $0.value.reduce(0) { $0 + $1.distanceKM }) }
            .sorted { $0.day < $1.day }
    }

    /// Twenty weeks of square cells, ending today, so the grid reads like the board.
    private var heatDays: [(day: Date, km: Double)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        let byDay = Dictionary(uniqueKeysWithValues: daily.map { ($0.day, $0.km) })
        return (0..<140).compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: -(139 - offset), to: today) else { return nil }
            return (day: day, km: byDay[day] ?? 0)
        }
    }

    private var peakKm: Double { daily.map(\.km).max() ?? 1 }

    private func heatColor(_ km: Double) -> Color {
        guard km > 0, peakKm > 0 else { return KitColor.line }
        switch Int((km / peakKm * 3).rounded()) {
        case 0, 1: return KitColor.sage.opacity(0.45)
        case 2: return KitColor.sage
        default: return KitColor.accentStrong
        }
    }

    @ViewBuilder
    private var chartSection: some View {
        if ridingDays > 0 {
            VStack(alignment: .leading, spacing: 10) {
                (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))) {
                    Text("Rides, last 20 weeks").font(.footnote.weight(.semibold))
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 4) }
                    HStack(spacing: 8) {
                        Text("Less").font(.caption2).foregroundStyle(KitColor.muted)
                        HStack(spacing: 2) {
                            ForEach([KitColor.line, KitColor.sage.opacity(0.45), KitColor.sage, KitColor.accentStrong],
                                    id: \.self) { color in
                                Rectangle().fill(color).frame(width: 10, height: 10)
                            }
                        }
                        Text("More").font(.caption2).foregroundStyle(KitColor.muted)
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 20),
                          spacing: 3) {
                    ForEach(heatDays, id: \.day) { entry in
                        Rectangle().fill(heatColor(entry.km)).aspectRatio(1, contentMode: .fit)
                    }
                }
            }
            .kitCard(KitColor.board, padding: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Rides, last 20 weeks")
            .accessibilityValue("\(ridingDays) riding \(ridingDays == 1 ? "day" : "days")")
        } else if !scoped.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Distance per day").font(.kitLabel).foregroundStyle(KitColor.muted)
                Text("No distance recorded in this window.")
                    .font(.footnote).foregroundStyle(KitColor.muted)
            }
            .kitCard(KitColor.board, padding: 12)
        }
    }

    private var ridesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            KitHeader("Rides")
            if scoped.isEmpty {
                Text("Nothing in this window.").font(.footnote).foregroundStyle(KitColor.muted)
            } else {
                ForEach(Array(scoped.enumerated()), id: \.element.id) { index, ride in
                    NavigationLink(value: ride) { RideRow(ride: ride) }
                        .buttonStyle(.plain)
                        // A scroll view, not a List, so no swipe: delete sits on long-press and in the VoiceOver rotor.
                        .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { delete(IndexSet(integer: index)) } }
                        .accessibilityAction(named: "Delete") { delete(IndexSet(integer: index)) }
                }
            }
        }
    }

    /// Routes ridden without saving, newest first: open one to ride it again or save it.
    @ViewBuilder
    private var quickSection: some View {
        if !quickRoutes.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                KitHeader("Quick routes")
                let bike = RiderProfile.decode(profileRaw)?.bike ?? .regular
                ForEach(quickRoutes) { route in
                    Button { onOpenRoute(route) } label: { RouteCard(route: route, bike: bike) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Delete", systemImage: "trash", role: .destructive) { context.delete(route); try? context.save() }
                        }
                        .accessibilityAction(named: "Delete") { context.delete(route); try? context.save() }
                }
            }
        }
    }

    private func delete(_ offsets: IndexSet) {
        for index in offsets { context.delete(scoped[index]) }
        try? context.save()
    }

    /// Pull in cycling workouts from Apple Health / Garmin / COROS. importRides
    /// skips anything already stored, so Sync just fetches what's new.
    private func syncNow() {
        guard !importing else { return }
        Task {
            importing = true
            _ = try? await Providers.importRides(into: context)
            importing = false
        }
    }
}

struct RideRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let ride: Ride

    var body: some View {
        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 12))) {
            Image("kit-icon-bike").renderingMode(.template).resizable()
                .frame(width: 22, height: 22)
                .foregroundStyle(KitColor.ink)
                .frame(width: 40, height: 40)
                .background(KitColor.paper)
                .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            VStack(alignment: .leading, spacing: 3) {
                Text(ride.routeName.isEmpty ? "Ride" : ride.routeName)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("\(ride.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(ride.source.rawValue)")
                    .font(.footnote).foregroundStyle(KitColor.muted).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 4) }
            VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                Text(Fmt.km(ride.distanceMeters))
                    .font(.kitNumber(.headline)).lineLimit(1).minimumScaleFactor(0.7)
                Text(Fmt.clock(ride.movingSeconds))
                    .font(.footnote).foregroundStyle(KitColor.muted)
            }
        }
        .foregroundStyle(KitColor.ink)
        .kitCard(KitColor.paper, padding: 10)
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    StatsView()
        .modelContainer(for: [Route.self, Ride.self], inMemory: true)
}
