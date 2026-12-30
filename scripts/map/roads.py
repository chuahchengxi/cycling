"""Bundled road network for offline routing: cyclable OSM ways in Singapore as a
compact directed graph. Build time only; see extract.py for the input.

    python -I scripts/map/roads.py layers.pickle [--datamall datamall/]

Output cyclingskibidi/roads.bin, little-endian (must match RoadGraph.swift):
    "RDG2", n:u32, m:u32,
    lat:i32[n] lon:i32[n] (degrees * 1e6), first:u32[n+1] (CSR row starts),
    to:u32[m], len:u16[m] (half-metres), cls:u8[m], flags:u8[m], optional "SRF1" surface:u8[m]
Classes: 0 cycleway, 1 path/footway, 2 minor road, 3 tertiary, 4 secondary,
5 primary, 6 trunk. Expressways and steps are left out: no cycling there.
Flags (EdgeFlags in the app): 1 footpath, 2 barrier, 4 narrow (< 1.2 m), 8 lit, 16 unlit,
32 LTA cycling path, 64 covered path.

With --datamall DIR (scripts/datamall/pull.py), paths (classes 0-1) are checked against LTA's
CyclingPath and Footpath layers; the closer one decides. Along an LTA cycling path: flag 32,
never a footpath. Along an LTA footpath: a footpath, unless OSM says it's a cycleway or
signed for bicycles (park connectors aren't in LTA's cycling layer). Roads are left alone.

Also writes cyclingskibidi/walk.bin, the same format: every way a person may walk
(steps included), every edge both ways, flag 32 for covered edges only. Read by RoadNetwork.walkGraph().

    python -I scripts/map/roads.py --check      # flag self-checks, no data needed
"""
import math, os, pickle, struct, sys   # pickle: our own extract.py output, never downloaded
from collections import defaultdict

OUT = os.path.join(os.path.dirname(__file__), "../../cyclingskibidi/roads.bin")
WALK_OUT = os.path.join(os.path.dirname(__file__), "../../cyclingskibidi/walk.bin")
CLASS = {"cycleway": 0, "footway": 1, "path": 1, "pedestrian": 1, "track": 1, "bridleway": 1,
         "living_street": 2, "residential": 2, "service": 2, "unclassified": 2,
         "tertiary": 3, "tertiary_link": 3, "secondary": 4, "secondary_link": 4,
         "primary": 5, "primary_link": 5, "trunk": 6, "trunk_link": 6}
SIMPLIFY_M = 2.0      # Douglas-Peucker tolerance between junctions
MIN_COMPONENT = 50    # drop islands of road too small to route on

def metres(a, b):
    dl = math.radians(b[1] - a[1]); dn = math.radians(b[0] - a[0])
    h = math.sin(dl / 2) ** 2 + math.cos(math.radians(a[1])) * math.cos(math.radians(b[1])) * math.sin(dn / 2) ** 2
    return 2 * 6371008.8 * math.asin(math.sqrt(h))

def rdp(pts, tol):
    """Indices to keep from pts (lon,lat), first and last always."""
    if len(pts) < 3: return list(range(len(pts)))
    k = math.cos(math.radians(pts[0][1])) * 111195
    xy = [(p[0] * k, p[1] * 111195) for p in pts]
    keep, stack = {0, len(pts) - 1}, [(0, len(pts) - 1)]
    while stack:
        i, j = stack.pop()
        (x1, y1), (x2, y2) = xy[i], xy[j]
        dx, dy = x2 - x1, y2 - y1
        L = math.hypot(dx, dy) or 1e-9
        best, bi = 0, None
        for t in range(i + 1, j):
            d = abs(dy * (xy[t][0] - x1) - dx * (xy[t][1] - y1)) / L
            if d > best: best, bi = d, t
        if bi is not None and best > tol:
            keep.add(bi); stack += [(i, bi), (bi, j)]
    return sorted(keep)

def rideable(tags):
    """Whether a way may be cycled: a road class we route on, not an area, and
    not tagged bicycle=no or private access (unless bicycles are explicitly let in)."""
    hw = tags.get("highway")
    if hw not in CLASS or tags.get("area") == "yes": return False
    if tags.get("bicycle") == "no": return False
    # Offline routes must work at any time, including outside Sunday lane hours.
    if "bicycle:conditional" in tags and "bicycle" not in tags: return False
    if tags.get("access") in ("private", "no") and tags.get("bicycle") not in ("yes", "designated"): return False
    return True

def oneway(tags, c):
    if c == 1 or tags.get("oneway:bicycle") == "no": return "no"
    return tags.get("oneway", "yes" if tags.get("junction") == "roundabout" else "no")

def walkable(tags):
    """Whether a person may walk a way: any road class we route on, or steps; a pedestrian
    plaza (area) by its outline; not foot=no, nor private unless people are let in."""
    hw = tags.get("highway")
    if hw not in CLASS and hw != "steps": return False
    if tags.get("area") == "yes" and hw not in ("pedestrian", "footway"): return False
    if tags.get("foot") == "no": return False
    if tags.get("access") in ("private", "no") and tags.get("foot") not in ("yes", "designated", "permissive"): return False
    return True

FOOTWAY, BARRIER, NARROW, LIT, UNLIT, LTA_CYCLING = 1, 2, 4, 8, 16, 32
MAYFOOT = 128         # build-time only: OSM doesn't say bicycles may use this path; never written
LTA_TOL = 3.0         # ponytail: metres from an LTA line; tune with datamall/review/paths.geojson
CYCLEWAY_TOL = 5.0    # an OSM cycleway is often drawn between LTA's cycling path and footpath lines

def lta_flags(f, c, dc, df):
    """Flags after LTA: dc/df the edge's mean distance to a cycling path/footpath it runs along, or None.
    An OSM cycleway along an LTA cycling path is one, whatever footpath LTA draws beside it (a shared
    corridor is two LTA lines, one OSM line). An OSM footway or path goes to the closer LTA line."""
    if dc is not None and (c == 0 or df is None or dc <= df): return (f | LTA_CYCLING) & ~FOOTWAY
    if df is not None and f & MAYFOOT: return f | FOOTWAY
    return f

def lta_paths(kept, edges, root):
    """Applies lta_flags to every path edge. Prints counts and writes a review sample."""
    import json, random
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import match, shp, svy21
    def index(layer): return match.Index([part for g, _ in shp.read(shp.path(layer, root)) for part in g])
    cyc, foot = index("CyclingPath"), index("Footpath")
    xy = [svy21.from_wgs84(lat, lon)[::-1] for lon, lat in kept]
    memo, out, km = {}, [], defaultdict(float)
    for a, b, d, c, f in edges:
        if c <= 1:
            k = (min(a, b), max(a, b))
            if k not in memo:
                memo[k] = (match.along(cyc, xy[a], xy[b], CYCLEWAY_TOL if c == 0 else LTA_TOL), match.along(foot, xy[a], xy[b], LTA_TOL))
            g = lta_flags(f, c, *memo[k])
            if a < b:   # count each way once (km of path)
                if f & FOOTWAY and not g & FOOTWAY: km["footpath -> LTA cycling"] += d / 2000
                if g & FOOTWAY and not f & FOOTWAY: km["path -> LTA footpath"] += d / 2000
                if g & LTA_CYCLING: km["LTA cycling, total"] += d / 2000
            f = g
        out.append((a, b, d, c, f))
    for name, v in km.items(): print(f"  {name}: {v:.0f} km")
    lta_km = sum(math.hypot(q[0] - p[0], q[1] - p[1]) for g, _ in shp.read(shp.path("CyclingPath", root)) for part in g for p, q in zip(part, part[1:])) / 1000
    print(f"  LTA cycling path: {lta_km:.0f} km in the layer, {km['LTA cycling, total'] / max(lta_km, 1):.0%} matched to OSM paths")
    rnd, feats = random.Random(1), []
    for name, test in (("lost footpath", lambda f, g: f & FOOTWAY and not g & FOOTWAY), ("gained footpath", lambda f, g: g & FOOTWAY and not f & FOOTWAY)):
        hits = [(a, b) for (a, b, _, _, f), (_, _, _, _, g) in zip(edges, out) if a < b and test(f, g)]
        for a, b in rnd.sample(hits, min(200, len(hits))):
            feats.append({"type": "Feature", "properties": {"change": name},
                          "geometry": {"type": "LineString", "coordinates": [list(kept[a]), list(kept[b])]}})
    os.makedirs(os.path.join(root, "review"), exist_ok=True)
    json.dump({"type": "FeatureCollection", "features": feats}, open(os.path.join(root, "review", "paths.geojson"), "w"))
    return out

WALK_COVERED = 32  # walk.bin has no cycling classification
ROAD_COVERED = 64

def outline(parts):
    import shapely
    # Build all rings together so holes and separate islands survive.
    return shapely.build_area(shapely.MultiLineString(parts))

def mark_covered(kept, edges, root, bit):
    import shapely
    import numpy as np
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../datamall"))
    import shp, svy21
    roofs = [outline(g) for g, _ in shp.read(shp.path("CoveredLinkWay", root))]
    bridges = "PedestrainOverheadbridge_UnderPass"
    roofs.extend(outline(g) for g, attrs in shp.read(shp.path(bridges, root))
                 if attrs.get("SHLTR_IND") == "Y")
    tree = shapely.STRtree(roofs)
    xy = np.array([svy21.from_wgs84(lat, lon) for lon, lat in kept])
    count = 0
    for start in range(0, len(edges), 50000):
        batch = edges[start:start + 50000]
        a, b = np.array([(a, b) for a, b, *_ in batch]).T
        mid = (xy[a] + xy[b]) / 2
        hits, _ = tree.query(shapely.points(mid[:, 1], mid[:, 0]), predicate="within")
        for i in np.unique(hits):
            u, v, d, c, f = batch[i]
            # A sheltered footbridge does not shelter the street below it.
            if bit == ROAD_COVERED and c > 1: continue
            edges[start + i] = (u, v, d, c, f | bit)
            count += 1
    print(f"  LTA covered: {count} directed edges from {len(roofs)} outlines")

def way_flags(tags):
    """Flags that hold for the whole way (barriers are per node, added per edge)."""
    f = 0
    # A footpath, unless it is signed for bicycles too (a shared path).
    # A crossing is a way over a road, not a footpath.
    if tags.get("highway") in ("footway", "pedestrian") and tags.get("bicycle") != "designated" \
            and tags.get("footway") != "crossing": f |= FOOTWAY
    try:
        if float(tags.get("width", "").replace("m", "").strip()) < 1.2: f |= NARROW
    except ValueError:
        pass
    lit = tags.get("lit")
    if lit == "no": f |= UNLIT
    elif lit: f |= LIT
    return f

def check():
    from shapely import Point
    roof = outline([[(0,0),(8,0),(8,8),(0,8),(0,0)], [(2,2),(6,2),(6,6),(2,6),(2,2)]])
    assert roof.contains(Point(1,1)) and not roof.contains(Point(4,4))
    assert way_flags({"highway": "footway"}) == FOOTWAY
    assert way_flags({"highway": "footway", "bicycle": "designated"}) == 0, "a shared path is not a footpath"
    assert way_flags({"highway": "footway", "footway": "crossing"}) == 0, "a road crossing is not a footpath"
    assert way_flags({"highway": "cycleway", "width": "1.0 m", "lit": "yes"}) == NARROW | LIT
    assert way_flags({"highway": "path", "width": "2", "lit": "no"}) == UNLIT
    assert way_flags({"highway": "residential", "width": "wide"}) == 0, "an unreadable width is ignored"
    # LTA: the closer layer decides; OSM's bicycle permission beats an LTA footpath.
    assert lta_flags(FOOTWAY, 1, 0.5, None) == LTA_CYCLING, "an OSM footway along an LTA cycling path"
    assert lta_flags(FOOTWAY | MAYFOOT, 1, 1.5, 0.4) == FOOTWAY | MAYFOOT, "a footway nearer the footpath beside it"
    assert lta_flags(0, 0, 1.5, 0.4) == LTA_CYCLING, "a cycleway between LTA's two lines of a shared path"
    assert lta_flags(MAYFOOT, 1, None, 0.5) == MAYFOOT | FOOTWAY, "an OSM path along an LTA footpath"
    assert lta_flags(0, 0, None, 0.5) == 0, "an OSM cycleway or signed path stays rideable"
    assert lta_flags(LIT, 1, None, None) == LIT
    sunday = {"highway": "cycleway", "bicycle:conditional": "designated @ (Su 05:00-11:00)"}
    assert not rideable(sunday)
    assert rideable(dict(sunday, bicycle="yes"))
    assert not rideable(dict(sunday, bicycle="no"))
    assert oneway({"junction": "roundabout"}, 3) == "yes"
    assert oneway({"junction": "roundabout", "oneway": "no"}, 3) == "no"
    assert oneway({"junction": "circular"}, 3) == "no"
    assert oneway({"oneway": "yes"}, 0) == "yes"
    assert oneway({"oneway": "-1"}, 0) == "-1"
    assert oneway({"oneway": "yes", "oneway:bicycle": "no"}, 0) == "no"
    assert oneway({"oneway": "yes"}, 1) == "no"
    assert walkable({"highway": "steps"})
    assert walkable({"highway": "footway", "bicycle": "no"})
    assert not walkable({"highway": "motorway"})
    assert not walkable({"highway": "residential", "foot": "no"})
    assert not walkable({"highway": "service", "access": "private"})
    assert walkable({"highway": "service", "access": "private", "foot": "yes"})
    assert walkable({"highway": "pedestrian", "area": "yes"}), "a plaza is walked by its outline"
    assert not walkable({"highway": "service", "area": "yes"})
    # Two-way edges even on a one-way street; nothing too small is dropped below the minimum.
    _, edges, _ = build_graph([(1, "no", [(103.8, 1.3), (103.801, 1.3)], [1, 2], 0)], set(), min_component=1)
    assert sorted((a, b) for a, b, *_ in edges) == [(0, 1), (1, 0)]
    print("roads.py checks pass")

# Keep material in the upper bits during the graph build and split it off at export.
# 0 is unmapped. Codes match RouteSurface in RoutePathBreakdown.swift.
SURFACE = {
    "asphalt": 1, "concrete": 2, "concrete:plates": 2, "concrete:lanes": 2,
    "paving_stones": 3, "bricks": 3, "tiles": 3, "sett": 3, "cobblestone": 3,
    "paved": 4, "wood": 5, "gravel": 6, "fine_gravel": 6, "compacted": 6,
    "dirt": 7, "earth": 7, "ground": 7, "sand": 7, "mud": 7, "grass": 7, "unpaved": 7,
}

def main():
    if sys.argv[1] == "--check": return check()
    L = pickle.load(open(sys.argv[1], "rb"))
    dm = sys.argv[sys.argv.index("--datamall") + 1] if "--datamall" in sys.argv else None
    barriers = L["barriers"]
    ways = []
    for tags, pts, refs in L["roads"]:
        if not rideable(tags): continue
        c = CLASS[tags["highway"]]
        ow = oneway(tags, c)
        may_foot = MAYFOOT if c == 1 and tags.get("bicycle") not in ("yes", "designated") else 0
        ways.append((c, ow, pts, refs, way_flags(tags) | may_foot | (SURFACE.get(tags.get("surface"), 0) << 8)))

    kept, edges, sizes = build_graph(ways, barriers)
    if dm:
        edges = lta_paths(kept, edges, dm)
    edges = sorted((a, b, d, c, f & ~MAYFOOT) for a, b, d, c, f in edges)   # the same order as without MAYFOOT
    if dm: mark_covered(kept, edges, dm, ROAD_COVERED)
    surfaces = bytes(f >> 8 for *_, f in edges)
    print(f"  Mapped surfaces: {len(surfaces)-surfaces.count(0)} directed edges")
    write_graph(OUT, kept, edges, surfaces)
    for name, bit in (("footpath", FOOTWAY), ("barrier", BARRIER), ("narrow", NARROW), ("lit", LIT), ("unlit", UNLIT), ("LTA cycling", LTA_CYCLING)):
        print(f"  {name}: {sum(1 for e in edges if e[4] & bit)} edges")
    print(f"{len(kept)} nodes, {len(edges)} directed edges, {len(sizes)} components (largest {max(sizes)}), {os.path.getsize(OUT)} bytes")

    walk = [(1 if tags["highway"] == "steps" else CLASS[tags["highway"]], "no", pts, refs, 0)
            for tags, pts, refs in L["roads"] if walkable(tags)]
    kept, edges, sizes = build_graph(walk, set())
    if dm: mark_covered(kept, edges, dm, WALK_COVERED)
    write_graph(WALK_OUT, kept, edges)
    print(f"walk: {len(kept)} nodes, {len(edges)} directed edges, {os.path.getsize(WALK_OUT)} bytes")

def build_graph(ways, barriers, min_component=MIN_COMPONENT):
    """ways: (cls, oneway, pts (lon,lat), node refs, flags). Returns (coords, sorted edges, component sizes)."""
    uses = defaultdict(int)
    for _, _, _, refs, _ in ways:
        for i, r in enumerate(refs):
            uses[r] += 2 if i in (0, len(refs) - 1) else 1

    index, coords = {}, []
    def node(ref, p):
        if ref not in index:
            index[ref] = len(coords); coords.append(p)
        return index[ref]

    edges = []   # (a, b, half-metres, cls, flags)
    for c, ow, pts, refs, wf in ways:
        cut = [0] + [i for i in range(1, len(refs) - 1) if uses[refs[i]] > 1] + [len(refs) - 1]
        for s, e in zip(cut, cut[1:]):
            keep = [s + k for k in rdp(pts[s:e + 1], SIMPLIFY_M)]
            for i, j in zip(keep, keep[1:]):
                a, b = node(refs[i], pts[i]), node(refs[j], pts[j])
                if a == b: continue
                d = min(65535, round(sum(metres(pts[t], pts[t + 1]) for t in range(i, j)) * 2))
                f = wf | (BARRIER if any(r in barriers for r in refs[i:j + 1]) else 0)
                if ow in ("yes", "true", "1"): edges.append((a, b, d, c, f))
                elif ow == "-1": edges.append((b, a, d, c, f))
                else: edges += [(a, b, d, c, f), (b, a, d, c, f)]

    # Keep components big enough to route on (undirected connectivity).
    adj = defaultdict(list)
    for a, b, *_ in edges: adj[a].append(b); adj[b].append(a)
    comp, sizes = {}, []
    for s in range(len(coords)):
        if s in comp or s not in adj: continue
        cid, stack, n = len(sizes), [s], 0
        comp[s] = cid
        while stack:
            u = stack.pop(); n += 1
            for v in adj[u]:
                if v not in comp: comp[v] = cid; stack.append(v)
        sizes.append(n)
    alive = [comp.get(i) is not None and sizes[comp[i]] >= min_component for i in range(len(coords))]
    remap, kept = {}, []
    for i, ok in enumerate(alive):
        if ok: remap[i] = len(kept); kept.append(coords[i])
    edges = sorted((remap[a], remap[b], d, c, f) for a, b, d, c, f in edges if alive[a] and alive[b])
    return kept, edges, sizes

def write_graph(path, kept, edges, surfaces=None):
    n, m = len(kept), len(edges)
    first = [0] * (n + 1)
    for a, *_ in edges: first[a + 1] += 1
    for i in range(n): first[i + 1] += first[i]
    with open(path, "wb") as f:
        f.write(b"RDG2" + struct.pack("<II", n, m))
        f.write(struct.pack(f"<{n}i", *[round(p[1] * 1e6) for p in kept]))
        f.write(struct.pack(f"<{n}i", *[round(p[0] * 1e6) for p in kept]))
        f.write(struct.pack(f"<{n + 1}I", *first))
        f.write(struct.pack(f"<{m}I", *[e[1] for e in edges]))
        f.write(struct.pack(f"<{m}H", *[e[2] for e in edges]))
        f.write(struct.pack(f"<{m}B", *[e[3] for e in edges]))
        f.write(bytes(e[4] & 255 for e in edges))
        if surfaces is not None: f.write(b"SRF1" + surfaces)

if __name__ == "__main__":
    main()
