"""Bundled raster map tiles for the offline map: Singapore, zoom 11-16, drawn
from the same OpenStreetMap extract as the road graph. Build time only.

    python -I scripts/map/tiles.py layers.pickle [zooms, e.g. 11-16]   (needs: shapely, pillow, numpy)
    python -I scripts/map/tiles.py layers.pickle --datamall datamall/ --preview out.png      before | light | dark sheet, no pack written

Output cyclingskibidi/tiles.pack, little-endian (must match TilePack in OfflineMap.swift):
    "TPK2", count:u32, n:u32, n x (light rgb, dark rgb), count x (z:u8, pad:3, x:u32, y:u32, offset:u32, length:u32), PNG bytes...
Tiles are palette PNGs in the light style; the app swaps each PLTE colour for its dark pair after dark.
Entry (0,0,0) is the plain sea tile, served for anything outside coverage.
"""
import argparse, io, json, math, os, pickle, struct, sys   # pickle: our own extract.py output, never downloaded
import numpy as np
from PIL import Image, ImageDraw, ImageFont
from shapely import STRtree, box, get_coordinates
from shapely.geometry import LineString, Polygon, Point
from shapely.ops import linemerge, polygonize, unary_union

ROOT = os.path.join(os.path.dirname(__file__), "../..")
OUT = os.path.join(ROOT, "cyclingskibidi/tiles.pack")
LON0, LON1, LAT0, LAT1 = 103.60, 104.10, 1.20, 1.48     # TilePack.coverage
parser = argparse.ArgumentParser()
parser.add_argument("layers")
parser.add_argument("zooms", nargs="?", default="11-16")
parser.add_argument("--datamall", help="cached CyclingPath and CoveredLinkWay directory")
parser.add_argument("--preview")
parser.add_argument("--vectors", action="store_true", help="build close-zoom vectors.pack instead of PNGs")
args = parser.parse_args()
PREVIEW = args.preview
a, b = map(int, args.zooms.split("-"))
ZOOMS = range(a, b + 1)
SS, BLOCK, MARGIN = 2, 8, 64        # supersample, tiles per block side, px of overdraw for labels/lines

# Cool neutral blocks, white streets and mint greens keep the cycling network prominent.
# Light and dark share one indexed PNG. Give each semantic pair a distinct light key.
LIGHT = dict(
    sea=(157, 213, 252), land=(242, 243, 246), park=(191, 235, 189), wood=(163, 221, 171), pitch=(176, 230, 194),
    cemetery=(207, 227, 205), sand=(250, 235, 201), airport=(228, 231, 240), building=(224, 226, 232),
    building_edge=(211, 214, 221), covered=(201, 216, 230), hatch=(119, 146, 171),
    motorway=((255, 202, 103), (235, 174, 74)), trunk=((255, 222, 146), (238, 194, 112)),
    primary=((255, 245, 211), (222, 211, 183)), secondary=((255, 255, 255), (205, 209, 218)),
    tertiary=((255, 255, 255), (212, 216, 224)), minor=((255, 255, 255), (219, 222, 229)),
    service=((255, 255, 255), (224, 226, 232)), path=((183, 185, 193), None), cycleway=((183, 110, 82), None),
    pcn=(83, 193, 137), rail=(157, 162, 175), runway=(204, 208, 220), taxiway=(213, 217, 226),
    label=(44, 51, 65), label_park=(35, 103, 65), label_station=(39, 88, 150))
DARK = dict(
    sea=(14, 42, 67), land=(33, 35, 42), park=(35, 68, 54), wood=(28, 58, 47), pitch=(43, 82, 68),
    cemetery=(45, 62, 54), sand=(67, 59, 46), airport=(40, 43, 54), building=(46, 49, 58),
    building_edge=(53, 56, 65), covered=(69, 86, 108), hatch=(133, 157, 183),
    motorway=((170, 125, 61), (109, 82, 49)), trunk=((144, 113, 65), (97, 78, 53)),
    primary=((116, 105, 85), (77, 71, 62)), secondary=((84, 89, 102), (59, 63, 75)),
    tertiary=((84, 89, 102), (55, 59, 70)), minor=((84, 89, 102), (49, 52, 62)),
    service=((84, 89, 102), (46, 49, 58)), path=((103, 109, 123), None), cycleway=((235, 148, 110), None),
    pcn=(53, 145, 104), rail=(93, 99, 113), runway=(65, 69, 83), taxiway=(55, 59, 73),
    label=(239, 242, 249), label_park=(148, 224, 173), label_station=(141, 195, 255))
AREA_MINZ = {"park": 11, "wood": 11, "water": 11, "airport": 11, "pitch": 14, "cemetery": 13, "sand": 13, "building": 15}
ROAD = {   # highway group -> {zoom: width px}, drawn bottom to top
    "cycleway": {14: 1, 15: 1.5, 16: 2},
    "path": {15: 1, 16: 1.5},
    "service": {15: 1.5, 16: 3},
    "minor": {14: 1.5, 15: 3, 16: 5},
    "tertiary": {13: 1.5, 14: 3, 15: 4.5, 16: 7},
    "secondary": {12: 1, 13: 2, 14: 3.5, 15: 5.5, 16: 8},
    "primary": {11: 1, 12: 1.6, 13: 2.5, 14: 4, 15: 6, 16: 8.5},
    "trunk": {11: 1.5, 12: 2, 13: 3, 14: 4.5, 15: 6.5, 16: 9},
    "motorway": {11: 2, 12: 2.5, 13: 3.5, 14: 5, 15: 7, 16: 10},
}
GROUP = {"motorway": "motorway", "motorway_link": "motorway", "trunk": "trunk", "trunk_link": "trunk",
         "primary": "primary", "primary_link": "primary", "secondary": "secondary", "secondary_link": "secondary",
         "tertiary": "tertiary", "tertiary_link": "tertiary", "residential": "minor", "unclassified": "minor",
         "living_street": "minor", "service": "service", "footway": "path", "path": "path", "pedestrian": "path",
         "track": "path", "bridleway": "path", "steps": "path", "cycleway": "cycleway"}
PCN = {12: 1.5, 13: 2, 14: 3, 15: 4, 16: 5}
LINE = {"river": ("sea", {12: 1.5, 13: 2, 14: 3, 15: 4, 16: 6}), "canal": ("sea", {12: 1.5, 13: 2, 14: 3, 15: 4, 16: 6}),
        "drain": ("sea", {15: 1.5, 16: 2.5}), "stream": ("sea", {15: 1, 16: 2}),
        "rail": ("rail", {12: 1, 13: 1, 14: 1.5, 15: 2, 16: 2.5}),
        "runway": ("runway", {12: 2, 13: 4, 14: 8, 15: 14, 16: 26}), "taxiway": ("taxiway", {14: 2, 15: 4, 16: 7})}
LABEL = {"town": (11, 13, 15, True), "suburb": (13, 16, 13, True), "island": (12, 16, 12, False),
         "quarter": (14, 16, 12, False), "neighbourhood": (15, 16, 11, False), "station": (14, 16, 11, False),
         "park": (15, 16, 11, False)}   # kind -> (minz, maxz, size pt, bold)
FONT = ("/System/Library/Fonts/HelveticaNeue.ttc", {False: 10, True: 1})   # (file, {bold: face index}): Medium, Bold

def contrast(a, b):   # WCAG ratio, as KitColor.contrast
    def lum(c): return sum(w * ((v / 255) / 12.92 if v / 255 <= 0.04045 else ((v / 255 + 0.055) / 1.055) ** 2.4)
                           for v, w in zip(c, (0.2126, 0.7152, 0.0722)))
    x, y = lum(a), lum(b)
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
for T in (LIGHT, DARK):   # labels sit on a land-coloured halo
    for k in ("label", "label_park", "label_station"):
        assert contrast(T[k], T["land"]) >= 4.5, f"{k} fails WCAG AA on land"

def px(z, lon, lat):
    n = 256 * 2 ** z
    return (lon + 180) / 360 * n, (1 - np.arcsinh(np.tan(np.radians(lat))) / math.pi) / 2 * n

def tile_range(z):
    (x0, y0), (x1, y1) = px(z, LON0, LAT1), px(z, LON1, LAT0)
    return int(x0 // 256), int(x1 // 256), int(y0 // 256), int(y1 // 256)

def lonlat(z, x, y):
    n = 256 * 2 ** z
    return x / n * 360 - 180, math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * y / n))))

print("loading", flush=True)
L = pickle.load(open(args.layers, "rb"))

# Land from the coastline. The extract's coastline has small breaks and is cut at
# the extract's edge, so chains whose ends nearly meet are closed into rings
# (islands) and the rest are run onto the box edge (Johor).
coast_pts = [p for c in L["coast"] for p in c]
cx0, cx1 = min(p[0] for p in coast_pts), max(p[0] for p in coast_pts)
cy0, cy1 = min(p[1] for p in coast_pts), max(p[1] for p in coast_pts)
B = box(cx0, cy0 - 0.05, cx1, cy1)
merged = linemerge([LineString(c) for c in L["coast"] if len(c) > 1])
chains = list(getattr(merged, "geoms", [merged]))
islands, open_chains = [], []
def to_edge(pt):   # an end within ~1 km of the box edge is cut there: run it onto the edge
    q = Point(pt)
    return [B.exterior.interpolate(B.exterior.project(q)).coords[0]] if B.exterior.distance(q) < 0.01 else []
for c in chains:
    a0, a1 = c.coords[0], c.coords[-1]
    if c.is_ring or math.dist(a0, a1) < 0.03:
        if len(c.coords) > 3:
            p = Polygon(c.coords)
            islands.append(p if p.is_valid else p.buffer(0))
    else:
        open_chains.append(LineString(to_edge(a0) + list(c.coords) + to_edge(a1)))
# The open sea is the face along the box's south edge (well below any coast);
# every other face, islands and Johor alike, is land.
faces = list(polygonize(unary_union([B.exterior] + open_chains + [i.exterior for i in islands if i.geom_type == "Polygon"])))
land_faces = [f for f in faces if f.bounds[1] > B.bounds[1] + 1e-9]
land = unary_union(land_faces)
print("land km2 ~", round(land.area * 111.195 ** 2), "from", len(land_faces), "of", len(faces), "faces", flush=True)

def polys(rings):
    out = []
    for ring, holes in rings:
        if len(ring) >= 4:
            p = Polygon(ring, [h for h in holes if len(h) >= 4])
            out.append(p if p.is_valid else p.buffer(0))
    return out

areas = {k: [] for k in AREA_MINZ}
named_parks = []
for kind, name, rings in L["areas"]:
    for p in polys(rings):
        if p.is_empty: continue
        areas[kind].append(p)
        if kind in ("park", "wood") and name and p.area > 2e-6: named_parks.append((name, p))
trees = {k: (STRtree(v), v) for k, v in areas.items() if v}
roads = {g: [] for g in ROAD}
for tags, pts, _ in L["roads"]:
    g = GROUP.get(tags.get("highway"))
    if g and tags.get("area") != "yes" and tags.get("tunnel") != "yes": roads[g].append(LineString(pts))
if args.datamall:
    from shapely import build_area
    from shapely.geometry import MultiLineString
    sys.path.insert(0, os.path.join(ROOT, "scripts/datamall"))
    import shp

    def parts(layer):
        for geom, _ in shp.load(layer, root=args.datamall):
            yield [[(lon, lat) for lat, lon in part] for part in geom if len(part) >= 2]

    cycling = [LineString(line) for feature in parts("CyclingPath") for line in feature]
    covered = [build_area(MultiLineString(rings)) for rings in parts("CoveredLinkWay") if rings]
    cycling_index = STRtree(cycling), cycling
    covered_index = STRtree(covered), covered
    print(len(cycling), "cycling lines,", len(covered), "covered walkways", flush=True)

road_trees = {g: (STRtree(v), v) for g, v in roads.items() if v}
lines = {}
for kind, pts in L["lines"]:
    lines.setdefault(kind, []).append(LineString(pts))
line_trees = {k: (STRtree(v), v) for k, v in lines.items()}
pcn = [LineString([(c[0], c[1]) for c in f["geometry"]["coordinates"]])
       for f in json.load(open(os.path.join(ROOT, "cyclingskibidi/pcn-seed.geojson")))["features"]
       if f["geometry"]["type"] == "LineString" and len(f["geometry"]["coordinates"]) > 1]
pcn_tree = STRtree(pcn)
labels = [(k, n, lo, la) for k, n, lo, la in L["labels"]]
labels += [("park", n, p.representative_point().x, p.representative_point().y) for n, p in named_parks]
if args.vectors:
    if not args.datamall: parser.error("--vectors needs --datamall for cycling and shelter geometry")
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from vectors import build
    build(ROOT, tile_range(16), px, lonlat, LIGHT, DARK, land, trees, line_trees, LINE,
          (pcn_tree, pcn), road_trees, ROAD, covered_index, cycling_index, labels, L["roads"])
    sys.exit(0)

fonts = {}

def font(size, bold):
    if (size, bold) not in fonts: fonts[(size, bold)] = ImageFont.truetype(FONT[0], size * SS, index=FONT[1][bold])
    return fonts[(size, bold)]

def render_block(z, bx, by, nx, ny, T=LIGHT):
    """Tiles (bx..bx+nx, by..by+ny) at zoom z, in theme T -> {(x, y): PIL image}."""
    W, H = (nx * 256 + 2 * MARGIN) * SS, (ny * 256 + 2 * MARGIN) * SS
    ox, oy = bx * 256 - MARGIN, by * 256 - MARGIN
    lo0, la1 = lonlat(z, ox, oy); lo1, la0 = lonlat(z, ox + W / SS, oy + H / SS)
    view = box(lo0, la0, lo1, la1)
    deg_px = (lo1 - lo0) / (W / SS)
    img = Image.new("RGB", (W, H), T["sea"])
    d = ImageDraw.Draw(img)

    def xy(geom):
        c = get_coordinates(geom)
        x, y = px(z, c[:, 0], c[:, 1])
        return list(zip(((x - ox) * SS).tolist(), ((y - oy) * SS).tolist()))

    def fill(geoms, color, outline=None, hatch=None):
        mask = Image.new("L", (W, H), 0)
        md = ImageDraw.Draw(mask)
        holes = []
        for g in geoms:
            for p in getattr(g, "geoms", [g]):
                if p.geom_type != "Polygon" or p.is_empty: continue
                b = p.bounds
                if (b[2] - b[0]) / deg_px < 1 and (b[3] - b[1]) / deg_px < 1: continue
                s = p.simplify(deg_px * 0.4) if z < 15 else p
                if s.is_empty or s.geom_type != "Polygon": continue
                ext = xy(s.exterior)
                if len(ext) >= 3: md.polygon(ext, fill=255)
                holes += [xy(r) for r in s.interiors]
        for h in holes:
            if len(h) >= 3: md.polygon(h, fill=0)
        img.paste(color, mask=mask)
        if hatch:
            # Anchor the diagonal stripes to world pixels across block boundaries.
            stripes = Image.new("1", (W, H))
            draw = ImageDraw.Draw(stripes)
            for x in range(-H - ((ox + oy) * SS - H) % (4 * SS), W, 4 * SS):
                draw.line((x, H, x + H, 0), fill=1, width=SS)
            mask.paste(0, mask=stripes)
            img.paste(hatch, mask=mask)
        if outline:
            for g in geoms:
                for p in getattr(g, "geoms", [g]):
                    if p.geom_type == "Polygon" and not p.is_empty and p.area / deg_px ** 2 > 30:
                        d.line(xy(p.exterior), fill=outline, width=1)

    def stroke(geoms, color, width, casing=None):
        w = max(1, round(width * SS))
        segs = [xy(g) for g in geoms]
        if casing:
            for s in segs:
                if len(s) > 1: d.line(s, fill=casing, width=w + 2 * SS, joint="curve")
        for s in segs:
            if len(s) > 1: d.line(s, fill=color, width=w, joint="curve")

    def query(tree_geoms):
        tree, geoms = tree_geoms
        return [geoms[i] for i in tree.query(view)]

    fill([land.intersection(view)], T["land"])
    for kind in ("airport", "sand", "cemetery", "pitch", "park", "wood", "water", "building"):
        if z >= AREA_MINZ[kind] and kind in trees:
            fill(query(trees[kind]), T["sea" if kind == "water" else kind], T["building_edge"] if kind == "building" else None)
    for kind in ("river", "canal", "drain", "stream", "runway", "taxiway", "rail"):
        color, widths = LINE[kind]
        if z in widths and kind in line_trees: stroke(query(line_trees[kind]), T[color], widths[z])
    if z in PCN: stroke(query((pcn_tree, pcn)), T["pcn"], PCN[z] + 2)   # under the paths: a sage band
    for g, widths in ROAD.items():
        fillc, casing = T[g]
        if z in widths and g in road_trees: stroke(query(road_trees[g]), fillc, widths[z], casing if z >= 13 else None)

    if args.datamall:
        if z >= 16:
            roofs = query(covered_index)
            if roofs: fill(roofs, T["covered"], hatch=T["hatch"])
        if z in ROAD["cycleway"]:
            stroke(query(cycling_index), T["cycleway"][0], ROAD["cycleway"][z])

    placed = []
    for kind, name, lo, la in sorted(labels, key=lambda l: list(LABEL).index(l[0]) if l[0] in LABEL else 99):
        if kind not in LABEL: continue
        minz, maxz, size, bold = LABEL[kind]
        if not (minz <= z <= maxz) or not (lo0 <= lo <= lo1 and la0 <= la <= la1): continue
        x, y = px(z, lo, la)
        x, y = (x - ox) * SS, (y - oy) * SS
        f = font(size, bold)
        l, t, r, b = d.textbbox((x, y), name, font=f, anchor="mm", stroke_width=2 * SS)
        if any(not (r < pl or l > pr or b < pt or t > pb) for pl, pt, pr, pb in placed): continue
        placed.append((l, t, r, b))
        color = T["label_park"] if kind == "park" else T["label_station"] if kind == "station" else T["label"]
        d.text((x, y), name, font=f, anchor="mm", fill=color, stroke_width=2 * SS, stroke_fill=T["land"])

    img = img.resize((W // SS, H // SS), Image.LANCZOS)
    out = {}
    for i in range(nx):
        for j in range(ny):
            x, y = MARGIN + i * 256, MARGIN + j * 256
            out[(bx + i, by + j)] = img.crop((x, y, x + 256, y + 256))
    return out

PALETTE = None   # one palette for every tile, so colours match across tile edges
def quantize(im): return im.quantize(palette=PALETTE, dither=Image.Dither.NONE)
def png(im):
    buf = io.BytesIO()
    quantize(im).save(buf, "PNG", optimize=True)
    return buf.getvalue()

def tile_at(z, lon, lat):
    x, y = px(z, lon, lat)
    return int(x // 256), int(y // 256)

# The palette comes from dense sample blocks (roads, parks, water, buildings, labels, the PCN).
# Each is also drawn in DARK; the mean DARK colour under each palette entry is its night colour,
# so antialiased edges and label halos darken the way a real dark render would.
SAMPLES = [(15, 103.835, 1.300), (16, 103.925, 1.300), (12, 103.85, 1.33)]   # Orchard, East Coast Park, the island
_light, _dark = [], []
for _z, _lo, _la in SAMPLES:
    _bx, _by = tile_at(_z, _lo, _la)
    _light += render_block(_z, _bx - 2, _by - 2, 4, 4).values()
    _dark += render_block(_z, _bx - 2, _by - 2, 4, 4, DARK).values()
def strip(ims):
    out = Image.new("RGB", (256 * len(ims), 256))
    for i, im in enumerate(ims): out.paste(im, (i * 256, 0))
    return out
# Every exact style colour gets its own entry, so no two features share one (the PCN band once
# shared an entry with label edges and glowed at night); median cut fills in the blends.
_keys = list(dict.fromkeys(c for v in LIGHT.values() for c in (v if isinstance(v[0], tuple) else (v,)) if c))
_cut = strip(_light).quantize(colors=64, method=Image.Quantize.MEDIANCUT).getpalette()[:64 * 3]
_cols = list(dict.fromkeys(_keys + [tuple(_cut[i:i + 3]) for i in range(0, len(_cut), 3)]))
PALETTE = Image.new("P", (1, 1))
PALETTE.putpalette([v for c in _cols for v in c])
_idx = np.asarray(quantize(strip(_light))).ravel()
_rgb = np.asarray(strip(_dark)).reshape(-1, 3).astype(float)
_pal = np.array(_cols)
_seen = {i: _rgb[_idx == i].mean(0) for i in np.unique(_idx)}
# Narrow roofs rarely yield solid pixels in the samples. Keep their night colours
# distinct from nearby water and building blends.
_roof = {LIGHT[k]: DARK[k] for k in ("covered", "hatch")}
NIGHT = []   # (light rgb, dark rgb) per palette entry; an entry no sample pixel chose borrows its nearest seen neighbour's
for i, c in enumerate(_pal):
    j = i if i in _seen else min(_seen, key=lambda k: ((_pal[k] - c) ** 2).sum())
    light = tuple(int(v) for v in c)
    NIGHT.append((light, _roof.get(light, tuple(int(round(v)) for v in _seen[j]))))
assert len({l for l, _ in NIGHT}) == len(NIGHT), "two palette entries share a colour: the app maps by colour"
_find = dict(NIGHT)
assert contrast(_find[min(_find, key=lambda c: sum(c))], DARK["land"]) >= 4.5, "the darkest label colour must turn light at night"

def night(im):   # what the app does to a tile after dark
    q = quantize(im)
    q.putpalette([v for c in _pal for v in _find[tuple(int(x) for x in c)]])
    return q.convert("RGB")

if PREVIEW:   # before | light | dark for a few spots, from the current pack and the new style
    old = open(OUT, "rb").read()
    n = struct.unpack_from("<I", old, 4)[0]
    start = 12 + 6 * struct.unpack_from("<I", old, 8)[0] if old[:4] == b"TPK2" else 8
    oidx = {}
    for i in range(n):
        z, x, y, o, l = struct.unpack_from("<B3xIIII", old, start + 20 * i)
        oidx[(z, x, y)] = (o, l)
    rows = []
    for place, lo, la in [("Tampines", 103.945, 1.353), ("Jurong East", 103.742, 1.333),
                          ("Raffles Place", 103.8515, 1.284)]:
        z = 16
        bx, by = tile_at(z, lo, la)
        bx -= 1
        by = round(px(z, lo, la)[1] / 256) - 1
        new = render_block(z, bx, by, 3, 2)
        row = Image.new("RGB", (3 * 768 + 40, 512), (255, 255, 255))
        for (x, y), im in new.items():
            dx, dy = (x - bx) * 256, (y - by) * 256
            if (z, x, y) in oidx:
                o, l = oidx[(z, x, y)]
                row.paste(Image.open(io.BytesIO(old[o:o + l])).convert("RGB"), (dx, dy))
            row.paste(quantize(im).convert("RGB"), (768 + 20 + dx, dy))
            row.paste(night(im), (2 * 768 + 40 + dx, dy))
        panel = Image.new("RGB", (row.width, 560), "white")
        panel.paste(row, (0, 48))
        for i, title in enumerate((place + "  /  Current", "Light", "Dark")):
            ImageDraw.Draw(panel).text((i * 788, 9), title, font=font(12, True), fill=LIGHT["label"])
        rows.append(panel)
    sheet = Image.new("RGB", (rows[0].width, sum(r.height + 20 for r in rows)), (255, 255, 255))
    for i, r in enumerate(rows): sheet.paste(r, (0, i * 580))
    sheet.save(PREVIEW)
    print("preview ->", PREVIEW)
    sys.exit()

blobs, entries = {}, []
def add(z, x, y, data):
    if data not in blobs: blobs[data] = len(blobs)
    entries.append((z, x, y, blobs[data]))
add(0, 0, 0, png(Image.new("RGB", (256, 256), LIGHT["sea"])))
for z in ZOOMS:
    x0, x1, y0, y1 = tile_range(z)
    count = 0
    for bx in range(x0, x1 + 1, BLOCK):
        for by in range(y0, y1 + 1, BLOCK):
            for (x, y), im in render_block(z, bx, by, min(BLOCK, x1 + 1 - bx), min(BLOCK, y1 + 1 - by)).items():
                add(z, x, y, png(im)); count += 1
    print(f"z{z}: {count} tiles, {len(blobs)} distinct so far", flush=True)

data = list(blobs)
head = 12 + 6 * len(NIGHT)
offsets, pos = [], head + 20 * len(entries)
for b in data: offsets.append(pos); pos += len(b)
with open(OUT, "wb") as f:
    f.write(b"TPK2" + struct.pack("<II", len(entries), len(NIGHT)))
    for l, d in NIGHT: f.write(bytes(l + d))
    for z, x, y, k in entries: f.write(struct.pack("<B3xIIII", z, x, y, offsets[k], len(data[k])))
    for b in data: f.write(b)
print(f"{len(entries)} tiles, {len(data)} distinct, {os.path.getsize(OUT)} bytes -> {OUT}")
