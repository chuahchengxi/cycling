# Bike Profiles Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The rider says what they ride: a regular bike, road bike, folding bike, power-assisted bicycle (PAB), e-scooter (PMD), tricycle or adaptive bike, or kids' bike. Time estimates and the ways a route may use follow from that. A PAB never gets a footpath, an e-scooter never gets a footpath or a road, and a tricycle never gets steps or narrow barriers.

> **Changed while building (2026-11-30):** e-scooters (PMDs) were dropped: OpenStreetMap can't tell Singapore's footpaths from shared paths, so almost no e-scooter trip had a legal way. PABs prefer roads, and push along footpaths (LTA: dismount and push) as walk-your-bike stretches the brief lists and the ride warns about. The PMD lines below are history.

**Do this one first.** The bundled hazards plan (`09`) and the night riding plan (`10`) both read the bike type.

**Architecture:**
- `BikeType` is a new enum stored in `RiderProfile`. It is Codable with a default, so old profiles still decode.
- `RideMode.planningSpeedKmh` (`Models/Models.swift:90`) stays the base. `BikeType.speedFactor` scales it, and `BikeType.maxKmh` caps it (25 km/h for PAB and PMD).
- `roads.bin` gains one flags byte per edge (format `RDG2`): footway, steps-adjacent, barrier, narrow (width < 1.2 m), lit (used by plan `10`). `RoadGraph.Profile.factors` is joined by a hard filter: an edge the bike may not use costs infinity.
- `PCNGraph` edges are park connectors, which every type may use. Nothing changes there.
- The bike type is chosen in the interests sheet and in Settings, and shows as a chip on the route brief.

**Tech Stack:** Python + osmium (`scripts/map/roads.py`), Swift/SwiftUI, iOS 18+, `selfCheck()` asserts (no XCTest target).

## Global Constraints

- **Fully offline** (see memory `offline-first`): rules are bundled code and data, never fetched.
- **Legal rules** (Singapore, LTA; check the current wording before shipping and cite it in Credits):
  - Bicycles: roads, cycling paths, park connectors and footpaths (10 km/h on footpaths).
  - PABs: no footpaths; roads, cycling paths and park connectors are allowed. Top speed 25 km/h.
  - E-scooters (PMDs): cycling paths and park connectors only. No footpaths, no roads. Top speed 25 km/h.
  - Folding bikes may go on trains and buses when folded. Plan 3's group ride and the future "bike and train" feature read `BikeType.foldable`.
- MainActor by default; routing stays `nonisolated` and runs in `Task.detached`.
- Default is `.regular`, so nothing changes for existing riders.

## Review Focus

1. **No dead ends for an e-scooter.** If no legal route exists, say so plainly ("No way there on cycling paths and park connectors"). Never fall back to a straight leg across a road.
2. **Old saves.** A `RiderProfile` JSON without `bike` decodes as `.regular` (selfCheck).
3. **Saved routes are re-planned with the current bike type** when it changed. The brief shows "Re-planned for your folding bike".
4. **The roads.bin format bump** is read by both the app and `--check`, and old `RDG1` files fail loudly in DEBUG.

---

### Task 1: The bike type in the profile

**Files:** Modify `cyclingskibidi/Features/Kit/RiderProfile.swift`, `Features/Kit/InterestsSheet.swift`, `Features/Settings/SettingsView.swift`

- [ ] `nonisolated enum BikeType: String, Codable, CaseIterable, Sendable { case regular, road, folding, pab, pmd, tricycle, kids }` with `label`, `kitIcon` (reuse `kit-icon-bike`, `kit-icon-bolt` …), `speedFactor` (road 1.15, folding 0.9, PAB 1.1, PMD 1.0, tricycle 0.75, kids 0.6), `maxKmh`, `foldable` and `allowed(_ flags: EdgeFlags, cls: UInt8) -> Bool`.
- [ ] `RiderProfile.bike: BikeType = .regular`, with a custom `init(from:)` that uses `decodeIfPresent`.
- [ ] Interests sheet: a "What do you ride?" row of Kit tiles, using the mode-tile style from `QuickRideView.modeTile` on the ride-tab branch. Settings: a `Picker` under "Your riding".
- [ ] selfCheck: old JSON decodes to `.regular`; the PMD rule bans the footway and road classes; the PAB rule bans footways only.

### Task 2: Edge flags in the road graph

**Files:** Modify `scripts/map/extract.py`, `scripts/map/roads.py` (+ `--check`), `cyclingskibidi/Routing/RoadGraph.swift`; regenerate `cyclingskibidi/roads.bin` (Git LFS)

- [ ] `extract.py`: keep the tags `footway`, `highway=footway|pedestrian`, `barrier` on nodes (cycle_barrier, bollard, kissing_gate), `width`, `lit`, `bicycle`.
- [ ] `roads.py`: write `RDG2` with a `flags: [UInt8]` array after `cls`. Bits: 0 footway, 1 barrier, 2 narrow, 3 lit, 4 unlit (lit=no).
- [ ] `RoadGraph`: read RDG2 and expose `flags`. `route(... bike:)` skips edges where `!bike.allowed(flags[e], cls: cls[e])`.
- [ ] selfCheck: a hand-built three-edge graph routes round a footway for `.pab`, and fails cleanly for `.pmd` when only a road joins A to B.

### Task 3: Routing and time estimates follow the bike

**Files:** Modify `cyclingskibidi/Routing/Routing.swift`, `Models/Models.swift`, `Features/Routes/QuickRideView.swift`, `RouteBuilderView.swift`, `RouteDetailView.swift`

- [ ] `Routing.plan(... bike: BikeType = .regular)` passes it to `RoadGraph` and scales the expected time: `min(mode.planningSpeedKmh * bike.speedFactor, bike.maxKmh)`.
- [ ] Every caller passes `profile.bike`. `Route` stores `bikeRaw` (optional; nil means planned before bike types existed).
- [ ] Brief: a `KitChip` showing the bike when it isn't `.regular`. Opening a route whose `bikeRaw` differs from today's bike re-plans once.
- [ ] selfCheck: the same waypoints for `.kids` take longer than for `.road`, and PAB and PMD never exceed 25 km/h.

### Task 4: Honest failure copy

- [ ] `RoutingError.noLegalWay(BikeType)`, shown as Kit's bubble: "No way there on cycling paths and park connectors. E-scooters can't use roads or footpaths."
- [ ] Device test: plan Jurong East → Clementi with each type, and screenshot the brief.
