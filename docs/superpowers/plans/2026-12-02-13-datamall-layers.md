# LTA DataMall Map Layers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Use LTA DataMall's map layers, pulled at build time, to make routing, warnings and walks match LTA's own records where OSM is vague. That means real cycling paths vs footpaths, real traffic lights, overhead bridges, school and silver zones, covered walkways and MRT exits. Everything stays offline.

**Architecture:**
- One pull script, `scripts/datamall/pull.py`, fetches the layers this plan uses into `datamall/` (gitignored). It also has a stdlib shapefile reader and SVY21 → WGS84 conversion, which every later task imports.
- Each task changes one existing build output: `roads.bin`, `walk.bin`, `hazards.json`, `places.json` or `tiles.pack`. It does this by matching LTA geometry onto what's already there. The app code changes only where a new flag or hazard kind needs showing.
- No LTA layer replaces OSM. LTA corrects or adds facts on top of the OSM graph and map.

**Tech Stack:** Python 3 stdlib for the pull, shapefiles and SVY21 (no new dependencies). `.venv` (osmium, shapely, pillow, numpy) for the existing map builders. Swift 6 / SwiftUI, with `assert`-based `selfCheck()` under `#if DEBUG`.

**Branch:** `feat/datamall-layers`, stacked on `feat/park-and-walk` until PR #12 merges, because Tasks 6 and 7 use `walk.bin` and `ParkAndWalk`. Rebase onto main once #12 is in.

## What the layers hold (inspected 2026-12-02)

All are SHP in **SVY21** (`PROJCS["SVY21"…]`), refreshed quarterly. API: `GET https://datamall2.mytransport.sg/ltaodataservice/GeospatialWholeIsland?ID=<LayerID>` with an `AccountKey` header. It returns a `Link` to a zip that expires after 15 minutes (guide v6.11, §2.22, Annex E). The same zips are public on the static-data page under dated names (`CyclingPath_Oct2026.zip`). The API's IDs don't change, so the script uses the API.

| Layer ID | Geometry | Records | Useful fields |
|---|---|---|---|
| `CyclingPath` | lines | 5,510 | `WIDTH`, `IS_SHARING` (Y 2,333 / N 3,094), `ONEWAY` (FT 330), `TYP_MATERI`. Park connectors are excluded. |
| `Footpath` | lines | 111,175 | geometry only |
| `CoveredLinkWay` | polygons | 7,183 | geometry only |
| `TrafficLight` (file `TrafficSignalAspect`) | points | 45,098 | `TYP_CD` (G, P, N, H, F, R, PC, T… meanings **not documented**), `BEARG_NUM`, `RD_CD` |
| `RoadCrossing` | lines | 9,702 | geometry only (crossing type **not documented**) |
| `PedestrainOverheadbridge_UnderPass` (LTA's spelling) | polygons | 771 | `TYP_CD` (PO overhead 675, PU underpass 75, FB/PB/EB), `SHLTR_IND` (Y 504), `BCYL_WHL_R` wheel ramp (Y 23), `LIFT_IND` (Y 18) |
| `SchoolZone` | polygons | 211 | `SITENAME` ("Tampines North Primary School") |
| `SilverZone` | polygons | 50 | `SITENAME` ("WEST COAST DRIVE") |
| `TrainStationExit` | points | 613 | `stn_name`, `exit_code` ("Exit A") |
| `RoadSectionLine` | lines | 15,354 | `RD_CATG_NA` (CAT1 expressway 312 … CAT5 local 6,602), `RD_CD` code. **No road names.** |

Not used: `RoadHump` (3,779 lines, geometry only) is a road-surface detail for drivers. The other 24 layers (lane and arrow markings, lamp posts, kerb lines, ERP gantries…) aren't relevant to riders.

**Can DataMall replace the map tiles? No.** `tiles.pack` draws land, water, coastline, parks, buildings, land use, and road and place labels from OSM. DataMall has none of those. `RoadSectionLine` carries road category codes but no names. What DataMall *can* do is add to the tiles: Task 8 draws LTA's cycling paths and covered walkways on the existing OSM map.

## Global Constraints

- Offline at ride time. Only `scripts/datamall/pull.py` (build time) goes online.
- The key comes only from env var `LTA_ACCOUNT_KEY`, entered with `read -s` in the user's own terminal. It's never written to a file, printed or committed, and never pasted into chat. Same as `scripts/parking/lta.py`.
- `datamall/` (raw zips and shapefiles) is gitignored. Only the built outputs ship.
- **Licence before shipping:** confirm DataMall's terms put the geospatial layers under the Singapore Open Data Licence v1.0, as for bike parking (Task 0, Step 4). The Credits screen gets one line naming every layer used and its pull date.
- Same input, same bytes: rebuilding from the same `datamall/` and `layers.pickle` changes nothing.
- Each rebuilt data file is committed in its own `data:` commit, as `scripts/map/README.md` asks. Every builder prints how many edges or points LTA changed, and the commit message carries those counts.
- Matching thresholds (metres, angles) are hand-set. Mark each with `# ponytail:` naming what to tune, and write a review GeoJSON (`datamall/review/<task>.geojson`, gitignored) of a sample of the changes so they can be eyeballed in geojson.io.
- Unknown LTA codes (`TrafficLight.TYP_CD`, `RoadCrossing` types) are never guessed into behaviour. Count them, use only what's documented or obvious, and leave a note.
- Build: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -scheme cyclingskibidi -destination 'generic/platform=iOS Simulator' -configuration Debug build` → `** BUILD SUCCEEDED **`.
- Self-checks: launch on an iOS 27 sim with `-selfcheck`. Pass = alive after ~30 s, with no "Assertion failed".

## Review Focus

1. **Parallel paths (Task 1):** in Singapore a cycling path often runs 1–3 m beside a footpath. Matching must not mark the footpath as a cycling path, or the reverse. Test it with a two-line fixture 2 m apart.
2. **Unknown signal types (Task 2):** a crossing counts as signalled if *any* LTA signal head is close. A car-only signal head next to a crossing with no pedestrian lights would wrongly silence a warning. Check the review sample.
3. **Bridge hazards on bridges not ridden (Task 3):** a route passing *under* an overhead bridge must not get "carry your bike". Only a route whose line runs along the bridge polygon (enters and leaves it on a footway) counts.
4. **Coordinate conversion (Task 0):** one wrong SVY21 constant shifts everything by metres. The checks use an exact origin round trip, plus a cross-dataset check against bike parking, which LTA publishes in WGS84.
5. **Data drift:** quarterly refreshes can add or rename fields. Every reader asserts the fields it uses exist, and fails the build with the layer name instead of producing empty output.

---

### Task 0: Pull, read and convert DataMall layers

**Files:**
- Create: `scripts/datamall/pull.py`, `scripts/datamall/shp.py`, `scripts/datamall/svy21.py`
- Modify: `.gitignore` (`datamall/`)

**Interfaces:**
- `pull.py [LayerID ...]`: for each ID in `LAYERS` (the ten in the table above) or given IDs, it calls the API, downloads the zip from `Link` within 15 minutes, unzips it to `datamall/<LayerID>/`, and writes `datamall/<LayerID>/fetched.txt` (YYYY-MM-DD). Same key rules, retries and 45 s per-call cap as `scripts/parking/lta.py` (reuse its `get` pattern; never print the key or headers).
- `shp.read(path) -> list[(geometry, attrs)]`: shape types 1 (point), 3 (polyline, a list of parts) and 5 (polygon, a list of rings), plus the `.dbf` attributes as `str`, stripped. Stdlib only (`struct`).
- `svy21.to_wgs84(n, e) -> (lat, lon)` and `svy21.from_wgs84(lat, lon) -> (n, e)`: Transverse Mercator on WGS84 (a = 6378137, 1/f = 298.257223563), origin 1°22′00″N 103°50′00″E, k0 = 1.0, false northing 38744.572, false easting 28001.642.
- `load(layer) -> list[(geometry in (lat, lon), attrs)]`: reads and converts in one step, and asserts the layer's expected fields exist (Review Focus 5).

- [x] **Step 1: Failing checks** (`python3 -I scripts/datamall/svy21.py --check`, `shp.py --check`):
  - `to_wgs84(38744.572, 28001.642)` is within 1e-7° of (1.366666…, 103.833333…).
  - `from_wgs84(*to_wgs84(n, e))` round-trips within 1 mm at four corners of Singapore's SVY21 box (N 22,000–50,200, E 3,000–50,100).
  - `shp.read` on a tiny polyline and polygon built in the check (a struct-packed fixture, not a download) returns the right parts, rings and attributes.
- [x] **Step 2: Implement** `svy21.py`, `shp.py` and `pull.py`. The pull fails clearly on an unset key, on 401/403, and on a missing `Link`.
- [x] **Step 3: Pull.** The user runs it in their own terminal: `read -s LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY && python3 -I scripts/datamall/pull.py`. Expected: ten folders, each with a `fetched.txt`. Then a cross-dataset check, `python3 -I scripts/datamall/shp.py --real`: every `TrainStationExit` named HILLVIEW lies within 150 m of `bikeparking.json`'s "HILLVIEW MRT A1" (that file is WGS84 from LTA, so a wrong conversion shows up as hundreds of metres or more). (Review Focus 4)
- [x] **Step 4: Licence.** Read DataMall's Terms of Use and Open Data Licence pages (`datamall.lta.gov.sg`). Record in `scripts/datamall/README.md` which licence covers the geospatial layers and the exact attribution wording. If it isn't the Singapore Open Data Licence, stop and tell the user before shipping any derived data.
- [x] **Step 5: Commit.** `git commit -m "feat(datamall): pull DataMall map layers, read SHP, convert SVY21"`.

**As built (d212a10):** the pull uses the public static-data page by default (no key needed; layer IDs are matched to the page's dated zip names), and uses the API only when `LTA_ACCOUNT_KEY` is set. SVY21 matches LTA's own CyclingPath KML to 0.0 m. Every DataMall dataset is under the Singapore Open Data Licence v1.0, and the notice must include a **link** to the licence (README). The current bike-parking credit lacks the link, so Finish fixes it too.

### Task 1: Cycling paths and footpaths from LTA (roads.bin)

**Why:** OSM can't reliably tell a shared or cycling path from a footpath. PABs get sent to push along real cycling paths, and footpaths that OSM tags as plain `path` let PABs ride where they mustn't. LTA's two layers settle it.

**Files:**
- Create: `scripts/datamall/match.py` (line-to-edge matching, shared by Tasks 1, 3, 6 and 7)
- Modify: `scripts/map/roads.py` (optional `--datamall datamall/` input; flag adjustment before `write_graph`)
- Modify: `cyclingskibidi/Features/Kit/RiderProfile.swift` (`EdgeFlags.ltaCycling = 1 << 5`, doc comments), `cyclingskibidi/Routing/RoadGraph.swift` (`selfCheckLTAPaths()`)
- Regenerate: `cyclingskibidi/roads.bin`

**Interfaces:**
- `match.along(edge_pts, lines, tol_m, min_share=0.8, max_angle=25) -> bool`: true when at least 80% of the edge's length (sampled every 2 m) lies within `tol_m` of one LTA line whose local bearing is within `max_angle` of the edge's. A grid index over LTA segments keeps it fast.
- In `roads.py`, after `way_flags`:
  - An edge **along a `CyclingPath`** (tol 3 m) gets `.ltaCycling` and loses `.footway`, because a PAB may ride it.
  - An edge **along a `Footpath`** (tol 3 m) and *not* along a `CyclingPath` gains `.footway`, unless it's a road (cls ≥ 2), because a PAB must push there.
  - Everything else keeps OSM's flags.
- `BikeType.walks` is unchanged (it reads `.footway`). `.ltaCycling` is informational: the map and brief can say "LTA cycling path".

- [x] **Step 1: Failing checks** in `match.py --check` and `roads.py --check`:
  - A 40 m edge on a cycling path → along. The same edge 2 m to the side, parallel to it → **not** along at tol 1.5 m. Pick the tolerance that passes both with a 2 m-apart fixture (Review Focus 1), then set it.
  - An edge crossing the line at 90° → not along.
  - The flag rules above on fixture edges: an OSM footway along an LTA cycling path loses FOOTWAY; an OSM `path` along an LTA footpath gains it; a residential road along an LTA footpath (a pavement drawn as the road) doesn't.
- [x] **Step 2: Implement** the matching and wire it into `roads.py` behind `--datamall`. Without it, output is byte-identical to today.
- [x] **Step 3: Rebuild:** `.venv/bin/python -I scripts/map/roads.py layers.pickle --datamall datamall/`. Print the edges that lost FOOTWAY, the edges that gained it, the `.ltaCycling` edges, and the km of LTA cycling path that matched no OSM edge (gaps to report, not fix). Write `datamall/review/paths.geojson` with 200 random flips each way.
- [x] **Step 4: `RoadGraph.selfCheckLTAPaths()`:** a real LTA cycling-path stretch, picked in Step 3 and written into the check, routes for a PAB with no walked runs. The existing `Bike check: PAB Jurong East → Clementi` still passes. Footpath share: at least 1 edge on a known LTA footpath is `.footway`.
- [x] **Step 5: Build, run the self-checks, commit** the code, then `data: roads.bin with LTA cycling paths and footpaths <date>` with the counts.

**As built:** "closer LTA line wins" held only for OSM footways and paths. 93 km of OSM cycleways lie between LTA's two lines of a shared corridor (cycling path and footpath, under 3 m each side), so for an OSM cycleway any LTA cycling path within 5 m confirms it. Only paths (classes 0-1) change; roads never do. OSM cycleways and paths signed for bicycles never become footpaths, so park connectors stay rideable. Result: 310 of LTA's 382 km matched (81%), 17 km of OSM footway became LTA cycling path, and 22 km of OSM path became footpath. Self-check: `RoadNetwork.selfCheckLTAPaths` (16,246 LTA cycling edges). roads.bin is byte-identical without `--datamall`.

### Task 2: Signalled crossings from LTA traffic lights (hazards.json)

**Why:** "Busy crossing ahead: no lights" is guessed from OSM, which often misses signals. LTA has every signal head (45,098).

**Files:** Modify `scripts/map/hazards.py` (optional `--datamall`), `cyclingskibidi/hazards.json`.

- [x] **Step 1: Failing check** in `hazards.py --check`: a fixture crossing with an LTA signal point 12 m away is signalled and dropped, and one with the nearest signal 40 m away stays.
- [x] **Step 2: Implement:** a crossing node is signalled if any `TrafficLight` point lies within `SIGNAL_M` (the same constant OSM signals use). Use every `TYP_CD`, because the codes aren't documented (Review Focus 2). Print the count of each `TYP_CD` near dropped crossings into the commit message, so a later pass can narrow it to pedestrian aspects if one code clearly is.
- [x] **Step 3: `RoadCrossing`:** count how many of its 9,702 lines sit within 10 m of a remaining "no lights" crossing. Don't change behaviour, just report it. The layer doesn't say whether a crossing is a zebra or signalled.
- [x] **Step 4: Rebuild** (`hazards.py layers.pickle --datamall datamall/`) and print crossings before/after. Write `datamall/review/crossings.geojson` with every dropped crossing and its nearest signal. `Hazards.selfCheck()` still passes.
- [x] **Step 5: Commit** the code, then `data: hazards with LTA signals <date>` with the counts.

**As built:** with every LTA signal counting, crossings fell from 746 to 174, and 255 of the crossings silenced were ones OSM tags as **zebra**, mostly on slip roads beside a signalled junction (Review Focus 2 was real). So an LTA signal counts only for a crossing OSM leaves untagged on a main carriageway; OSM's explicit tags and slip roads always keep the warning. Result: 746 → 646 (107 dropped; nearest types G 40, P 33, H 13, R 8, N 4…). 455 of the 646 left have an LTA RoadCrossing marking within 10 m (report only). hazards.json is byte-identical without `--datamall`.

### Task 3: Overhead bridges and underpasses (hazards.json)

**Why:** an overhead bridge without a wheel ramp or lift means carrying the bike up stairs. Only 23 of 771 have a wheel ramp and 18 a lift. Riders should know before they get there.

**Files:**
- Modify `scripts/map/hazards.py` (new kind `"bridge"`) and `cyclingskibidi/Routing/Hazards.swift` (`Hazard.Kind.bridge`; `title`, `briefLine`; the `along` rule for polygons)
- Regenerate `hazards.json`

**Interfaces:**
- hazards.json point: `{"kind": "bridge", "name": "Overhead bridge" | "Underpass", "lat", "lon", "ramp": Bool, "lift": Bool, "covered": Bool, "outline": [[lat, lon], …]}`.
- Older app builds drop unknown kinds already (`Hazards.decode` `compactMap`).
- `Hazards.along` counts a bridge only when the route line runs **inside its outline for at least 10 m**. A road passing under it never does (Review Focus 3).
- Kit's lines:
  - No ramp, no lift: "Overhead bridge ahead: stairs, carry your bike".
  - Ramp: "Overhead bridge ahead: wheel ramp on the stairs".
  - Lift: "Overhead bridge ahead: lift".
  - Underpass: the same three, with "Underpass".

- [x] **Step 1: Failing checks** (`hazards.py --check`, `Hazards.selfCheck`):
  - A square outline with a line running through it lengthwise → counted.
  - A line crossing under it at 90° and only 6 m inside → not counted.
  - `BCYL_WHL_R` "Y"/"y" → ramp; "No"/"N"/"" → no ramp.
  - The title for each case.
- [x] **Step 2: Implement** in the builder and the app. The brief's hazard list shows bridges with their line. During a ride, the takeover alarm warns once on approach, the way a dismount does.
- [x] **Step 3: Rebuild, then the real-data check:** at least 700 bridges, and at least 20 with a ramp.
- [x] **Step 4: Build, run the self-checks, commit** the code, then the data.

### Task 4: School and silver zones (hazards.json)

**Why:** LTA marks 211 school zones and 50 silver zones (elderly pedestrians), where traffic is slowed and people cross often.

**Files:** Modify `scripts/map/hazards.py` (kind `"zone"`, with `zone: "school" | "silver"` and `outline`), `Hazards.swift`.

- [x] **Step 1: Failing checks:**
  - A route entering a fixture zone outline triggers one warning at the edge.
  - A route that only grazes it (under 20 m inside) doesn't.
  - Titles: "School zone: Tampines North Primary School. Slow down, children crossing." and "Silver zone: West Coast Drive. Slow down, elderly pedestrians."
  - `SITENAME` goes through the same title-casing as `BikeParking.displayName`.
- [x] **Step 2: Implement.** Warn at all hours. LTA doesn't publish zone hours, and slowing near a school at 9 pm costs little. Mark it `ponytail: school hours if LTA publishes them`.
- [x] **Step 3: Rebuild, then the real-data check:** at least 200 school zones and at least 45 silver zones. One named zone (Tampines North Primary School) is found near its school in `places.json`.
- [x] **Step 4: Build, run the self-checks, commit** the code, then the data.

**As built (Tasks 3 and 4 together):** one area mechanism in `Hazards.along`: an outline (rings, even-odd) counts once the route runs `minInside` m inside it (10 m bridges, 20 m zones), at the point it enters. Kinds `bridge`, `underpass`, `schoolZone` and `silverZone`, flat rather than a `zone` field. A stairs-only bridge or underpass takes over like a dismount (`Hazard.mustWalk`); a wheel ramp, a lift or a zone only warns and speaks, like a crossing. The brief line lists every kind. A check measured first that 355 of LTA's 696 overhead bridges have at least 10 m of rideable path over them in roads.bin, so the warning does fire. Outlines are simplified to 1 m, so hazards.json is 552 KB (144 KB before). `covered` was left out of hazards.json; Task 6 reads shelter from the layer directly.

### Task 5: MRT exits for park and walk (places + ParkAndWalk)

**Why:** "Chinatown" lands on the station's centre point. LTA gives all 613 exits, and DataMall's bike parking is already named after exits ("HILLVIEW MRT A1").

**Files:**
- Modify `scripts/places/build.py` (optional `--datamall`: add `{"name": "Hillview MRT Exit A", "category": "stationExit", …}` places), `places.json`
- Modify `Discovery.swift` (label and icon for `stationExit`; keywords "exit"), `ParkAndWalk.swift`

**Interfaces:**
- For a destination of category `station`, `ParkAndWalk.choose` walks to the station's exit nearest the chosen parking. `destinationName` becomes "Hillview MRT Exit A".
- Search finds "hillview exit a".

- [x] **Step 1: Failing checks:**
  - Exit names are built from `stn_name` and `exit_code`: "HILLVIEW MRT STATION" + "Exit A" → "Hillview MRT Exit A".
  - `ParkAndWalk` with a stub station and two stub exits ends at the exit nearer the parking.
- [x] **Step 2: Implement; rebuild `places.json` with `--datamall`.** At least 600 exits. `Discovery.search("hillview exit a")` returns it.
- [x] **Step 3: Build, run the self-checks, check in the sim** (`-demo:ride-park` to an MRT): the brief says "walk to … Exit …". Commit the code, then the data.

**As built:** places.json isn't rebuilt. `scripts/datamall/exits.py` writes `stationexits.json` (604 exits, 188 stations, 55 KB), and `Discovery` appends the exits like LTA parking. Search shows exits only when the query says "exit", because otherwise "Chinatown" lists its own exits ahead of the station. For a station, `ParkAndWalk.choose(exits:)` walks each parking candidate to the exit nearest it and skips the "under 20 m means ride to it" rule: LTA's parking sits at exits (Chinatown MRT E is 3 m from Exit E), so that rule would have sent riders to the station's middle. Checked in the sim with `-demo:ride-park-full`, which now picks the station result: "Park here: Chinatown MRT E · 30 racks, then 1 min walk to Chinatown MRT Exit E".

### Task 6: Covered walks (walk.bin + the brief)

**Why:** in rain or midday heat a sheltered walk from the parking matters. LTA has 7,183 covered linkways, and 504 sheltered overhead bridges.

**Files:**
- Modify `scripts/map/roads.py` (`write_walk`: flag `COVERED = 32` on walk edges whose midpoint lies inside a `CoveredLinkWay` polygon or a sheltered bridge outline)
- Modify `RoadGraph.swift` (`Profile.walk` reads `.covered`: cost × 0.85), `ParkAndWalk.swift` (`WalkLeg.coveredShare`), `SheetView.swift` (brief line)
- Regenerate `walk.bin`

**Interfaces:**
- `EdgeFlags.covered = 1 << 5` in walk.bin only. Same bit as `.ltaCycling`: the two graphs never share flags, and the comment says so.
- `WalkLeg.coveredShare: Double` (0…1, decoded with a default of 0 so saved routes still load).
- The brief says "covered most of the way" when the share is at least 0.8, and "partly covered" when it's at least 0.3.

- [ ] **Step 1: Failing checks:**
  - Point-in-polygon on fixtures, including a polygon with a hole.
  - `.walk` prefers a covered path up to 15% longer and takes the uncovered one beyond that.
  - `coveredShare` of a half-covered fixture walk is 0.5.
  - An old `walkLegData` without the field decodes with 0.
- [ ] **Step 2: Implement; rebuild `walk.bin`.** Print covered edges and size; the file should grow by under 1%. `roads.bin` stays byte-identical.
- [ ] **Step 3: Real-data check:** a walk along a known covered linkway (picked from the review GeoJSON) has a share of at least 0.8.
- [ ] **Step 4: Build, run the self-checks, commit** the code, then the data.

### Task 7: LTA cycling paths and covered walkways on the map (tiles.pack)

**Why:** the rider should see the paths the router now trusts. This adds to the OSM map; it doesn't replace it.

**Files:** Modify `scripts/map/tiles.py` (optional `--datamall`: draw `CyclingPath` in the existing cycleway terracotta from z14, over the OSM cycleways; draw `CoveredLinkWay` as a light hatched fill from z16; draw both in the dark palette too), `tiles.pack`.

- [ ] **Step 1: Preview first:** `tiles.py layers.pickle --datamall datamall/ --preview datamall/review/tiles.png` at three spots (Tampines, Jurong East, Raffles Place). Show the user the sheet before building the pack, because it changes the look of every map.
- [ ] **Step 2: Build the pack** (~4 min). Size must stay under +5% (44 MB today). Checks: `TilePack.selfCheck()` passes, and a screenshot in light and dark (`-nightAt 21:00`).
- [ ] **Step 3: Commit** the code, then `data: tiles with LTA cycling paths <date>`.

### Task 8 (optional, ask first): bring back e-scooters

**Why:** e-scooters were dropped because OSM couldn't tell footpaths from shared paths. PMDs may use cycling paths and park connectors only: not footpaths (since 2019) and not roads. After Task 1, `.ltaCycling` plus the PCN graph is exactly that network.

- [ ] **Step 0: Ask the user** whether they want e-scooters back. If not, skip this task.
- [ ] **Step 1:** add `BikeType.scooter`. `allowed(flags, cls)` is true only for `.ltaCycling` road edges and PCN edges. Its walk rule is "may not be pushed along roads either": no way means no route, worded by `noWayText`.
- [ ] **Step 2: Checks:** an e-scooter route from Tampines Hub to Tampines Eco Green uses only LTA cycling path and PCN edges. A destination reachable only by road gives the no-way text.
- [ ] **Step 3: Build, run the self-checks, commit.**

### Task 9 (report only): expressways vs nobike.json

- [ ] Compare `RoadSectionLine` CAT1 (expressways, 312 sections) with `nobike.json`'s expressways. Print the km of LTA CAT1 more than 15 m from any OSM motorway (possible gaps), and write `datamall/review/expressways.geojson`. Change nothing. If gaps show up, the user decides on a follow-up.

### Finish: credits and docs

- [ ] `CreditsView` gets one line: "Contains information from Cycling Path, Footpath, Covered Link Way, Traffic Light, Pedestrian Overhead Bridge / Underpass, School Zone, Silver Zone and Train Station Exit accessed on {date} from LTA DataMall, which is made available under the terms of the Singapore Open Data Licence version 1.0." Use the wording confirmed in Task 0, Step 4. The date is the oldest `fetched.txt` among the shipped layers, and each builder writes it into its output.
- [ ] `scripts/map/README.md`: add the pull step, the `--datamall` flags and the quarterly refresh.
- [ ] Commit: `docs(datamall): credits and rebuild steps`.
