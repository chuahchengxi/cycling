# Park and Walk Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Ride-tab trip to a searched place ends at the best bike parking near it. The same trip then walks turn-by-turn to the place, fully offline.

**Architecture:**
- Two new bundled files. `bikeparking.json` holds parking spots from LTA DataMall (v3 Bicycle Parking), pulled at build time. `walk.bin` is a walking graph in the existing RDG2 format, with every edge two-way and steps included.
- `QuickRideView.go(to:)` picks the parking with the shortest walk and rides to it. It stores a `WalkLeg` (parking, destination, line, steps) on the `Route`.
- `RideRecorder` gains a walking stage that swaps the walk leg's line and steps in, and freezes ride stats.

**Tech Stack:** Swift 6 / SwiftUI / SwiftData, iOS 27 simulator; Python 3 + `osmium` (build-time scripts); `assert`-based `selfCheck()` under `#if DEBUG`, wired in `App/cyclingskibidiApp.swift:50-102`.

**Spec:** `docs/superpowers/specs/2026-12-01-park-and-walk-design.md`

## Global Constraints

- Offline at ride time: no network calls from the app. Only `scripts/parking/lta.py` (build time) goes online.
- Parking counts only if it's within **400 m** straight-line of the destination. Check at most the **8** nearest. Reject any walk over **500 m**. If none are left, ride to the door (today's behaviour).
- Tie-break between equal walks: sheltered first, then more racks.
- A walk under **20 m** means the place is the parking: ride straight to it, with no walk leg.
- Parking card trigger: within **30 m** of the ride line's end. Arrival: within **20 m** of the destination.
- `walk.bin` budget was about **6 MB**; it's 14 MB (see Task 2). A parking-distance trim saves only ~10%.
- The LTA key comes only from env var `LTA_ACCOUNT_KEY`. It's never written to a file or committed.
- Walking metres are never added to `Ride.distanceMeters`, `movingSeconds`, `maxSpeed` or `trackData`.
- New files are picked up automatically, because the target uses synchronized folders (no pbxproj edits).
- Copy: "Park here: {name} · {racks} racks · covered" (drop the parts that are missing), "Lock up, then walk {n} min to {place}.", "Start walking", "You've arrived at {place}", "Ride to the door instead".
- Build: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -scheme cyclingskibidi -destination 'generic/platform=iOS Simulator' -configuration Debug build` → `** BUILD SUCCEEDED **`.
- Self-checks: install on an iOS 27 simulator and launch with `xcrun simctl launch --console-pty <sim> nailong.cyclingskibidi`. Pass = the process is still alive after ~20 s, with no "Assertion failed" in the console.

## Review Focus

1. **Destination that is itself parking** (the rider searched "bike parking"): the walk is ~0 m. Expect a ride straight to it, with no walk leg (tested in Task 3).
2. **Parking across a river or expressway:** close in a straight line but a long walk. The 500 m walk cap must reject it (tested in Task 3 with a far-walk stub).
3. **Re-plan on the brief** (bike change, lit route, closure re-plan): this must keep the walk leg, not wipe it (tested in Task 3: `apply` leaves `walkLegData` alone).
4. **Off route while walking:** the re-plan must use `walk.bin` to the destination, never the bike router to the parking (tested in Task 4).
5. **Old saved routes** with no `walkLegData` must load and ride exactly as before (tested in Task 3: a nil decode yields `walkLeg == nil`).

---

### Task 1: Bundled bike parking (LTA DataMall)

**Files:**
- Create: `scripts/parking/lta.py` (**done**), `cyclingskibidi/bikeparking.json`, `cyclingskibidi/Routing/BikeParking.swift`
- Modify: `cyclingskibidi/App/cyclingskibidiApp.swift` (add `BikeParking.selfCheck()` after `Hazards.selfCheck()`)
- Modify: `cyclingskibidi/Features/Marks/MarksView.swift` (`CreditsView`: a "Bike parking" credit group)

**Interfaces:**
- Produces:
  - `nonisolated struct ParkingSpot: Sendable, Codable, Equatable { let name: String; let lat, lon: Double; let racks: Int?; let sheltered: Bool?; var coord: Coord }`
  - `nonisolated enum BikeParking { static func decode(_ data: Data) -> [ParkingSpot]; static func bundled() -> [ParkingSpot]; static var fetched: String?; static func near(_ c: Coord, within metres: Double, in spots: [ParkingSpot] = bundled()) -> [ParkingSpot] }`. `near` is sorted nearest first.
  - File format: `{"source": "lta", "fetched": "YYYY-MM-DD", "spots": [{"name", "lat", "lon", "racks"?, "sheltered"?}]}`, with spots sorted by (lat, lon).

- [x] **Step 1: `scripts/parking/lta.py` with `--check`.** Done. `python3 -I scripts/parking/lta.py --check` → `lta checks passed (600 query centres)`. It covers:
  - Queries `GET https://datamall2.mytransport.sg/ltaodataservice/v3/BicycleParking?Lat=…&Long=…&Dist=1.5` with header `AccountKey: $LTA_ACCOUNT_KEY`. It exits with a clear message if the variable is unset, and never prints the key or the headers.
  - Spaces query points under √2 × Dist apart across lat 1.15–1.48, lon 103.59–104.10, and checks that no point in that box is left uncovered.
  - Pages with `$skip` while a page returns 500 records. If DataMall ignores `$skip` (the same page comes back), it splits that circle into 4 smaller ones, down to 0.2 km. Sleeps 0.6 s between calls, caps each call at 45 s, and retries on 429, 5xx or timeout. Finished query points are saved to `scripts/parking/.cache/` (gitignored), so a stopped run resumes.
  - Maps `Description` → name, `RackCount` → racks, and `ShelterIndicator == "Y"` → sheltered. Spots under 5 m apart are merged, keeping the one with more racks.
  - Refuses to write the file if fewer than 1,000 spots come back.
- [x] **Step 2: Pull the data.** Done 2026-12-02: 26,039 spots. The user runs this in their own terminal, so the key never enters the chat or the shell history: `read -s LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY && python3 -I scripts/parking/lta.py`. Expected: several thousand spots, and `cyclingskibidi/bikeparking.json` is written. Re-run monthly to match LTA's refresh.
- [x] **Step 3: Write `BikeParking.selfCheck()` (failing).**
  - `decode` of an inline two-spot JSON with one spot missing `racks` → 2 spots, `racks == nil` on the second.
  - `decode` of garbage → `[]`.
  - `near(Coord(lat: 1.30, lon: 103.80), within: 400, in: [a at 300 m, b at 100 m, c at 600 m]).map(\.name) == ["b", "a"]`.
  - `bundled().count >= 1000`, and `fetched` is non-nil.
- [x] **Step 4: Implement `BikeParking.swift`.** Names are tidied in `decode` (`displayName`): postal-code ids → "Bike racks", `_YB` → "… (yellow box)", title case keeping codes and acronyms. Load is ~160 ms (debug), so call `bundled()` off the main actor (Task 3's async `choose` does). Load once like `Hazards.cached` (`Routing/Hazards.swift:52`). For `near`, a bounding-box prefilter, then `Geo.distance`. A linear scan is fine; mark it `// ponytail: linear scan, cell index if spots grow past ~20k`.
- [x] **Step 5: Attribution (licence requirement).** In `CreditsView` (`MarksView.swift:116`), add `creditGroup("Bike parking")` with: "Contains information from Bicycle Parking accessed on {BikeParking.fetched} from LTA DataMall, which is made available under the terms of the Singapore Open Data Licence version 1.0."
- [x] **Step 6: Build, run the self-checks.** Expected: `** BUILD SUCCEEDED **` and the app stays alive.
- [x] **Step 7: Commit.** `git add scripts/parking cyclingskibidi/bikeparking.json cyclingskibidi/Routing/BikeParking.swift cyclingskibidi/App/cyclingskibidiApp.swift cyclingskibidi/Features/Marks/MarksView.swift && git commit -m "feat(parking): bundle LTA DataMall bike parking"`. Before committing, check that `git diff --cached` contains no key.

### Task 2: Walking graph and walk routing

**Files:**
- Modify: `scripts/map/extract.py:78` (add `"foot"` to the road `keep` tuple)
- Modify: `scripts/map/roads.py` (add `walkable(tags)` and `write_walk(L)`, called from `main`; add to `check()`)
- Create: `cyclingskibidi/walk.bin`
- Modify: `cyclingskibidi/Routing/RoadGraph.swift` (`Profile.walk`; `RoadNetwork.walkGraph()`; `RoadGraph.selfCheckWalk()`)
- Modify: `cyclingskibidi/App/cyclingskibidiApp.swift` (`Task { await RoadGraph.selfCheckWalk() }`)

**Interfaces:**
- Produces:
  - `RoadGraph.Profile.walk`, with `factors` all `1.0` (7 entries).
  - `static func walkGraph() async -> RoadGraph?` on `RoadNetwork`: lazy, single-flight, the same shape as `graph()` (`RoadGraph.swift:360`), but with no `markCrossings`.
  - `static func walk(_ a: Coord, _ b: Coord) async -> [Coord]?` on `RoadNetwork`: `walkGraph()?.route(a, b, profile: .walk)`.

- [x] **Step 1: Write the failing checks in `roads.py check()`.**
  - `walkable({"highway": "steps"})` → True.
  - `walkable({"highway": "footway", "bicycle": "no"})` → True.
  - `walkable({"highway": "motorway"})` → False.
  - `walkable({"highway": "residential", "foot": "no"})` → False.
  - `walkable({"highway": "service", "access": "private"})` → False.
  - `walkable({"highway": "service", "access": "private", "foot": "yes"})` → True.
  - `walkable({"highway": "pedestrian", "area": "yes"})` → True. A pedestrian plaza is walkable, so use its outline.
  - Run it. Expected: it fails.
- [x] **Step 2: Implement `walkable` and `write_walk`.**
  - The class map is `CLASS` plus `steps: 1`. Every edge is two-way. Flags are `0`.
  - Reuse the rdp, component pruning and RDG2 writer already in `main`. Factor the writer into `write_graph(path, coords, edges)` so both outputs share it.
  - Add `"foot"` to the `keep` tuple in `extract.py:78`, then regenerate the pickle: `python3 -m venv .venv && .venv/bin/pip install osmium`, then `.venv/bin/python -I scripts/map/extract.py sg.osm.pbf layers.pickle`.
  - Run `--check`, then `python -I scripts/map/roads.py layers.pickle`. Expected: both `roads.bin` and `walk.bin` are written; print the `walk.bin` size. **Do not re-run other builders.**
  - `roads.bin` must be byte-identical to before: `git diff --stat cyclingskibidi/roads.bin` shows nothing. Over 6 MB → apply the 1 km trim from Global Constraints. **As built: 14 MB, untrimmed.** With 26k LTA spots, a 600 m or 1 km trim keeps ~90% of nodes, so it isn't worth it. roads.bin stayed byte-identical.
- [x] **Step 3: Write `RoadGraph.selfCheckWalk()` (failing).** As built: two-way edges are checked in `roads.py --check` (a Swift toy can't test what the script emits); Swift checks `.walk` factors are all 1.0, walk.bin has more nodes than roads.bin, and the Merlion walk (706 m vs 585 m crow).
  - A tiny in-memory RDG2 graph (build one the way `selfCheckBikes` does at `RoadGraph.swift:266`) with a one-way-only edge: `.walk` still routes against it, because the script emits both directions.
  - Real data: `await RoadNetwork.walk(Coord(lat: 1.2868, lon: 103.8545), Coord(lat: 1.2897, lon: 103.8501))` (Merlion → Raffles Place area) is non-nil, and shorter than 1.6 × the straight-line distance.
- [x] **Step 4: Implement `.walk`, `walkGraph()` and `walk(_:_:)`.** Build, run the self-checks. Expected: success, and the app stays alive.
- [x] **Step 5: Commit.** `git commit -m "feat(walk): bundled walking graph and walk routing"` (extract.py, roads.py, walk.bin, RoadGraph.swift, app file).

### Task 3: Plan to parking, persist the walk, show it on the brief

**Files:**
- Create: `cyclingskibidi/Routing/ParkAndWalk.swift`
- Modify: `cyclingskibidi/Routing/Routing.swift` (`RoutePlan.walk`; `Route.make` writes it; `apply` does not touch it)
- Modify: `cyclingskibidi/Models/Models.swift:~201` (`var walkLegData: Data?` and `var walkLeg: WalkLeg?` on `Route`)
- Modify: `cyclingskibidi/Features/Routes/QuickRideView.swift:184-208` (`go(to:)`)
- Modify: `cyclingskibidi/Features/Routes/RouteDetailView.swift` and `SheetView.swift` (parking line, dashed walk line, door toggle)
- Modify: `cyclingskibidi/App/cyclingskibidiApp.swift` (`Task { await ParkAndWalk.selfCheck() }`)

**Interfaces:**
- Consumes: `BikeParking.near`, `RoadNetwork.walk`, `PCNRouting.steps(from:pcn:roads:)` (`Routing/PCN/PCNRouting.swift:120`).
- Produces:
  - `struct WalkLeg: Codable, Sendable, Equatable { let parking: ParkingSpot; let destination: Coord; let destinationName: String; let polyline: [Coord]; let steps: [StoredStep]; let distance: Double; var minutes: Int }`. `minutes` = `max(1, round(distance / (5000/60)))`.
  - `enum ParkAndWalk { static let searchRadius = 400.0, maxWalk = 500.0, maxCandidates = 8; static func choose(for destination: Coord, name: String, spots: [ParkingSpot] = BikeParking.bundled(), walk: (Coord, Coord) async -> [Coord]?) async -> WalkLeg? }`. Pass `walk` in so tests can stub it. Production passes `RoadNetwork.walk`.
  - `RoutePlan.walk: WalkLeg?`. `Route.walkLeg` decodes `walkLegData` (nil → nil).

- [x] **Step 1: Write `ParkAndWalk.selfCheck()` (failing), with a stub `walk` that returns `[a, b]` scaled by a per-spot factor.**
  - With spots at 100 m (unsheltered, 10 racks), 100 m (sheltered, 4 racks) and 300 m, the result is the sheltered 100 m spot. The tie goes to shelter.
  - A spot 350 m straight-line whose stubbed walk is 900 m (river): with nothing else around → `nil`. *(Review Focus 2.)*
  - A spot 2 m from the destination → `nil` (walk under 20 m means ride to it). *(Review Focus 1.)*
  - A spot at 450 m only → `nil` (outside 400 m).
  - A `Route` with `walkLegData == nil` → `walkLeg == nil`. *(Review Focus 5.)*
  - After `route.apply(otherPlan)`, `route.walkLeg` is unchanged. *(Review Focus 3.)*
  - `WalkLeg.minutes` for 400 m → 5.
- [x] **Step 2: Implement `ParkAndWalk.choose`, `WalkLeg`, `RoutePlan.walk`, `Route.walkLegData`/`walkLeg`, and `Route.make`** writing `walkLegData = plan.walk.map(Blob.encode)`.
  - Rank by walk distance, then sheltered, then racks.
  - Steps come from `PCNRouting.steps(from: line, roads: walkGraph)`.
  - Build, run the self-checks. Expected: they pass.
- [x] **Step 3: Wire `QuickRideView.go(to:)`.**
  - Call `ParkAndWalk.choose` first. If there's a leg, waypoints = `[here, leg.parking.coord]`, `plan.walk = leg`, and the route name stays `"To \(place.name)"`.
  - If `nil`, keep today's path unchanged.
  - Build.
- [x] **Step 4: Update the brief.**
  - When `route.walkLeg` is set, SheetView shows a row: `"Park here: {name} · {racks} racks · covered"`, then `"then {minutes} min walk to {destinationName}"`.
  - The map draws `walkLeg.polyline` as a dashed line, the same style the PAB `walkSegments` use, if there is one, otherwise a dashed `MKPolyline` overlay.
  - A `"Ride to the door instead"` button re-plans with waypoints `[waypoints.first, walkLeg.destination]` and sets `walkLegData = nil`.
  - Build, then check it in the simulator: search a place with parking nearby (e.g. "Chinatown"), and confirm the row, the dashed line, and that the toggle removes both.
  - As built: `-demo:ride-park` / `-demo:ride-park-full` plan a trip to Chinatown on launch (set the sim location first). Checked: "Park here: Chinatown MRT E · 30 racks, then 1 min walk". `WalkLeg` isn't Equatable (`StoredStep` isn't), so the checks compare fields. Equal walks = within 10 m.
- [x] **Step 5: Commit.** `git commit -m "feat(parking): ride to the nearest bike parking and show the walk"`

### Task 4: Walking stage in navigation

**Files:**
- Modify: `cyclingskibidi/Features/Navigate/RideRecorder.swift` (stage, `startWalking()`, walk reroute, arrival, `selfCheckWalk()`)
- Modify: `cyclingskibidi/Features/Navigate/NavigateView.swift` (park card, walking banner, arrival)
- Modify: `cyclingskibidi/App/cyclingskibidiApp.swift` (`RideRecorder.selfCheckWalk()`)

**Interfaces:**
- Consumes: `Route.walkLeg`, `RoadNetwork.walk`, `PCNRouting.steps`.
- Produces, on `RideRecorder`:
  - `enum Stage { case riding, walking }`, `private(set) var stage: Stage = .riding`
  - `private(set) var walkLeg: WalkLeg?` (set in `load(route:)`)
  - `var atParking: Bool`: riding, a leg exists, and the last fix is ≤ 30 m from `polyline.last`
  - `private(set) var arrived = false`
  - `func startWalking()`: the stage becomes `.walking`. It swaps `polyline`, `cumulative` and `steps` to the leg's, resets `stepIndex`, `distanceAlong`, `searchIndex` and `offRoute`, and clears `nearHazard`, `obstacleAlarm` and `passingSight`.
  - `RideRecorder.walkReplan: (Coord, Coord) async -> [Coord]?`, which defaults to `RoadNetwork.walk` and is a seam for the checks.

- [x] **Step 1: Write `RideRecorder.selfCheckWalk()` (failing), feeding fixes the way `selfCheckState` does.**
  - Load a route with a 2-point ride line and a walk leg. A fix 25 m from the ride end → `atParking == true`; at 40 m → `false`.
  - After `startWalking()`, feed fixes 50 m apart along the walk. `distance`, `movingSeconds`, `maxSpeed` and the `track` count are unchanged from the moment walking started.
  - While walking, a fix 15 m from `walkLeg.destination` → `arrived == true`.
  - While walking, 3 off-route fixes → `walkReplan` is called with `(fix, walkLeg.destination)`, and the bike `Routing.plan` reroute is **not** called. Assert via a flag set in a stubbed `onReroute`. *(Review Focus 4.)*
  - While walking, hazard, no-bike, alarm and Kit-pick checks don't fire: put a bundled-style hazard on the walk line, and `nearHazard` stays nil.
  - `reset()` returns `stage` to `.riding` and sets `arrived` to `false`.
- [x] **Step 2: Implement it in `RideRecorder`.**
  - In the fix handler, when `stage == .walking`, skip stat accrual and the ride-only checks.
  - Off-route while walking calls `walkReplan`. Its line replaces `polyline` and its steps come from `PCNRouting.steps`.
  - Arrival sets `arrived` and announces `"You've arrived at {destinationName}"` once.
  - Fall detection stops on `startWalking()` (`endFall(stopMonitor: true)`).
  - Build, run the self-checks. Expected: they pass.
- [x] **Step 3: Update `NavigateView`.**
  - While `atParking`, show a KitBubble card: `"Park here: …"` / `"Lock up, then walk {n} min to {place}."`, with a primary `"Start walking"` → `recorder.startWalking()`. The voice says the card text once.
  - While walking, the banner shows the walking turn, and the stats row shows only distance to go and arrival.
  - On `arrived`, show `"You've arrived at {place}"` with a Done button that calls the existing `end()` (`NavigateView.swift:437`).
  - Build. Check it in the simulator with a simulated GPX along a quick route that has parking: the card shows, walking turns appear, and arrival ends the trip. The saved Ride's distance equals the ridden part only.
  - As built: `-demo:ride-park-go` plans to Chinatown and starts the ride; moving the sim to the parking shows the card (checked). Walking, re-plan and arrival are covered by `selfCheckWalk()` feeding real `consume()` fixes, not by tapping through the sim. `atParking` measures to the parking spot itself (same as the ride end, and still right after a bike reroute).
- [x] **Step 4: Commit.** `git commit -m "feat(walk): walk turn-by-turn from the bike parking to the door"`

### Task 5: Bike parking in search and on the map

**Files:**
- Modify: `Discovery` (wherever it loads `places.json`'s `bikeParking` entries)

**Interfaces:**
- Consumes: `BikeParking.bundled()` from Task 1.

- [x] **Step 1: Write the self-check (failing).** Take the bundled spot nearest Hillview MRT (1.3627, 103.7674). `Discovery.search("bike parking", near:)` returns that spot's name exactly once.
- [x] **Step 2: Implement it.**
  - `Discovery` stops showing `places.json`'s `bikeParking` entries. Instead it adds one `Sight(category: "bikeParking")` per `BikeParking.bundled()` spot, named with its racks and cover, so the same spot never shows twice.
  - Build, run the self-checks.
  - As built: racks and cover go in `Sight.address` ("30 racks · covered"), shown on Ride-tab parking results. Places grew 10k → 36k, so search text is now built once (`searchIndex`): 37 ms a search in debug, after a 157 ms first build. `RoutePlace.name` skips parking, or every end would read "Near Bike racks". `-demo:ride-search-parking` shows the results.
- [x] **Step 3: Commit.** `git commit -m "feat(parking): LTA bike parking in search and on the map"`
