//
//  Addresses.swift
//  cyclingskibidi
//
//  Type a street address or postal code. The bundled list (OpenStreetMap, see
//  scripts/places/addresses.py) works with no signal; Apple's search fills in what it
//  doesn't know when there is one.
//

import Foundation
import MapKit

nonisolated enum Addresses {
    private struct Street: Sendable {
        let name: String
        /// Each word as written and shortened: "avenue" and "ave".
        let words: [(full: String, short: String)]
        /// "number|postcode|lat|lon;…", split only for streets that match.
        let houses: String
    }

    private struct House { let number: String, postcode: String, coordinate: CLLocationCoordinate2D }

    /// 1.8 MB of text, read once off the main thread.
    private static let streets: [Street] = {
        guard let url = Bundle.main.url(forResource: "addresses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let name = String(parts[0])
            return Street(name: name, words: words(name).map { ($0, shorten($0)) }, houses: String(parts[1]))
        }
    }()

    static func prepare() { _ = streets.count }

    private static let short = ["avenue": "ave", "street": "st", "saint": "st", "road": "rd", "drive": "dr", "crescent": "cres", "close": "cl",
                                "place": "pl", "lane": "ln", "terrace": "ter", "central": "ctrl", "jalan": "jln", "lorong": "lor", "bukit": "bt",
                                "upper": "upp", "north": "nth", "south": "sth", "tanjong": "tg", "kampong": "kg", "gardens": "gdns",
                                "garden": "gdn", "park": "pk", "square": "sq", "highway": "hwy", "boulevard": "blvd", "heights": "hts"]
    private static func shorten(_ w: String) -> String { short[w] ?? w }

    private static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            .replacing("'", with: "").replacing("\u{2019}", with: "")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// What was typed, without the parts that don't place it: "Blk", the unit and "Singapore".
    private static func typed(_ query: String) -> (words: [String], postcode: String?) {
        var w = words(query.replacing(/#\s*\w+(\s*-\s*\w+)?/, with: " "))
        let code = w.lazy.compactMap { $0.wholeMatch(of: /s?(\d{6})/).map { String($0.1) } }.first
        w.removeAll { ["blk", "block", "singapore"].contains($0) || $0.wholeMatch(of: /s?\d{6}/) != nil || (code != nil && $0 == "s") }
        return (w, code)
    }

    private static func houses(_ s: Street) -> [House] {
        s.houses.split(separator: ";").compactMap { h in
            let f = h.split(separator: "|", omittingEmptySubsequences: false)
            guard f.count == 4, let la = Double(f[2]), let lo = Double(f[3]) else { return nil }
            return House(number: String(f[0]), postcode: String(f[1]), coordinate: .init(latitude: la / 1e5, longitude: lo / 1e5))
        }
    }

    private static func sight(_ h: House, on s: Street) -> Sight {
        Sight(name: "\(h.number) \(s.name)", category: "address", lat: h.coordinate.latitude, lon: h.coordinate.longitude,
              address: h.postcode.isEmpty ? "" : "Singapore \(h.postcode)")
    }

    /// Addresses for what was typed, best first. `exact`: the house or postal code itself, or a street's whole name.
    @concurrent static func search(_ query: String, near center: CLLocationCoordinate2D, limit: Int = 8) async -> (hits: [Sight], exact: Bool) {
        let (typed, code) = typed(query)
        if let code, let s = streets.first(where: { $0.houses.contains("|\(code)|") }) {
            return (houses(s).filter { $0.postcode == code }.prefix(limit).map { sight($0, on: s) }, true)
        }
        guard typed.contains(where: { $0.count > 1 && $0.first?.isLetter == true }) else { return ([], false) }
        var found: [(sight: Sight, rank: Int, away: Double)] = []
        for s in streets {
            guard !Task.isCancelled else { return ([], false) }
            // Use up one street word per typed word; at most one is left, and it's the house number.
            var free = s.words, left: [String] = [], whole = true
            for w in typed {
                let isNumber = w.first?.isNumber == true
                if let i = free.firstIndex(where: { $0.full == w || $0.short == w }) { free.remove(at: i) }
                else if !isNumber, let i = free.firstIndex(where: { $0.full.hasPrefix(w) }) { free.remove(at: i); whole = false }
                else { left.append(w) }
            }
            // "East Coast Park" isn't East Coast Parkway: only whole words are an exact answer.
            let part = !free.isEmpty || !whole
            guard left.count <= 1, left.allSatisfy({ $0.first?.isNumber == true }) else { continue }
            let all = houses(s)
            if let number = left.first?.uppercased() {
                let same = all.filter { $0.number == number }
                // "12" while still typing "123" (or 12A): the nearest few on that street.
                for h in same.isEmpty ? Array(all.filter { $0.number.hasPrefix(number) }.prefix(3)) : same {
                    found.append((sight(h, on: s), (same.isEmpty ? 2 : 0) + (part ? 1 : 0), Geo.distance(center, h.coordinate)))
                }
                if same.isEmpty, free.isEmpty, let mid = middle(all, of: s) { found.append((mid, 4, 0)) }
            } else if let mid = middle(all, of: s) {
                found.append((mid, !part ? 0 : free.isEmpty ? 1 : 3, Geo.distance(center, mid.coordinate)))
            }
        }
        let best = found.sorted { ($0.rank, $0.away) < ($1.rank, $1.away) }.prefix(limit)
        return (best.map(\.sight), best.first?.rank == 0)
    }

    /// The street itself, at its middle house.
    private static func middle(_ all: [House], of s: Street) -> Sight? {
        guard !all.isEmpty else { return nil }
        let c = all[all.count / 2].coordinate
        return Sight(name: s.name, category: "street", lat: c.latitude, lon: c.longitude)
    }

    /// Apple's search, for what the bundled lists don't know. Empty with no signal.
    @MainActor static func online(_ query: String) async -> [Sight] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = TilePack.coverage
        request.regionPriority = .required
        request.resultTypes = [.address, .pointOfInterest]
        guard let items = try? await MKLocalSearch(request: request).start().mapItems else { return [] }
        let box = TilePack.coverage
        return items.compactMap { item in
            let c = item.placemark.coordinate
            guard abs(c.latitude - box.center.latitude) <= box.span.latitudeDelta / 2, abs(c.longitude - box.center.longitude) <= box.span.longitudeDelta / 2,
                  let name = item.name else { return nil }
            return Sight(name: name, category: item.pointOfInterestCategory?.rawValue ?? "address", lat: c.latitude, lon: c.longitude,
                         address: item.placemark.title ?? "")
        }
    }

    #if DEBUG
    @concurrent static func selfCheck() async {
        let town = CLLocationCoordinate2D(latitude: 1.3691, longitude: 103.8454)
        func first(_ q: String) async -> Sight? { await search(q, near: town).hits.first }
        assert(streets.count > 3000, "addresses.txt missing: \(streets.count)")
        let t0 = Date.now
        let block = await first("633 Ang Mo Kio Avenue 6")
        let ms = Int(Date.now.timeIntervalSince(t0) * 1000)
        assert(block?.name == "633 Ang Mo Kio Avenue 6" && block?.address == "Singapore 560633", "\(String(describing: block))")
        for q in ["blk 633 ang mo kio ave 6", "Ang Mo Kio Ave 6 Blk 633", "Blk 633 Ang Mo Kio Ave 6 #05-123 Singapore 560633", "560633", "S(560633)", "S560633"] {
            let hit = await first(q)
            assert(hit?.name == block?.name, "\(q): \(String(describing: hit?.name))")
        }
        let street = await search("orchard rd", near: town)
        assert(street.exact && street.hits.first?.name == "Orchard Road" && street.hits.first?.category == "street", "\(street.hits.map(\.name))")
        let typing = await search("633 ang mo k", near: town)
        assert(!typing.exact && typing.hits.contains { $0.name == block?.name }, "found while typing: \(typing.hits.map(\.name))")
        let six = await first("6 Ang Mo Kio Avenue 6")
        assert(six.map { $0.name.hasSuffix("Ang Mo Kio Avenue 6") } == true, "the street's own number isn't the house's")
        let missing = await search("99999 Orchard Road", near: town)
        assert(!missing.exact && missing.hits.first?.name == "Orchard Road", "an unknown number still finds the street")
        for q in ["", "12", "zzzz road", "park"] {
            let r = await search(q, near: town)
            assert(!r.exact, "\(q) isn't an address: \(r.hits.map(\.name))")
        }
        let mixed = await Discovery.find("633 ang mo kio ave 6", near: town)
        assert(mixed.first?.name == block?.name, "an exact address comes before places")
        let mall = await Discovery.find("gardens by the bay", near: town)
        assert(mall.first?.category != "street", "a place's name still finds the place first")
        let park = await Discovery.find("east coast park", near: town)
        assert(park.first?.category == "park", "the park, not the expressway: \(park.prefix(3).map(\.name))")
        print("Addresses: \(streets.count) streets, first search \(ms) ms")
    }
    #endif
}
