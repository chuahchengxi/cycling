"""Build VEC1 from the same layers as tiles.py. Little endian, decoded in VectorMap.swift.
Each z16 cell contains styled paths at 1/64 pixel resolution and UTF-8 label anchors.
Clip with a margin for line joins. Place labels globally so adjacent tiles agree.
"""
import math
from collections import defaultdict
from pathlib import Path
import struct

import numpy as np
from shapely import LineString, box, clip_by_rect


def place_labels(labels, roads, px):
    candidates = []
    for kind, name, lon, lat in labels:
        ink = {"park": "label_park", "station": "label_station"}.get(kind, "label")
        candidates.append((16, 0 if kind == "station" else 1, name, lon, lat, 0, ink))
    for tags, points, _ in roads:
        if not tags.get("name") or tags.get("tunnel") == "yes": continue
        kind = tags.get("highway")
        if kind not in ("primary", "secondary", "tertiary", "residential", "unclassified", "living_street"): continue
        line = LineString(points)
        if line.length < 0.00025: continue
        mid = line.interpolate(.5, normalized=True)
        a, b = (line.interpolate(f, normalized=True) for f in (.35, .65))
        angle = (math.degrees(math.atan2(a.y - b.y, b.x - a.x)) + 90) % 180 - 90
        level = 17 if kind in ("primary", "secondary", "tertiary") else 18
        candidates.append((level, 2, tags["name"], mid.x, mid.y, round(angle), "label"))

    cells, occupied = defaultdict(list), defaultdict(list)
    for level, priority, name, lon, lat, angle, ink in sorted(candidates):
        if not name or len(name) > 40: continue
        x, y = px(16, lon, lat)
        i, j = int(x // 256), int(y // 256)
        nearby = [p for u in range(i-1, i+2) for v in range(j-1, j+2) for p in occupied[u, v]]
        radius = min(145, 5 + len(name) * 3.6)
        for z in range(level, 21):
            scale = 2 ** (z - 16)
            if all(math.hypot(x-u, y-v)*scale > (360 if text == name else radius+r)
                   for u, v, text, r in nearby):
                break
        else: continue
        occupied[i, j].append((x, y, name, radius))
        # Include labels from neighbours even if their anchor is outside the cell.
        pad = 160 / scale
        for u in range(int((x-pad)//256), int((x+pad)//256)+1):
            for v in range(int((y-pad)//256), int((y+pad)//256)+1):
                cells[u, v].append((ink, z, angle, name, x-u*256, y-v*256))
    return cells


def build(root, extent, px, lonlat, light, dark, land, areas, lines, widths, pcn,
          roads, road_widths, roofs, cycling, labels, ways):
    anchors = place_labels(labels, ways, px)
    layers = [("land", 0, None)]
    layers += [(k, 0, areas[k]) for k in ("airport", "sand", "cemetery", "pitch", "park", "wood", "water", "building") if k in areas]
    layers += [(widths[k][0], widths[k][1][16], lines[k]) for k in widths if k in lines]
    layers += [("pcn", 7, pcn)]
    layers += [(k, w[16], roads[k]) for k, w in road_widths.items() if k in roads]
    layers += [("covered", 0, roofs), ("cycleway", 2, cycling)]
    output = Path(root) / "cyclingskibidi/vectors.pack"
    x0, x1, y0, y1 = extent
    count = (x1-x0+1)*(y1-y0+1)
    index = bytearray()

    def colour(theme, key, casing=False):
        if key == "water": key = "sea"
        if key == "building" and casing: key = "building_edge"
        c = theme[key]
        if isinstance(c[0], tuple): c = c[int(casing)]
        return bytes(c or (0, 0, 0))

    with output.with_suffix(".tmp").open("wb") as f:
        f.write(struct.pack("<4sI", b"VEC1", count) + bytes(light["sea"] + dark["sea"] + light["land"] + dark["land"]))
        f.seek(count*16, 1)
        for x in range(x0, x1+1):
            for y in range(y0, y1+1):
                start = f.tell()
                ox, oy = x*256, y*256
                west, north = lonlat(16, ox-12, oy-12)
                east, south = lonlat(16, ox+268, oy+268)
                view = box(west, south, east, north)
                bounds = view.bounds

                def path(g):
                    if g.is_empty: return
                    if hasattr(g, "geoms"):
                        for part in g.geoms: path(part)
                        return
                    if g.geom_type == "Polygon": rings = [g.exterior, *g.interiors]
                    elif g.geom_type == "LineString": rings = [g]
                    else: return
                    data = bytearray()
                    for ring in rings:
                        points = np.asarray(ring.coords)
                        u, v = px(16, points[:, 0], points[:, 1])
                        xy = np.rint(np.column_stack((u-ox, v-oy))*64).astype("<i2")
                        data.extend(struct.pack("<H", len(xy)))
                        data.extend(xy.tobytes())
                    f.write(struct.pack("<IH", len(data), len(rings)) + data)

                for key, width, source in layers:
                    if source:
                        tree, items = source
                        ids = sorted(tree.query(view))
                        if not ids: continue
                        shapes = (items[i] for i in ids)
                    else: shapes = (land,)
                    case = key == "building" or (key in roads and light[key][1] is not None)
                    f.write(bytes((round(width*2), int(case) | (2 if key == "covered" else 0))))
                    for theme in (light, dark):
                        f.write(colour(theme, key) + colour(theme, key, True))
                    for g in shapes: path(clip_by_rect(g, *bounds))
                    f.write(bytes(4))
                f.write(b"\xff")
                for ink, z, angle, name, u, v in anchors[x, y]:
                    text = name.encode()
                    f.write(struct.pack("<BbhhB", z, angle, round(u*64), round(v*64), len(text)))
                    f.write(bytes(light[ink] + dark[ink]) + text)
                index.extend(struct.pack("<IIII", x, y, start, f.tell()-start))
            if (x-x0)%10 == 0: print(x-x0, "of", x1-x0+1, "columns", flush=True)
        f.seek(20)
        f.write(index)
    output.with_suffix(".tmp").replace(output)
    print(count, "vector cells,", output.stat().st_size, "bytes")
