# Park and walk: ride to bike parking, then walk to the door

## Intent

Tourists ride to a place they searched for, but can't leave a bike at the door. The ride
should end at bike parking near the place, then give turn-by-turn walking directions from
the parking to the place, all in one trip and fully offline. Bike parking spots should
also be easy to find in their own right.

## Goals

- A Ride-tab trip to a searched place ends at the best bike parking near it.
- The brief shows where you'll park ("Hillview MRT A1 · 28 racks · covered") and the walk
  after it ("then 4 min walk").
- In one trip, navigation rides to the parking, then switches to walking turn-by-turn to the
  place.
- Bundled and offline. Parking comes from LTA DataMall, with names, rack counts and cover,
  pulled at build time.

## Non-goals (v1)

- Live space availability. Nobody publishes it.
- Park-and-walk for routes drawn in the builder or saved multi-pin routes. Ride tab only.
- Walking back from the place to the bike.
- Recording the walk as part of the ride's stats.

## Anti-goals (a failure even if it works)

- Sending someone to parking that is a long walk away. Past about 400 m, ride to the door as today.
- Anything that needs a connection at ride time.
- Walking metres counted in ride distance, speed or moving time.
- Riding guidance during the walk: hazard, closure and fall alarms are ride things.

## Approaches considered

- **A. One trip in two parts (chosen).** One Route holds the ride and
  the walk. Navigation switches to walking at the parking. This is the smoothest for a
  tourist, and it costs the most, because the recorder and nav screen need a walking stage.
- B. Two trips chained: the finish screen offers "Walk to X". This reuses the most, but
  needs an extra tap and two separate screens.
- C. Hand the walk to Apple Maps. Ruled out because it needs a connection (offline first).

## Design

### 1. Parking data: `cyclingskibidi/bikeparking.json`

```json
{"source": "lta", "fetched": "2026-12-02", "spots": [{"name": "Hillview MRT A1",
  "lat": 1.36, "lon": 103.76, "racks": 28, "sheltered": false}]}
```
`racks` and `sheltered` are optional (left out when DataMall leaves them blank).
- `scripts/parking/lta.py` reads the key from `LTA_ACCOUNT_KEY` (never written to a file,
  never committed). It queries DataMall's v3 `BicycleParking` over a grid covering Singapore
  (radius `Dist` with overlap, paged with `$skip`), merges spots under 5 m apart, and writes
  the file. Re-run monthly. The app credits LTA DataMall with the `fetched` date
  (Singapore Open Data Licence).
- App: `BikeParking.swift` (`nonisolated enum BikeParking`) loads the file once, like
  `Hazards.bundled()`, with a cell index for "spots within r metres".

### 2. Walking graph: `cyclingskibidi/walk.bin`

`roads.bin` can't be reused. It leaves out steps and `bicycle=no` footways, which are exactly
the ways people walk, and its edges are one-way where streets are.
- `scripts/map/roads.py` also writes `walk.bin` in the same RDG2 format. It holds every
  `highway` way a person may walk (`foot != no`, not motorway, not `access=private`
  unless `foot=yes`), steps included, with **both directions on every edge**.
- In the app, `RoadNetwork.walkGraph()` loads it lazily, like `graph()`. Walking routes
  use `RoadGraph.route` with a new `.walk` profile where every class costs 1.0.
- Size budget: about 6 MB. If it comes out bigger, the builder trims it to ways within
  1 km of a parking spot and says so.

### 3. Picking the parking (planning)

In `QuickRideView.go(to:)`, before planning:
1. Take spots within 400 m straight-line of the destination.
2. For each (at most 8, nearest first), route a walk on `walk.bin`. Pick the shortest walk.
   Ties go to sheltered, then to more racks.
3. If none can be walked to within 500 m of walking, plan as today (ride to the door).
4. Otherwise ride waypoints = `[here, parking]`, plus a `WalkLeg { parking, polyline,
   steps, distance }`.

`RoutePlan` gains `walk: WalkLeg?`. `Route` gains optional `parkingData` and `walkLegData`
blobs (same pattern as `walkData`, so the SwiftData migration is additive) and
`var walkLeg: WalkLeg?`. The brief (RouteDetailView) shows the parking line and draws the
walk as a dashed line. It also has a **"Ride to the door instead"** toggle, which re-plans
without the walk leg.

### 4. Navigation: the walking stage

`RideRecorder` gains `stage: .riding | .walking`.
- **Arriving at the parking:** within 30 m of the ride line's end, the nav screen shows a
  card: "Park here: Hillview MRT A1 · 28 racks · covered. Lock up, then walk 4 min to X."
  It has a **Start walking** button, and the voice says it once. It's a tap, not automatic,
  because locking up takes time and a fix near the end could fire it while still riding.
- **Start walking:** ride stats freeze. Distance, moving time and track stop accruing to
  the ride. The recorder swaps in the walk leg's polyline, cumulative distances and steps.
  Hazard, closure, no-bike, Kit-pick and fall alerts are off. Turn announcements continue
  using the walking steps. Off route means the walk re-plans on `walk.bin` from the fix
  to the destination.
- **Arriving:** within 20 m of the destination, the screen says "You've arrived at X" and
  ends the trip as Stop does today. The saved `Ride` holds only the riding part.
- **Skip the walk:** Stop works as today at any point.

### 5. Finding parking on its own

The map already shows `bikeParking` places from OSM. Instead, search ("bike parking
near Chinatown") and the parking pins read from `bikeparking.json`, so tourists see names,
racks and cover. Builder's call how to merge it with `places.json`'s bikeParking entries,
so the same spot doesn't show twice.

## Build order

1. LTA DataMall pull, parking file and loader, with a self-check and the credit line.
2. `walk.bin` and walk routing, with a self-check (a known walk that uses steps).
3. Choosing parking at planning time, Route persistence, and the brief showing park and walk.
4. Walking stage in navigation.
5. Bike parking in search and on the map, from `bikeparking.json`.

Steps 1 to 3 are the groundwork: they work and ship without the walking stage.
Until step 4 lands, a planned trip ends at the parking, and the brief shows the walk.

## Left to the builder

- Grid spacing and overlap for the LTA fetch, and DataMall's rate limits.
- How walking turn instructions are worded, reusing `PCNRouting.steps` where it fits.
- Exact card styling (KitBubble / Kit colours, as elsewhere in the nav screen).
- Self-checks follow the project pattern: `assert`-based `selfCheck()` under `#if DEBUG`.
