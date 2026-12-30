//
//  BikeParking.swift
//  cyclingskibidi
//
//  Bicycle parking bundled from LTA DataMall (scripts/parking/lta.py): name, rack count
//  and cover for every public rack and yellow box in Singapore. Offline.
//

import Foundation

nonisolated struct ParkingSpot: Sendable, Codable, Equatable {
    let name: String
    let lat, lon: Double
    let racks: Int?
    let sheltered: Bool?
    var coord: Coord { Coord(lat: lat, lon: lon) }
}

nonisolated enum BikeParking {
    private struct File: Decodable { let fetched: String?; let spots: [ParkingSpot] }

    private static func file(_ data: Data) -> File? { try? JSONDecoder().decode(File.self, from: data) }

    /// Spots with names tidied for people (see `displayName`).
    static func decode(_ data: Data) -> [ParkingSpot] {
        file(data)?.spots.map {
            ParkingSpot(name: displayName($0.name), lat: $0.lat, lon: $0.lon, racks: $0.racks, sheltered: $0.sheltered)
        } ?? []
    }

    private static let raw: Data? = Bundle.main.url(forResource: "bikeparking", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }
    private static let cached: [ParkingSpot] = raw.map(decode) ?? []
    static func bundled() -> [ParkingSpot] { cached }
    /// The day the data was pulled, for the LTA credit line ("2026-12-02").
    static let fetched: String? = raw.flatMap(file)?.fetched

    /// Spots within `metres` straight-line of `c`, nearest first.
    static func near(_ c: Coord, within metres: Double, in spots: [ParkingSpot] = bundled()) -> [ParkingSpot] {
        let dLat = metres / PCNGraph.metresPerDegree
        let dLon = dLat / max(cos(c.lat * .pi / 180), 0.01)
        // ponytail: linear scan, cell index if spots grow past ~20k (26k today, ~1 ms per call)
        return spots
            .filter { abs($0.lat - c.lat) <= dLat && abs($0.lon - c.lon) <= dLon }
            .map { ($0, Geo.distance(c.cl, $0.coord.cl)) }
            .filter { $0.1 <= metres }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    /// DataMall names are upper case, ~70% are bare postal-code ids ("542223-2"), and
    /// yellow boxes end "_YB". Ids become "Bike racks"; the rest go title case with
    /// codes (A1, 788B) and acronyms kept: "HILLVIEW MRT A1" → "Hillview MRT A1".
    static func displayName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "_" || $0 == " " }) { return "Bike racks" }
        let yellowBox = s.uppercased().hasSuffix("_YB")
        if yellowBox { s = String(s.dropLast(3)) }
        let acronyms: Set<String> = ["MRT", "LRT", "HDB", "NTUC", "ITE", "NUS", "NTU", "SMU", "SUTD", "SIT", "CC", "RC", "MSCP", "PCN", "SAFRA", "YMCA", "CDC", "ABC"]
        let words = s.split(separator: " ").map { w -> String in
            let core = w.trimmingCharacters(in: .punctuationCharacters).uppercased()
            if w.contains(where: \.isNumber) || acronyms.contains(core) { return w.uppercased() }
            return w.lowercased().capitalized
        }
        let name = words.joined(separator: " ")
        return yellowBox ? "\(name) (yellow box)" : name
    }

    static func selfCheck() {
        let json = #"{"source":"lta","fetched":"2026-12-02","spots":[{"name":"HILLVIEW MRT A1","lat":1.36,"lon":103.76,"racks":28,"sheltered":false},{"name":"542223-2","lat":1.38,"lon":103.89}]}"#
        let two = decode(Data(json.utf8))
        assert(two.count == 2 && two[0].racks == 28 && two[1].racks == nil && two[1].sheltered == nil)
        assert(two[0].name == "Hillview MRT A1" && two[1].name == "Bike racks")
        assert(decode(Data("garbage".utf8)).isEmpty)

        assert(displayName("BUS STOP 43061") == "Bus Stop 43061")
        assert(displayName("EUNOS CRESCENT BLOCK 24_YB") == "Eunos Crescent Block 24 (yellow box)")
        assert(displayName("EUNOS INDUSTRIAL ESTATE (BLOCK 1047)") == "Eunos Industrial Estate (Block 1047)")
        assert(displayName("WOODLANDS CRESCENT BLOCK 788B_YB") == "Woodlands Crescent Block 788B (yellow box)")
        assert(displayName("090114-3") == "Bike racks" && displayName("  ") == "Bike racks")

        let m = 1 / PCNGraph.metresPerDegree, o = Coord(lat: 1.30, lon: 103.80)
        func at(_ name: String, north: Double) -> ParkingSpot { ParkingSpot(name: name, lat: 1.30 + north * m, lon: 103.80, racks: nil, sheltered: nil) }
        assert(near(o, within: 400, in: [at("a", north: 300), at("b", north: 100), at("c", north: 600)]).map(\.name) == ["b", "a"])

        let t0 = Date.now
        let all = bundled()
        let ms = Int(Date.now.timeIntervalSince(t0) * 1000), t1 = Date.now
        _ = near(Coord(lat: 1.2834, lon: 103.8607), within: 400)
        print("BikeParking: \(all.count) spots, loaded in \(ms) ms, near() \(Int(Date.now.timeIntervalSince(t1) * 1000)) ms")
        assert(all.count >= 1000, "bikeparking.json missing or short: \(all.count)")
        assert(fetched != nil)
        let hillview = near(Coord(lat: 1.3627, lon: 103.7674), within: 200)
        assert(hillview.contains { $0.name == "Hillview MRT A1" }, "\(hillview.map(\.name))")
    }
}
