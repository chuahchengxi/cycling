"""Report CAT1 gaps against nobike.json expressways (motorways and their links).

    .venv/bin/python -IB scripts/datamall/expressways.py
"""
import json
from pathlib import Path
import sys

from shapely import LineString, STRtree, get_parts, union_all

sys.path.insert(0, str(Path(__file__).resolve().parent))
import shp
from svy21 import from_wgs84, to_wgs84

ROOT = Path(__file__).resolve().parents[2]
DISTANCE = 15  # ponytail: maximum distance in metres to count as covered


def main():
    lines = json.loads((ROOT / "cyclingskibidi/nobike.json").read_text())["lines"]
    # Shapefile coordinates are (easting, northing), opposite the SVY21 helper.
    roads = [LineString([from_wgs84(*pt)[::-1] for pt in line["pts"]])
             for line in lines if line["kind"] == "expressway"]
    if not roads:
        raise ValueError("No expressways in nobike.json")
    buffers = STRtree([road.buffer(DISTANCE, quad_segs=64) for road in roads])

    features = []
    sections = affected = 0
    total = missing = 0.0
    for parts, attrs in shp.read(shp.path("RoadSectionLine")):
        if attrs["RD_CATG_NA"] != "CAT1":
            continue
        sections += 1
        before = len(features)
        for part in parts:
            line = LineString(part)
            total += line.length
            nearby = buffers.query(line, predicate="intersects")
            covered = union_all(buffers.geometries.take(nearby))
            for gap in get_parts(line.difference(covered)):
                if not gap.length:
                    continue
                missing += gap.length
                coords = [to_wgs84(y, x)[::-1] for x, y in gap.coords]
                features.append({
                    "type": "Feature",
                    "properties": {"RD_CD": attrs["RD_CD"], "section": sections,
                                   "length_m": gap.length},
                    "geometry": {"type": "LineString", "coordinates": coords},
                })
        if len(features) > before:
            affected += 1

    if not sections:
        raise ValueError("No CAT1 sections in RoadSectionLine")
    out = ROOT / "datamall/review/expressways.geojson"
    out.parent.mkdir(exist_ok=True)
    out.write_text(json.dumps({"type": "FeatureCollection", "features": features}) + "\n")
    print(f"{missing / 1000:.3f} of {total / 1000:.3f} km of LTA CAT1 are more than "
          f"{DISTANCE} m from the nearest OSM expressway.")
    print(f"{len(features)} possible gaps across {affected} of {sections} sections "
          f"written to {out.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
