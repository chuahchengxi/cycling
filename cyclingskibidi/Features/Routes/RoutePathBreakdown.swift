import SwiftUI

/// Only explicitly tagged OSM materials. Codes match scripts/map/roads.py.
nonisolated enum RouteSurface: UInt8, CaseIterable, Sendable {
    case unknown, asphalt, concrete, pavers, paved, wood, gravel, unpaved

    var name: String {
        switch self {
        case .unknown: "Unmapped"
        case .asphalt: "Asphalt"
        case .concrete: "Concrete"
        case .pavers: "Paving stones or bricks"
        case .paved: "Other paved"
        case .wood: "Wood"
        case .gravel: "Gravel or compacted"
        case .unpaved: "Other unpaved"
        }
    }
}

/// Saved lines retain graph vertices but add altitude. Match both ends of
/// each edge in 2D so a nearby parallel road never counts as a connector.
nonisolated enum RoutePathKind: String, CaseIterable, Sendable {
    case connector = "Park connectors"
    case cycleway = "Cycling paths"
    case footpath = "Footpaths"
    case path = "Other paths"
    case street = "Local streets"
    case road = "Main roads"
    case unknown = "Unknown"

    @MainActor static func kidsWarning(bike: BikeType, mode: RideMode, roadMetres: Double = 0) -> String? {
        guard bike == .kids, mode == .fast else { return nil }
        let warning = "Fast can use busy roads. Moderate is safer for kids."
        return roadMetres > 0 ? "\(warning) This ride includes \(Fmt.km(roadMetres)) on main roads." : warning
    }

    #if DEBUG
    @MainActor static func selfCheckKidsWarning() {
        let warning = "Fast can use busy roads. Moderate is safer for kids."
        assert(kidsWarning(bike: .kids, mode: .fast) == warning)
        assert(kidsWarning(bike: .kids, mode: .fast, roadMetres: 420) == "\(warning) This ride includes 420 m on main roads.")
        assert(kidsWarning(bike: .kids, mode: .moderate, roadMetres: 420) == nil)
        assert(kidsWarning(bike: .tricycle, mode: .fast, roadMetres: 420) == nil)
    }
    #endif

    static func distances(_ line: [Coord]) async
        -> (paths: [Self: Double], surfaces: [RouteSurface: Double], covered: Double) {
        let connectors = await PCNDataset.graph()
        let roads = await RoadNetwork.graph()
        guard !Task.isCancelled else { return ([:], [:], 0) }
        return await Task.detached {
            distances(line, connectors: connectors, roads: roads)
        }.value
    }

    static func distances(_ line: [Coord], connectors: PCNGraph, roads: RoadGraph?)
        -> (paths: [Self: Double], surfaces: [RouteSurface: Double], covered: Double) {
        var paths: [Self: Double] = [:], surfaces: [RouteSurface: Double] = [:]
        var covered = 0.0
        let roadNodes = line.map { roads?.node(at: $0) }
        let connectorNodes = line.map { connectors.node(at: Coord($0.cl)) }
        for i in line.indices.dropFirst() {
            let metres = Geo.distance(line[i-1].cl, line[i].cl)
            guard metres > 0 else { continue }
            var kind = Self.unknown, surface = RouteSurface.unknown
            if let roads, let u = roadNodes[i-1], let v = roadNodes[i],
               let cls = roads.edgeClass(u, v) {
                let flags = roads.edgeFlags(u, v) ?? []
                if flags.contains(.covered) { covered += metres }
                surface = RouteSurface(rawValue: roads.surfaceCode(u, v)) ?? .unknown
                switch cls {
                case 0: kind = .cycleway
                case 1:
                    kind = flags.contains(.ltaCycling) ? .cycleway : (flags.contains(.footway) ? .footpath : .path)
                case 2: kind = .street
                case 3...6: kind = .road
                default: break
                }
            }
            if let u = connectorNodes[i-1], let v = connectorNodes[i],
               connectors.adj[u]?.contains(where: { $0.0 == v }) == true { kind = .connector }
            paths[kind, default: 0] += metres
            surfaces[surface, default: 0] += metres
        }
        return (paths, surfaces, covered)
    }
}

struct RoutePathBreakdown: View {
    let route: Route
    @Binding var roadMetres: Double
    @State private var distances: [RoutePathKind: Double] = [:]

    @State private var surfaces: [RouteSurface: Double] = [:]
    @State private var covered = 0.0

    var body: some View {
        let total = distances.values.reduce(0, +)
        VStack(alignment: .leading, spacing: 10) {
            if total > 0 {
                Text("Path types").font(.headline)
                ForEach(RoutePathKind.allCases, id: \.self) { kind in
                    if let metres = distances[kind] {
                        let share = metres / total
                        VStack(spacing: 4) {
                            HStack {
                                Text(kind.rawValue)
                                Spacer()
                                Text("\(Fmt.km(metres)) · \(share.formatted(.percent.precision(.fractionLength(0))))")
                                    .monospacedDigit()
                            }
                            ProgressView(value: share)
                                .tint(kind == .unknown ? Color.secondary : KitColor.accentStrong)
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                }
                if covered > 0 {
                    Label("\(Fmt.km(covered)) mapped under shelter", systemImage: "umbrella")
                        .font(.subheadline)
                }
                DisclosureGroup("Surface materials") {
                    ForEach(RouteSurface.allCases.filter { $0 != .unknown } + [.unknown], id: \.self) { material in
                        if let metres = surfaces[material] {
                            LabeledContent(material.name, value: "\(Fmt.km(metres)) · \((metres / total).formatted(.percent.precision(.fractionLength(0))))")
                                .font(.subheadline).monospacedDigit()
                        }
                    }
                }
            }
        }
        .task(id: route.polylineData) {
            distances = [:]
            roadMetres = 0
            let line = route.polyline
            guard line.count > 1 else { return }
            let measured = await RoutePathKind.distances(line)
            if !Task.isCancelled {
                distances = measured.paths
                roadMetres = measured.paths[.road] ?? 0
                surfaces = measured.surfaces
                covered = measured.covered
            }
        }
    }
}
