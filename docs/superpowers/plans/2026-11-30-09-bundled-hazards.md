# Bundled Hazards Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Hazards that every rider meets are known before anyone marks them, and they ship with the app:
- **dismount points:** `bicycle=dismount`, mostly bridges, underpasses and town-centre stretches
- **busy crossings without lights:** where a route crosses a primary or bigger road at an uncontrolled crossing
- **toilets and water:** already bundled, but they should be easy to find mid-ride

The route brief counts them, the ride warns before them, and routing prefers to avoid the crossings.

**Depends on:** `08-bike-profiles` (edge flags in `roads.bin`, and `BikeType` for the bike rules; e-scooters were dropped in 08). Build after it.

**Architecture:**
- A new build script, `scripts/map/hazards.py`, writes `cyclingskibidi/hazards.json`: `{"points": [{"kind": "dismount"|"crossing", "name", "lat", "lon", "road"?}]}`, clipped to Singapore and sorted, the same way `nobike.py` does it.
- `Hazards.swift` loads it once (like `Closures.bundled()`, `Routing/Closures.swift:84`). `Hazards.along(polyline)` snaps the points to the line with `Geo.snap`, keeping lateral < 15 m.
- `RideRecorder.checkAlarms` (`Features/Navigate/RideRecorder.swift` ~582) gets two new `KitAlarm.Kind`s: `.dismount` and `.crossing`.
  - Both warn at `warnDistance`, with a phone tap and a watch tap (`WatchLink.warn`).
  - `.dismount` takes over the screen like `.walk` does.
  - `.crossing` only warns, it never takes over, so the screen isn't flooded.
- Routing: `RoadGraph` and `PCNRouting` add a fixed cost per crossing node, the same way the walk-zone extra works (`PCNGraph.walkExtraMeters`), so a signalled crossing 100 m away wins.
- Rest stops: `RestStops.swift` already clusters water and toilets near the line. Add a "Nearest water / toilet" button to the ride screen's ⋯ menu that answers from the bundled data.

**Tech Stack:** Python + osmium, Swift/SwiftUI, iOS 18+, `selfCheck()` asserts.

## Global Constraints

- Fully offline (memory `offline-first`). OSM data is © OpenStreetMap contributors (ODbL); add it to Credits.
- "It's not there" silences a bundled hazard for this ride, just like closures do (spec section 7). Three silences from three different rides could hide it for good. That's a follow-up, not v1.
- Kit's copy: "Dismount: Kallang Riverside bridge", "Busy crossing ahead: no lights at Jurong East St 21". Spell roads out in full.
- Respect the "Beep and buzz before an alarm" setting.

## Review Focus

1. **Noise:** a ride through a town centre must not warn every 50 m. Merge crossings within 60 m into one, and give at most one crossing warning per 300 m.
2. **Crossings the route doesn't use:** a crossing beside the line on a road the rider never crosses must not warn. Only count points where the route's polyline actually crosses the road geometry (test with a parallel road).
3. **Signalled crossings** are never flagged: the node or its way has `crossing=traffic_signals`, or a `highway=traffic_signals` node is within 20 m.
4. **Old routes** without hazard data still show them, because hazards are looked up live from the bundle, never saved into the route.

---

### Task 1: hazards.json

**Files:** Create `scripts/map/hazards.py` (+ `--check`); modify `scripts/map/extract.py`, `scripts/map/README.md`; create `cyclingskibidi/hazards.json`

- [ ] `extract.py` keeps the nodes and ways tagged `bicycle=dismount`, `highway=crossing` (with `crossing=*`) and `highway=traffic_signals`.
- [ ] `hazards.py`:
  - dismount: use way midpoints and named ends
  - crossings: uncontrolled or unmarked crossing nodes on `primary|trunk|secondary`, with signalled ones dropped (Review 3) and neighbours merged (Review 1)
- [ ] `--check`: a fixture with a signalled crossing and a plain one keeps only the plain one, and the output is deterministic.

### Task 2: Load and snap

**Files:** Create `cyclingskibidi/Routing/Hazards.swift`

- [ ] `nonisolated enum Hazards { static func bundled() -> [Hazard]; static func along(_ line: [Coord], cumulative: [Double]) -> [(Hazard, along: Double)] }`
- [ ] selfCheck: a point 10 m off the line is kept and one 40 m off is dropped; the results come back in route order.

### Task 3: Brief and ride

**Files:** Modify `Features/Navigate/KitAlarm.swift`, `RideRecorder.swift`, `Features/Routes/SheetView.swift`

- [ ] `KitAlarm.Kind.dismount`, `.crossing`, with titles and buttons. `.crossing` is warn-only: it gets added to `warnedAlarms` but never `shownAlarms`.
- [ ] `RideRecorder`: append bundled hazards to the alarm `candidates`.
- [ ] Brief (`SheetView`): one Kit line, "2 dismount points and 3 busy crossings on this route", which opens a list.
- [ ] Extend the RideRecorder selfChecks (~line 852): a crossing warns once and never takes over; a dismount takes over.

### Task 4: Routing prefers signalled crossings

**Files:** Modify `Routing/RoadGraph.swift`, `Routing/PCN/PCNRouting.swift`

- [ ] Add a crossing extra (a starting value of 120 m, tagged `ponytail:` to tune on rides) when a leg passes within 10 m of a crossing node.
- [ ] selfCheck: given a 100 m detour to a signalled crossing, the planner takes it.

### Task 5: Nearest water / toilet mid-ride

- [ ] Ride ⋯ menu: "Nearest water" and "Nearest toilet". Answer from `RestStops`/`Discovery.places`, then add it as a stop and re-plan (`RideRecorder` reroute path).
