# Offline map data

Everything the app's map and routing need ships in the bundle; the app never goes online.
These scripts rebuild it from OpenStreetMap and LTA DataMall. Refresh the DataMall layers quarterly. The pull uses the GeospatialWholeIsland API when `LTA_ACCOUNT_KEY` is set and public static downloads otherwise. In zsh, use `read -rs LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY` before pulling for API access. Skip the pull to rebuild from an existing cache.

```sh
python3 -m venv .venv && .venv/bin/pip install osmium 'shapely>=2' numpy pillow
python3 -I scripts/datamall/pull.py
unset LTA_ACCOUNT_KEY
curl -A pcn-map-build -o sg.osm.pbf https://download.bbbike.org/osm/bbbike/Singapore/Singapore.osm.pbf
.venv/bin/python -I scripts/map/extract.py sg.osm.pbf layers.pickle   # ~25 s
.venv/bin/python -I scripts/map/roads.py layers.pickle --datamall datamall/                # cyclingskibidi/roads.bin + walk.bin, ~20 s
.venv/bin/python -I scripts/map/nobike.py layers.pickle               # cyclingskibidi/nobike.json, ~2 s
.venv/bin/python -I scripts/map/nobike.py --check                     # its self-checks, no data needed
.venv/bin/python -I scripts/map/hazards.py layers.pickle --datamall datamall/              # cyclingskibidi/hazards.json, ~2 s
.venv/bin/python -I scripts/map/hazards.py --check                    # its self-checks, no data needed
.venv/bin/python -I scripts/map/tiles.py layers.pickle --datamall datamall/                # cyclingskibidi/tiles.pack, ~4 min
.venv/bin/python -I scripts/map/tiles.py layers.pickle --datamall datamall/ --vectors      # cyclingskibidi/vectors.pack
.venv/bin/python -I scripts/places/build.py layers.pickle             # cyclingskibidi/places.json + places_overlay.json, ~5 s
.venv/bin/python -I scripts/places/addresses.py sg.osm.pbf         # cyclingskibidi/addresses.txt, ~5 s
.venv/bin/python -I scripts/places/build.py --check                   # its self-checks, no data needed
python3 -I scripts/datamall/exits.py
python3 -I scripts/datamall/credits.py
.venv/bin/python -I scripts/datamall/expressways.py  # review only
```

Use `--preview datamall/review/tiles.png` on the tile command to inspect light and dark maps before packing. Cycling paths appear from z14 and covered walkways at z16. The expressway comparison writes possible gaps to `datamall/review/expressways.geojson`.

- `datamall-date.txt` records the oldest fetch date across all eight layers used by the app. Generate it after rebuilding from the same cache.
- `roads.bin` (~13 MB) stores cyclable ways as a directed graph. Bit 64 marks covered paths for the shelter preference. The optional SRF1 section stores one OSM surface code per directed edge. Re-run extract.py on older caches to retain surface tags. Missing materials appear as unmapped.
- `walk.bin` (~14 MB): every way a person may walk (steps included, both directions), same format, read by `RoadNetwork.walkGraph()` for the walk from bike parking to the door. Bit 32 marks a midpoint inside a covered linkway or sheltered bridge. In roads.bin the same bit marks an LTA cycling path.
- `nobike.json` (~1.6 MB): expressways, steps and `bicycle=no` ways, plus the points where they meet rideable roads, read by `NoBike.swift` for the safety checks.
- `hazards.json` (~170 KB, ODbL): dismount points (`bicycle=dismount`) and unsignalled crossings of primary, trunk and secondary roads, with the road line around each so the app warns only when a route crosses it. Read by `Hazards.swift`.
- `places.json` (~1.5 MB, ODbL): named places in Singapore (the extract also covers Johor; build.py clips at the OSM Singapore–Malaysia boundary), plus toilets, water, shelters and bike amenities within 1 km of a park connector, read by `Discovery.swift`. `places_overlay.json` is our own research (`scripts/places/overlay.src.json`), keyed by OSM ID.
- `tiles.pack` (~41 MB) provides raster overviews at z11–15 and z16 fallback imagery.
- `vectors.pack` (~24 MB) stores geometry and street names in z16 cells. `VectorMap.swift` draws z16–20 locally in light or dark mode. The renderer caches decoded geometry and finished tiles. The raster fallback handles missing cells. The preview option above shows the raster style. Inspect close zooms in the simulator with `-demo:navigate` and `-nightAt 21:00`.
- The `*.ql` files are the equivalent Overpass queries, if the extract download is unavailable.
- Credit: © OpenStreetMap contributors (ODbL). It is shown on every map and in Credits.

## Committing rebuilt data

The bundled data files (`*.bin`, `*.pack`, `pcn-seed.geojson`) are stored with Git LFS
(see `.gitattributes`), so history only holds small pointers. Run `git lfs install` once
per machine before cloning or pulling, or Xcode bundles the pointer text instead of the data.

- Same input, same bytes: rebuilding from the same `layers.pickle` changes nothing, so git
  sees no diff. Keep the same DataMall cache and renderer version for reproducible builds.
- Commit data on purpose, in its own commit (`data: refresh map from OSM <date>`, and
  `data: no-bike ways from OSM <date>` for `nobike.json`, `data: hazards from OSM <date>` for `hazards.json`), not with code. `nobike.json` and `hazards.json` are
  plain JSON, so they stay diffable and are not in LFS. If a rebuild was just for testing,
  `git restore cyclingskibidi/roads.bin cyclingskibidi/tiles.pack cyclingskibidi/nobike.json`.
- `sg.osm.pbf`, `layers.pickle` and `.venv/` are git-ignored.
