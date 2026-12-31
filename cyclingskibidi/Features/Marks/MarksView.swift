//
//  MarksView.swift
//  cyclingskibidi
//
//  Every hazard the rider has marked, with when it ends. Swipe one away once
//  it's cleared: routes stop avoiding it and rides stop warning about it.
//

import SwiftUI
import SwiftData
import MapKit

struct MarksView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Obstacle.reportedAt, order: .reverse) private var marks: [Obstacle]

    var body: some View {
        NavigationStack {
            List {
                ForEach(marks) { mark in
                    NavigationLink(value: mark) {
                    HStack(spacing: 12) {
                        markIcon(for: mark.kind)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mark.kind.rawValue).font(.body.weight(.semibold)).foregroundStyle(KitColor.ink)
                            if !mark.note.isEmpty { Text(mark.note).font(.subheadline).foregroundStyle(KitColor.muted) }
                            Text("\(mark.expiryText) · marked \(mark.reportedAt.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(mark.isActive ? KitColor.muted : KitColor.terracotta)
                        }
                    }
                    }
                    .opacity(mark.isActive ? 1 : 0.6)
                    .accessibilityElement(children: .combine)
                    .kitCard()
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .swipeActions {
                        Button(role: .destructive) { remove(mark) } label: { Label("Remove", systemImage: "trash") }
                    }
                }
                .onDelete { $0.map { marks[$0] }.forEach(remove) }
            }
            .overlay {
                if marks.isEmpty {
                    ContentUnavailableView {
                        VStack(spacing: 8) {
                            Image("kit-icon-hazard").renderingMode(.template).resizable()
                                .frame(width: 32, height: 32).foregroundStyle(KitColor.ink)
                            Text("No marks")
                        }
                    } description: {
                        Text("Hazards you mark on a ride show up here.")
                    }
                }
            }
            .kitScreen()
            .navigationDestination(for: Obstacle.self) { MarkMapView(mark: $0) }
            .navigationTitle("Your marks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { EditButton().disabled(marks.isEmpty) }
            }
        }
    }

    /// Kit's pixel hazard icon for marks; closures get the closed-path pixel instead.
    private func markIcon(for kind: ObstacleKind) -> some View {
        Image(kind == .closed ? "kit-icon-closed" : "kit-icon-hazard")
            .renderingMode(.template)
            .resizable()
            .frame(width: 22, height: 22)
            .foregroundStyle(KitColor.ink)
            .frame(width: 44, height: 44)
            .background(kind == .closed ? KitColor.terracotta : KitColor.gold)
            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            .kitSurface()
            .accessibilityHidden(true)
    }

    private func remove(_ mark: Obstacle) {
        context.delete(mark)
        try? context.save()
    }
}

/// One mark on the map: close in and tilted a little, so the spot and the path around it read at a glance.
struct MarkMapView: View {
    let mark: Obstacle
    @State private var focus: MapFocus

    init(mark: Obstacle) {
        self.mark = mark
        _focus = State(initialValue: .camera(center: mark.coordinate, heading: 0, distance: 650, pitch: 25))
    }

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        OfflineMap(pins: [MapPin(id: mark.pinID, coordinate: mark.coordinate, title: mark.kind.rawValue,
                                 look: .view(AnyView(ObstacleBadge(kind: mark.kind))))],
                   focus: focus,
                   showsUser: true)
            .ignoresSafeArea()
            .toolbarVisibility(.hidden, for: .navigationBar)
            .overlay(alignment: .top) { MapTopBar(title: mark.kind.rawValue, onBack: { dismiss() }) }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mark.kind.rawValue).font(.headline)
                    if !mark.note.isEmpty { Text(mark.note).font(.subheadline).foregroundStyle(KitColor.muted) }
                    Text(mark.expiryText).font(.caption).foregroundStyle(mark.isActive ? KitColor.muted : KitColor.terracotta)
                }
                .foregroundStyle(KitColor.ink)
                .kitCard(shadow: true)
                .padding(16)
            }
    }
}

/// Where the map, roads, places, elevation and closures come from.
struct CreditsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    creditGroup("Map, roads, places and hazards") {
                        Text("© OpenStreetMap contributors. Map data is available under the Open Database Licence (ODbL); see openstreetmap.org/copyright.")
                        Text("The map, routes, roads, places, dismount points and busy crossings come from that data and ship inside the app, so everything works offline.")
                    }
                    creditGroup("Place notes") {
                        Text("Place notes, dishes and timings are this app's own research from public sources, each cited in the app's data. Named stalls are on the Michelin Bib Gourmand Singapore 2026 list, or have a cited founding year.")
                    }
                    creditGroup("Bike rules") {
                        Text("Where each bike may ride follows the Land Transport Authority's active mobility rules: power-assisted bikes may use roads, cycling paths and park connectors, never footpaths (push them there), and stop assisting at 25 km/h. See lta.gov.sg, Active Mobility, Rules and Code of Conduct.")
                    }
                    creditGroup("Night riding") {
                        Text("Sunset and sunrise are worked out on your phone with NOAA's solar equations. Lights: Singapore's Road Traffic (Bicycles) Rules require a white front light and a red rear light between 7 pm and 7 am (Ministry of Transport, written parliamentary reply, mot.gov.sg).")
                    }
                    creditGroup("Elevation") {
                        Text("Terrain Tiles (Mapzen, hosted by AWS Open Data), from SRTM and other public sources.")
                    }
                    creditGroup("Park connectors and closures") {
                        Text("Park connector routes and closure notices from NParks, matched to OpenStreetMap paths.")
                    }
                    creditGroup("LTA map layers") {
                        let date = Bundle.main.url(forResource: "datamall-date", withExtension: "txt")
                            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
                        Text("Contains information from Cycling Path, Footpath, Covered Link Way, Traffic Light, Pedestrian Overhead Bridge / Underpass, School Zone, Silver Zone and Train Station Exit accessed on \(date ?? "an unknown date") from LTA DataMall, which is made available under the terms of the Singapore Open Data Licence version 1.0.")
                        Link("Singapore Open Data Licence", destination: URL(string: "https://datamall.lta.gov.sg/content/datamall/en/SingaporeOpenDataLicence.html")!)
                    }
                    creditGroup("Bike parking") {
                        Text("Contains information from Bicycle Parking accessed on \(BikeParking.fetched ?? "an unknown date") from LTA DataMall, which is made available under the terms of the Singapore Open Data Licence version 1.0.")
                    }
                }
                .padding(20)
            }
            .kitScreen()
            .navigationTitle("Credits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func creditGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            KitHeader(title)
            VStack(alignment: .leading, spacing: 8) { content() }
                .font(.body)
                .foregroundStyle(KitColor.ink)
                .kitCard()
        }
    }
}
