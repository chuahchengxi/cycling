"""Reads DataMall's shapefiles (points, lines, polygons + .dbf attributes), stdlib only.

    python3 -I scripts/datamall/shp.py --check   # fixture, no data
    python3 -I scripts/datamall/shp.py --real    # pulled layers vs bikeparking.json (catches a bad SVY21)

load(layer, fields) -> [(geometry, attrs)] with geometry in (lat, lon):
    point: (lat, lon); line: [part, ...]; polygon: [ring, ...]; each part/ring a list of (lat, lon).
"""
import glob, json, math, os, struct, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from svy21 import to_wgs84

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../datamall")

def _dbf(path):
    b = open(path, "rb").read()
    n, hlen, rlen = struct.unpack("<IHH", b[4:12])
    fields, off = [], 32
    while b[off] != 0x0D:
        fields.append((b[off:off + 11].split(b"\0")[0].decode("latin1"), b[off + 16])); off += 32
    rows = []
    for i in range(n):
        r, p, row = b[hlen + i * rlen + 1: hlen + (i + 1) * rlen], 0, {}
        for name, ln in fields:
            row[name] = r[p:p + ln].decode("utf-8", "replace").strip(); p += ln
        rows.append(row)
    return rows

def read(path):
    """[(geometry in SVY21 (x=easting, y=northing), attrs)], skipping null shapes."""
    b, rows, out, off = open(path, "rb").read(), _dbf(path[:-4] + ".dbf"), [], 100
    i = 0
    while off < len(b):
        _, words = struct.unpack(">ii", b[off:off + 8]); c = off + 8; off = c + words * 2
        typ = struct.unpack("<i", b[c:c + 4])[0]; attrs = rows[i]; i += 1
        if typ == 0: continue
        if typ in (1, 11, 21):
            out.append((struct.unpack("<2d", b[c + 4:c + 20]), attrs)); continue
        assert typ in (3, 5, 13, 15, 23, 25), "shape type %d in %s" % (typ, path)
        nparts, npts = struct.unpack("<2i", b[c + 36:c + 44])
        starts = list(struct.unpack("<%di" % nparts, b[c + 44:c + 44 + 4 * nparts])) + [npts]
        pts = struct.unpack("<%dd" % (2 * npts), b[c + 44 + 4 * nparts: c + 44 + 4 * nparts + 16 * npts])
        xy = list(zip(pts[0::2], pts[1::2]))
        out.append(([xy[starts[k]:starts[k + 1]] for k in range(nparts)], attrs))
    assert i == len(rows), "%s: %d shapes, %d rows" % (path, i, len(rows))
    return out

def _ll(geom):
    if isinstance(geom[0], float): return to_wgs84(geom[1], geom[0])
    return [[to_wgs84(y, x) for x, y in part] for part in geom]

def path(layer, root=ROOT):
    shps = glob.glob(os.path.join(root, layer, "**", "*.shp"), recursive=True)
    assert len(shps) == 1, "%s: expected one .shp, found %s (run scripts/datamall/pull.py)" % (layer, shps)
    return shps[0]

def fetched(layer, root=ROOT):
    return open(os.path.join(root, layer, "fetched.txt")).read().strip()

def load(layer, fields=(), root=ROOT):
    """Layer in lat/lon. Fails with the layer's name if a field it needs is gone (a quarterly refresh)."""
    recs = read(path(layer, root))
    have = set(recs[0][1]) if recs else set()
    missing = [f for f in fields if f not in have]
    assert not missing, "%s lost fields %s (has %s)" % (layer, missing, sorted(have))
    return [(_ll(g), a) for g, a in recs]

def _write(base, typ, shapes, rows):
    """Test fixture writer: rows are dicts of text fields (20 chars each), the same keys in each."""
    recs = b""
    for k, s in enumerate(shapes):
        if typ == 1: body = struct.pack("<i2d", 1, *s)
        else:
            pts = [p for part in s for p in part]
            starts, acc = [], 0
            for part in s: starts.append(acc); acc += len(part)
            body = struct.pack("<i4d2i", typ, 0, 0, 0, 0, len(s), len(pts)) + struct.pack("<%di" % len(s), *starts) + b"".join(struct.pack("<2d", *p) for p in pts)
        recs += struct.pack(">ii", k + 1, len(body) // 2) + body
    hdr = struct.pack(">i20xi", 9994, (100 + len(recs)) // 2) + struct.pack("<ii32x32x", 1000, typ)
    open(base + ".shp", "wb").write(hdr + recs)
    names = list(rows[0])
    fdesc = b"".join(f.encode().ljust(11, b"\0") + b"C" + b"\0" * 4 + bytes([20]) + b"\0" * 15 for f in names)
    dbf = struct.pack("<4xIHH20x", len(rows), 32 + 32 * len(names) + 1, 1 + 20 * len(names)) + fdesc + b"\x0D"
    dbf += b"".join(b" " + b"".join(r[f].encode()[:20].ljust(20) for f in names) for r in rows) + b"\x1A"
    open(base + ".dbf", "wb").write(dbf)

def check():
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(os.path.join(d, "Lines", "sub"))
        _write(os.path.join(d, "Lines", "sub", "x"), 3, [[[(28001.642, 38744.572), (28101.642, 38744.572)]], [[(1, 2), (3, 4)], [(5, 6), (7, 8), (9, 10)]]], [{"KIND": "a"}, {"KIND": "bb"}])
        recs = read(path("Lines", d))
        assert [a["KIND"] for _, a in recs] == ["a", "bb"]
        assert recs[1][0] == [[(1, 2), (3, 4)], [(5, 6), (7, 8), (9, 10)]]
        (line, attrs), = load("Lines", ["KIND"], d)[:1]
        lat, lon = line[0][0]
        assert abs(lat - (1 + 22 / 60)) < 1e-7 and abs(lon - (103 + 50 / 60)) < 1e-7
        try: load("Lines", ["GONE"], d); raise SystemExit("missing field not caught")
        except AssertionError as e: assert "GONE" in str(e)
        os.makedirs(os.path.join(d, "Pts"))
        _write(os.path.join(d, "Pts", "p"), 1, [(28001.642, 38744.572)], [{"NAME": "here"}])
        assert load("Pts", ["NAME"], d)[0][1]["NAME"] == "here"
    print("shp check passed")

def real():
    """LTA's own WGS84 bike parking sits by LTA's SVY21 MRT exits: a bad conversion is off by far more."""
    park = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../cyclingskibidi/bikeparking.json")))["spots"]
    hv = [s for s in park if s["name"].upper().startswith("HILLVIEW MRT")]
    exits = [g for g, a in load("TrainStationExit", ["stn_name", "exit_code"]) if a["stn_name"].startswith("HILLVIEW")]
    assert hv and exits
    def m(a, b): return math.hypot((a[0] - b[0]) * 111320, (a[1] - b[1]) * 111320 * math.cos(math.radians(a[0])))
    worst = max(min(m(e, (s["lat"], s["lon"])) for s in hv) for e in exits)
    assert worst < 150, "Hillview exits %d m from the nearest Hillview parking: check svy21.py" % worst
    print("real check passed: every Hillview MRT exit within %d m of Hillview MRT bike parking" % worst)

if __name__ == "__main__":
    if "--check" in sys.argv: check()
    if "--real" in sys.argv: real()
