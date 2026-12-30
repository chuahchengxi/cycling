# Offline map data

Everything the app's map and routing need ships in the bundle; the app never goes online.
These scripts rebuild it from OpenStreetMap (run on a Mac with a connection):

```sh
python3 -m venv .venv && .venv/bin/pip install osmium shapely numpy pillow
curl -A pcn-map-build -o sg.osm.pbf https://download.bbbike.org/osm/bbbike/Singapore/Singapore.osm.pbf
.venv/bin/python -I scripts/map/extract.py sg.osm.pbf layers.pickle   # ~25 s
.venv/bin/python -I scripts/map/roads.py layers.pickle                # cyclingskibidi/roads.bin + walk.bin, ~20 s
.venv/bin/python -I scripts/map/nobike.py layers.pickle               # cyclingskibidi/nobike.json, ~2 s
.venv/bin/python -I scripts/map/nobike.py --check                     # its self-checks, no data needed
.venv/bin/python -I scripts/map/hazards.py layers.pickle              # cyclingskibidi/hazards.json, ~2 s
.venv/bin/python -I scripts/map/hazards.py --check                    # its self-checks, no data needed
.venv/bin/python -I scripts/map/tiles.py layers.pickle                # cyclingskibidi/tiles.pack, ~4 min
.venv/bin/python -I scripts/places/build.py layers.pickle             # cyclingskibidi/places.json + places_overlay.json, ~5 s
.venv/bin/python -I scripts/places/build.py --check                   # its self-checks, no data needed
```

- `roads.bin` (~11 MB): cyclable ways as a directed graph, read by `RoadGraph.swift`.
- `walk.bin` (~14 MB): every way a person may walk (steps included, both directions), same format, read by `RoadNetwork.walkGraph()` for the walk from bike parking to the door.
- `nobike.json` (~1.6 MB): expressways, steps and `bicycle=no` ways, plus the points where they meet rideable roads, read by `NoBike.swift` for the safety checks.
- `hazards.json` (~170 KB, ODbL): dismount points (`bicycle=dismount`) and unsignalled crossings of primary, trunk and secondary roads, with the road line around each so the app warns only when a route crosses it. Read by `Hazards.swift`.
- `places.json` (~1.5 MB, ODbL): named places in Singapore (the extract also covers Johor; build.py clips at the OSM Singapore–Malaysia boundary), plus toilets, water, shelters and bike amenities within 1 km of a park connector, read by `Discovery.swift`. `places_overlay.json` is our own research (`scripts/places/overlay.src.json`), keyed by OSM ID.
- `tiles.pack` (~45 MB): z11-16 raster tiles, read by `TilePack` in `OfflineMap.swift`; deeper zooms are scaled from z16.
- The `*.ql` files are the equivalent Overpass queries, if the extract download is unavailable.
- Credit: © OpenStreetMap contributors (ODbL). It is shown on every map and in Credits.

## Committing rebuilt data

The bundled data files (`*.bin`, `*.pack`, `pcn-seed.geojson`) are stored with Git LFS
(see `.gitattributes`), so history only holds small pointers. Run `git lfs install` once
per machine before cloning or pulling, or Xcode bundles the pointer text instead of the data.

- Same input, same bytes: rebuilding from the same `layers.pickle` changes nothing, so git
  sees no diff. Only a fresh OSM download changes the files.
- Commit data on purpose, in its own commit (`data: refresh map from OSM <date>`, and
  `data: no-bike ways from OSM <date>` for `nobike.json`, `data: hazards from OSM <date>` for `hazards.json`), not with code. `nobike.json` and `hazards.json` are
  plain JSON, so they stay diffable and are not in LFS. If a rebuild was just for testing,
  `git restore cyclingskibidi/roads.bin cyclingskibidi/tiles.pack cyclingskibidi/nobike.json`.
- `sg.osm.pbf`, `layers.pickle` and `.venv/` are git-ignored.
