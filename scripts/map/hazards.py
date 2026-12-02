"""Hazards every rider meets, bundled so the app knows them before anyone marks
them: dismount points and busy crossings without lights. Build time only.

    python -I scripts/map/hazards.py layers.pickle [--datamall datamall/]   # cyclingskibidi/hazards.json
    python -I scripts/map/hazards.py --check         # self-checks, no data

Output cyclingskibidi/hazards.json, sorted keys:
    {"points": [{"kind": "dismount"|"crossing", "name": String, "lat": Double, "lon": Double,
                 "roads": [[[lat, lon], [lat, lon], [lat, lon]], ...]}]}   # roads: crossings only
- dismount: both ends of a bicycle=dismount way (its midpoint if it's short), and
  bicycle=dismount nodes. Unnamed ones take the nearest way name within NAME_M.
- crossing: an unsignalled crossing node on a primary, trunk or secondary road. Each
  merged crossing keeps the road around every member node as a 3-point line (RoadM back,
  the node, RoadM on), so the app warns only when a route actually crosses the road
  (Hazards.swift). Signalled when the node or a crossing way through it says so, or a
  highway=traffic_signals node is within SIGNAL_M.
  With --datamall DIR, an LTA traffic signal head (DataMall TrafficLight) within SIGNAL_M
  also counts, but only for a crossing OSM leaves untagged on a main carriageway: OSM tags
  hundreds of slip-road zebras right by a signalled junction, and LTA's signal type codes
  aren't documented, so LTA never overrides OSM's "no lights".
- With --datamall DIR, areas from LTA too, each with its outline (rings of [lat, lon]):
  "bridge"/"underpass" (pedestrian overhead bridges and underpasses, with "ramp": a wheel
  ramp on the stairs, "lift": a lift) and "schoolZone"/"silverZone" (named). The app warns
  only when a route runs inside an outline (Hazards.swift), so a road under a bridge doesn't.
Points within MERGE_M of each other merge into one. Clipped to Singapore,
rounded to 6 dp and sorted, so the same input gives the same bytes.
"""
import json, os, pickle, sys   # pickle: our own extract.py output, never downloaded

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from roads import CLASS, metres, rdp
from nobike import inside

OUT = os.path.join(os.path.dirname(__file__), "../../cyclingskibidi/hazards.json")
BIG = {"primary", "primary_link", "trunk", "trunk_link", "secondary", "secondary_link"}
MERGE_M, SIGNAL_M, ROAD_M, NAME_M = 60.0, 20.0, 25.0, 100.0
SIGNAL_REFS = {"pelican", "toucan", "puffin", "pegasus"}

def signalled(t):
    return t.get("crossing") == "traffic_signals" or t.get("crossing:signals") == "yes" \
        or t.get("crossing_ref") in SIGNAL_REFS or t.get("highway") == "traffic_signals"

def walk(pts, i, step, dist):
    """The point dist metres from pts[i] along pts, towards step (+1 or -1); the end if it's shorter."""
    left, j = dist, i
    while 0 <= j + step < len(pts):
        a, b = pts[j], pts[j + step]
        d = metres(a, b)
        if d >= left:
            t = left / d
            return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
        left -= d; j += step
    return pts[j]

def bucket(lon, lat): return (round(lat * 1000), round(lon * 1000))   # ~110 m cells

def near(index, lon, lat):
    la, lo = bucket(lon, lat)
    for a in (la - 1, la, la + 1):
        for b in (lo - 1, lo, lo + 1): yield from index.get((a, b), ())

def merge(points):
    """Group (lon, lat, name, road) points within MERGE_M (single link). One entry per group:
    the first member's position, the first non-empty name, every member's road line."""
    points = sorted(points, key=lambda p: (p[1], p[0], p[2]))
    parent = list(range(len(points)))
    def root(i):
        while parent[i] != i: parent[i] = parent[parent[i]]; i = parent[i]
        return i
    index = {}
    for i, (lon, lat, *_) in enumerate(points):
        for j in near(index, lon, lat):
            if metres(points[j][:2], (lon, lat)) <= MERGE_M: parent[root(i)] = root(j)
        index.setdefault(bucket(lon, lat), []).append(i)
    groups = {}
    for i in range(len(points)): groups.setdefault(root(i), []).append(points[i])
    return [(g[0][0], g[0][1], next((p[2] for p in g if p[2]), ""), [p[3] for p in g if p[3]]) for g in groups.values()]

def crossings(ways, nodes):
    """(lon, lat, road name, road line) for each unsignalled crossing node on a big road."""
    signals, lta = {}, {}
    tagged = {}
    for nid, t, lon, lat in nodes:
        if t.get("highway") == "traffic_signals":
            (lta if "lta_type" in t else signals).setdefault(bucket(lon, lat), []).append((lon, lat))
        if t.get("highway") == "crossing": tagged[nid] = t
    crossing_ways = {}   # node ref -> tags of the crossing ways through it
    for t, _, refs in ways:
        if t.get("footway") == "crossing" or t.get("cycleway") == "crossing":
            for r in refs: crossing_ways.setdefault(r, []).append(t)
    out = []
    for t, pts, refs in ways:
        if t.get("highway") not in BIG: continue
        for i, r in enumerate(refs):
            if r not in tagged and r not in crossing_ways: continue
            tags = [tagged.get(r, {})] + crossing_ways.get(r, [])
            if any(signalled(x) or x.get("crossing") == "no" for x in tags): continue
            lon, lat = pts[i]
            if any(metres(s, (lon, lat)) <= SIGNAL_M for s in near(signals, lon, lat)): continue
            vague = not t["highway"].endswith("_link") and not any(x.get("crossing") or x.get("crossing_ref") for x in tags)
            if vague and any(metres(s, (lon, lat)) <= SIGNAL_M for s in near(lta, lon, lat)): continue
            out.append((lon, lat, t.get("name", ""), [walk(pts, i, -1, ROAD_M), pts[i], walk(pts, i, 1, ROAD_M)]))
    return out

def dismounts(ways, nodes):
    """(lon, lat, name, None) at the ends of bicycle=dismount ways (the midpoint of short ones) and nodes."""
    out = [(lon, lat, t.get("name", ""), None) for _, t, lon, lat in nodes if t.get("bicycle") == "dismount"]
    for t, pts, _ in ways:
        if t.get("bicycle") != "dismount" or t.get("highway") not in CLASS: continue
        length = sum(metres(a, b) for a, b in zip(pts, pts[1:]))
        ends = [walk(pts, 0, 1, length / 2)] if length < MERGE_M else [pts[0], pts[-1]]
        out += [(lon, lat, t.get("name", ""), None) for lon, lat in ends]
    return out

def namer(ways, classes):
    """name(lon, lat): the nearest name of a way in classes with a vertex within NAME_M, else ""."""
    index = {}
    for t, pts, _ in ways:
        if t.get("name") and t.get("highway") in classes:
            for lon, lat in pts: index.setdefault(bucket(lon, lat), []).append((lon, lat, t["name"]))
    def name(lon, lat):
        best = min(((metres(v[:2], (lon, lat)), v[2]) for v in near(index, lon, lat)), default=(NAME_M + 1, ""))
        return best[1] if best[0] <= NAME_M else ""
    return name

def build(ways, nodes, sg):
    def r6(lon, lat): return [round(lat, 6), round(lon, 6)]
    out = []
    names = {"crossing": namer(ways, BIG), "dismount": namer(ways, CLASS)}
    for kind, found in (("crossing", crossings(ways, nodes)), ("dismount", dismounts(ways, nodes))):
        for lon, lat, name, roads in merge(p for p in found if inside(p[0], p[1], sg)):
            name = name or names[kind](lon, lat)   # unnamed slip roads and paths: the road they're by
            e = {"kind": kind, "name": name, "lat": round(lat, 6), "lon": round(lon, 6)}
            if kind == "crossing": e["roads"] = sorted([r6(*p) for p in line] for line in roads)
            out.append(e)
    out.sort(key=lambda e: (e["kind"], e["lat"], e["lon"], e["name"]))
    return {"points": out}

def lta_signals(root):
    """DataMall signal heads as highway=traffic_signals nodes; lta_type is LTA's TYP_CD."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import shp
    return [(None, {"highway": "traffic_signals", "lta_type": a["TYP_CD"]}, lon, lat)
            for (lat, lon), a in shp.load("TrafficLight", ["TYP_CD"], root)]

def simplify(ring, tol=1.0):
    """A ring (lat, lon) to OUTLINE_M, without its closing repeat. Split at the point farthest
    from the start, since a closed ring's ends coincide and rdp needs a chord."""
    ring = ring[:-1] if len(ring) > 1 and ring[0] == ring[-1] else ring
    if len(ring) < 4: return ring
    far = max(range(len(ring)), key=lambda i: metres(ring[0][::-1], ring[i][::-1]))
    half = lambda pts: [pts[i] for i in rdp([p[::-1] for p in pts], tol)]
    return half(ring[:far + 1])[:-1] + half(ring[far:] + ring[:1])[:-1]

def lta_areas(root):
    """Bridges, underpasses, school and silver zones from DataMall, as hazards.json points."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import shp
    def point(kind, name, rings, **extra):
        rings = [[[round(la, 6), round(lo, 6)] for la, lo in simplify(r)] for r in rings]
        outer = rings[0]
        return {"kind": kind, "name": name, "lat": round(sum(p[0] for p in outer) / len(outer), 6),
                "lon": round(sum(p[1] for p in outer) / len(outer), 6), "outline": rings, **extra}
    out = []
    for rings, a in shp.load("PedestrainOverheadbridge_UnderPass", ["TYP_CD", "BCYL_WHL_R", "LIFT_IND"], root):
        out.append(point("underpass" if a["TYP_CD"] == "PU" else "bridge", "", rings,
                         ramp=a["BCYL_WHL_R"].upper() == "Y", lift=a["LIFT_IND"].upper() == "Y"))
    for layer, kind in (("SchoolZone", "schoolZone"), ("SilverZone", "silverZone")):
        for rings, a in shp.load(layer, ["SITENAME"], root):
            name = a["SITENAME"].title() if a["SITENAME"].isupper() else a["SITENAME"]
            out.append(point(kind, name, rings))
    return out

def lta_report(before, after, signals, root):
    """Counts what LTA's signals dropped (by LTA type) and how many crossings LTA's RoadCrossing
    layer has near the ones left. Writes datamall/review/crossings.geojson. Changes nothing."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import shp
    kept = {(p["lat"], p["lon"]) for p in after if p["kind"] == "crossing"}
    dropped = [p for p in before if p["kind"] == "crossing" and (p["lat"], p["lon"]) not in kept]
    index, types, feats = {}, {}, []
    for s in signals: index.setdefault(bucket(s[2], s[3]), []).append(s)
    for p in dropped:
        d, s = min(((metres((s[2], s[3]), (p["lon"], p["lat"])), s) for s in near(index, p["lon"], p["lat"])),
                   key=lambda t: t[0], default=(None, None))
        if s is None: continue   # a merged group that only moved (a member was dropped)
        types[s[1]["lta_type"]] = types.get(s[1]["lta_type"], 0) + 1
        feats.append({"type": "Feature", "properties": {"name": p["name"], "signal_m": round(d, 1), "lta_type": s[1]["lta_type"]},
                      "geometry": {"type": "LineString", "coordinates": [[p["lon"], p["lat"]], [s[2], s[3]]]}})
    print(f"  LTA signals dropped {len(dropped)} crossings; nearest signal type: {dict(sorted(types.items(), key=lambda t: -t[1]))}")
    marks = {}
    for line, _ in shp.load("RoadCrossing", (), root):
        for lat, lon in (pt for part in line for pt in part): marks.setdefault(bucket(lon, lat), []).append((lon, lat))
    marked = sum(1 for la, lo in kept if any(metres(m, (lo, la)) <= 10 for m in near(marks, lo, la)))
    print(f"  {marked} of {len(kept)} crossings left have an LTA road crossing marking within 10 m")
    os.makedirs(os.path.join(root, "review"), exist_ok=True)
    json.dump({"type": "FeatureCollection", "features": feats}, open(os.path.join(root, "review", "crossings.geojson"), "w"))

def main():
    L = pickle.load(open(sys.argv[1], "rb"))
    if not L.get("sg") or "hazard_nodes" not in L: sys.exit("old pickle: re-run scripts/map/extract.py")
    dm = sys.argv[sys.argv.index("--datamall") + 1] if "--datamall" in sys.argv else None
    data = build(L["roads"], L["hazard_nodes"], L["sg"])
    if dm:
        signals = lta_signals(dm)
        before, data = data, build(L["roads"], L["hazard_nodes"] + signals, L["sg"])
        lta_report(before["points"], data["points"], signals, dm)
        data["points"] = sorted(data["points"] + lta_areas(dm), key=lambda e: (e["kind"], e["lat"], e["lon"], e["name"]))
    with open(OUT, "w") as f:
        json.dump(data, f, sort_keys=True, separators=(",", ":"))
        f.write("\n")
    counts = {}
    for p in data["points"]: counts[p["kind"]] = counts.get(p["kind"], 0) + 1
    print(f"{counts}, {os.path.getsize(OUT)} bytes")

def check():
    sg = [([(103.0, 1.30), (103.1, 1.30), (103.1, 1.40), (103.0, 1.40)], [])]
    road = ({"highway": "primary", "name": "Jurong East Street 21"},
            [(103.01, 1.35), (103.02, 1.35), (103.03, 1.35), (103.04, 1.35)], [1, 2, 3, 4])
    plain = (2, {"highway": "crossing", "crossing": "uncontrolled"}, 103.02, 1.35)
    lights = (3, {"highway": "crossing", "crossing": "traffic_signals"}, 103.03, 1.35)
    data = build([road], [plain, lights], sg)
    assert [(p["kind"], p["lon"]) for p in data["points"]] == [("crossing", 103.02)], data
    p = data["points"][0]
    assert p["name"] == "Jurong East Street 21" and len(p["roads"]) == 1 and p["roads"][0][1] == [1.35, 103.02], p
    assert abs(metres((p["roads"][0][0][1], 1.35), (103.02, 1.35)) - ROAD_M) < 0.5, "road line runs ROAD_M back"

    # A crossing way with lights through an untagged node; a signal node 15 m from a plain crossing.
    lit_way = ({"highway": "footway", "footway": "crossing", "crossing": "traffic_signals"}, [(103.02, 1.3499), (103.02, 1.35)], [9, 2])
    assert build([road, lit_way], [(2, {"highway": "crossing"}, 103.02, 1.35)], sg)["points"] == []
    signal = (8, {"highway": "traffic_signals"}, 103.02 + 15 / 111195, 1.35)
    assert build([road], [plain, signal], sg)["points"] == []
    # An LTA signal head 12 m away silences an untagged crossing on the main road, not 40 m away,
    # never one OSM tags (a zebra by a signalled junction) and never on a slip road.
    lta = lambda m: (None, {"highway": "traffic_signals", "lta_type": "N"}, 103.02, 1.35 + m / 111195)
    untagged = (2, {"highway": "crossing"}, 103.02, 1.35)
    assert build([road], [untagged, lta(12)], sg)["points"] == []
    assert len(build([road], [untagged, lta(40)], sg)["points"]) == 1
    assert len(build([road], [plain, lta(12)], sg)["points"]) == 1, "OSM says uncontrolled"
    slip = ({"highway": "primary_link", "name": "x"}, road[1], road[2])
    assert len(build([slip], [untagged, lta(12)], sg)["points"]) == 1, "a slip road by a junction"
    # An untagged node shared with a crossing way counts; a minor road doesn't.
    way = ({"highway": "footway", "footway": "crossing"}, [(103.02, 1.3499), (103.02, 1.35)], [9, 2])
    assert len(build([road, way], [], sg)["points"]) == 1
    minor = ({"highway": "residential"}, road[1], road[2])
    assert build([minor], [plain], sg)["points"] == []

    # Dual carriageway: two crossings 20 m apart merge into one, with both road lines.
    far = ({"highway": "primary"}, [(103.01, 1.35018), (103.03, 1.35018)], [5, 6])
    both = build([road, far], [plain, (5, {"highway": "crossing"}, 103.01, 1.35018)], sg)["points"]
    assert len(both) == 2, "103.01 is 1.1 km away, no merge"
    twin = (7, {"highway": "crossing"}, 103.02, 1.35018)
    far2 = ({"highway": "primary"}, [(103.01, 1.35018), (103.02, 1.35018), (103.03, 1.35018)], [5, 7, 6])
    merged = build([road, far2], [plain, twin], sg)["points"]
    assert len(merged) == 1 and len(merged[0]["roads"]) == 2 and merged[0]["name"] == "Jurong East Street 21", merged

    # Dismount: a long way gives both ends, a short one its middle; outside Singapore is dropped.
    bridge = ({"highway": "footway", "bicycle": "dismount", "name": "Kallang Riverside bridge"},
              [(103.05, 1.32), (103.052, 1.32)], [10, 11])
    stub = ({"highway": "footway", "bicycle": "dismount"}, [(103.06, 1.32), (103.0602, 1.32)], [12, 13])
    away = ({"highway": "footway", "bicycle": "dismount"}, [(103.5, 1.32), (103.51, 1.32)], [14, 15])
    d = build([bridge, stub, away], [], sg)["points"]
    assert [(p["kind"], p["lon"]) for p in d] == [("dismount", 103.05), ("dismount", 103.052), ("dismount", 103.0601)], d
    assert d[0]["name"] == "Kallang Riverside bridge" and "roads" not in d[0]

    nameless = ({"highway": "primary_link"}, [(103.0201, 1.3505), (103.0201, 1.3510)], [20, 21])
    n = build([road, nameless], [(20, {"highway": "crossing"}, 103.0201, 1.3505)], sg)["points"]
    assert len(n) == 1 and n[0]["name"] == "Jurong East Street 21", "a slip road takes the road it leaves"

    # LTA areas: a closed ring loses its repeated last point; ramp/lift from LTA's Y/N.
    import tempfile
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import shp as S
    with tempfile.TemporaryDirectory() as d:
        sq = [(28000, 38740), (28030, 38740), (28030, 38744), (28000, 38744), (28000, 38740)]
        for layer, typ in (("PedestrainOverheadbridge_UnderPass", "PO"), ("SchoolZone", None), ("SilverZone", None)):
            os.makedirs(os.path.join(d, layer))
            row = {"TYP_CD": typ, "BCYL_WHL_R": "y", "LIFT_IND": ""} if typ else {"SITENAME": "WEST COAST DRIVE"}
            S._write(os.path.join(d, layer, "x"), 5, [[sq]], [row])
        areas = lta_areas(d)
    br = next(p for p in areas if p["kind"] == "bridge")
    assert len(br["outline"]) == 1 and len(br["outline"][0]) == 4 and br["ramp"] and not br["lift"], br
    wobbly = [(1.3, 103.8), (1.3, 103.8001), (1.3 + 1e-6, 103.8002), (1.3, 103.8003), (1.3003, 103.8003), (1.3003, 103.8), (1.3, 103.8)]
    assert simplify(wobbly) == [(1.3, 103.8), (1.3, 103.8003), (1.3003, 103.8003), (1.3003, 103.8)], simplify(wobbly)
    assert {p["name"] for p in areas if p["kind"] == "silverZone"} == {"West Coast Drive"}

    a = json.dumps(build([road, far2, bridge], [plain, twin], sg), sort_keys=True)
    b = json.dumps(build([bridge, far2, road], [twin, plain], sg), sort_keys=True)
    assert a == b, "same input in any order gives the same bytes"
    print("hazards checks passed")

if __name__ == "__main__":
    if sys.argv[1:2] == ["--check"]: check()
    else: main()
