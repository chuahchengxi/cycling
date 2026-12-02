"""Pulls LTA DataMall bicycle parking (v3) into cyclingskibidi/bikeparking.json.

    python3 -I scripts/parking/lta.py --check      # self-checks, no network, no key
    read -s LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY && python3 -I scripts/parking/lta.py

The key only ever comes from $LTA_ACCOUNT_KEY. It is never printed, logged or written.
Contains information from Bicycle Parking from LTA DataMall (Singapore Open Data Licence v1.0).
"""
import datetime, json, math, os, signal, sys, time, urllib.error, urllib.request

URL = "https://datamall2.mytransport.sg/ltaodataservice/v3/BicycleParking"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../cyclingskibidi/bikeparking.json")
BOX = (1.15, 1.48, 103.59, 104.10)  # lat0, lat1, lon0, lon1
DIST_KM = 1.5
PAGE = 500
MIN_SPOTS = 1000  # a pull below this is broken (bad key, outage): don't overwrite the bundle
KM_PER_DEG = 111.32
CALL_DEADLINE = 45  # seconds for one whole HTTP call, retries aside
MAX_SKIP = 20 * 500  # never page past 10k records at one point
MIN_DIST_KM = 0.2
PAUSE = 0.6  # seconds between calls; DataMall throttles fast callers
CACHE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".cache")  # responses only, never the key

def grid(box=BOX, dist_km=DIST_KM):
    """Query centres. Spacing < √2·Dist, so every point in a cell is within Dist of a corner centre."""
    lat0, lat1, lon0, lon1 = box
    step = 0.95 * math.sqrt(2) * dist_km
    dlat = step / KM_PER_DEG
    dlon = step / (KM_PER_DEG * math.cos(math.radians((lat0 + lat1) / 2)))
    lats = [lat0 + i * dlat for i in range(int((lat1 - lat0) / dlat) + 2)]
    lons = [lon0 + j * dlon for j in range(int((lon1 - lon0) / dlon) + 2)]
    return [(round(a, 5), round(o, 5)) for a in lats for o in lons]

def parse(payload):
    spots = []
    for r in payload.get("value", []):
        lat, lon = float(r["Latitude"]), float(r["Longitude"])
        if not (BOX[0] <= lat <= BOX[1] and BOX[2] <= lon <= BOX[3]): continue
        s = {"name": (r.get("Description") or "Bicycle parking").strip(), "lat": round(lat, 6), "lon": round(lon, 6)}
        if str(r.get("RackCount", "")).strip().isdigit(): s["racks"] = int(r["RackCount"])
        if r.get("ShelterIndicator") in ("Y", "N"): s["sheltered"] = r["ShelterIndicator"] == "Y"
        spots.append(s)
    return spots

def metres(a, b):
    dy = (a["lat"] - b["lat"]) * KM_PER_DEG * 1000
    dx = (a["lon"] - b["lon"]) * KM_PER_DEG * 1000 * math.cos(math.radians(a["lat"]))
    return math.hypot(dx, dy)

def dedupe(spots, within_m=5):
    """Overlapping query circles return the same racks many times. Keeps the one with most racks."""
    spots = sorted(spots, key=lambda s: (-s.get("racks", 0), s["lat"], s["lon"]))
    kept = []
    # ponytail: O(n·k) scan of kept spots sorted by lat; fine for ~10k spots, use a grid hash if it grows
    by_lat = []
    for s in spots:
        dlat = within_m / (KM_PER_DEG * 1000)
        if not any(metres(s, k) < within_m for k in by_lat if abs(k["lat"] - s["lat"]) <= dlat):
            kept.append(s); by_lat.append(s)
    return sorted(kept, key=lambda s: (s["lat"], s["lon"]))

class Deadline(Exception): pass
def _alarm(*_): raise Deadline("no reply in %ds" % CALL_DEADLINE)

def get(lat, lon, dist, skip, key):
    q = "?Lat=%s&Long=%s&Dist=%s" % (lat, lon, round(dist, 3)) + ("&$skip=%d" % skip if skip else "")
    req = urllib.request.Request(URL + q, headers={"AccountKey": key, "accept": "application/json"})
    for attempt in range(4):
        # urlopen's timeout is per socket read, so a slow-drip reply or a DNS stall can hang forever.
        # SIGALRM puts a hard cap on the whole call.
        signal.signal(signal.SIGALRM, _alarm); signal.alarm(CALL_DEADLINE)
        try:
            with urllib.request.urlopen(req, timeout=15) as r: return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (401, 403): sys.exit("DataMall refused the key (HTTP %d). Check it's the AccountKey from the email." % e.code)
            if e.code < 500 and e.code != 429: sys.exit("HTTP %d at %s,%s skip %d" % (e.code, lat, lon, skip))
            err = "HTTP %d" % e.code
        except (urllib.error.URLError, TimeoutError, ConnectionError, ValueError, Deadline) as e:
            err = type(e).__name__ + ": " + str(getattr(e, "reason", e))
        finally:
            signal.alarm(0)
        print("\n  retry %d at %s,%s (%s)" % (attempt + 1, lat, lon, err), flush=True)
        time.sleep(5 * 2 ** attempt)
    sys.exit("\ngave up at %s,%s skip %d (%s). Progress is saved: wait a few minutes and re-run the same command to resume." % (lat, lon, skip, err))

def fetch(lat, lon, dist, key, get=None):
    """All records within `dist` km. Pages with $skip; if DataMall ignores $skip (the same
    page comes back), splits the circle into 4 smaller ones instead of looping forever."""
    get = get or globals()["get"]
    first = get(lat, lon, dist, 0, key).get("value", []); vals = list(first); skip = 0; page = first
    time.sleep(PAUSE)
    while len(page) >= PAGE and skip < MAX_SKIP:
        skip += PAGE
        page = get(lat, lon, dist, skip, key).get("value", []); time.sleep(PAUSE)
        if page[:1] == first[:1]: break  # $skip ignored: same page again
        vals += page
    else:
        if len(page) < PAGE: return parse({"value": vals})
    if dist <= MIN_DIST_KM:
        print("\n  warning: >%d records within %.2f km of %s,%s; some may be missing" % (len(vals), dist, lat, lon), flush=True)
        return parse({"value": vals})
    # A circle of radius d fits in a 2d square; its 4 quarter squares (side d) are each
    # covered by a circle of radius d/sqrt2 at their centre.
    o, d2 = dist / 2, dist * 0.75
    dlat = o / KM_PER_DEG; dlon = o / (KM_PER_DEG * math.cos(math.radians(lat)))
    return [s for a in (-1, 1) for b in (-1, 1) for s in fetch(lat + a * dlat, lon + b * dlon, d2, key, get)]

def pull(key):
    """Each finished centre is appended to today's cache, so a stopped run resumes where it left off."""
    os.makedirs(CACHE_DIR, exist_ok=True)
    cache = os.path.join(CACHE_DIR, datetime.date.today().isoformat() + ".jsonl")
    done = {}
    if os.path.exists(cache):
        for line in open(cache):
            try: r = json.loads(line); done[tuple(r["c"])] = r["spots"]
            except (ValueError, KeyError): pass  # a half-written last line from a killed run
    raw, centres = [], grid()
    if done: print("resuming: %d/%d centres already fetched today" % (len(done), len(centres)))
    with open(cache, "a") as f:
        for i, c in enumerate(centres):
            if c not in done:
                spots = fetch(c[0], c[1], DIST_KM, key)
                f.write(json.dumps({"c": list(c), "spots": spots}) + "\n"); f.flush()
                done[c] = spots
            raw += done[c]
            print("\r  %d/%d centres, %d raw records " % (i + 1, len(centres), len(raw)), end="", flush=True)
    print()
    return raw

def check():
    sample = {"value": [
        {"Description": "Cashew MRT A", "Latitude": 1.369, "Longitude": 103.7645, "RackType": "Racks", "RackCount": 62, "ShelterIndicator": "N", "SharedBicycleParking": "Yes", "Type": "RACK"},
        {"Description": "Hillview MRT A1", "Latitude": 1.36305, "Longitude": 103.7672, "RackType": "Racks", "RackCount": 40, "ShelterIndicator": "Y"},
        {"Description": "Bus Stop 43267", "Latitude": 1.35, "Longitude": 103.75, "RackType": "Yellow Box", "RackCount": "", "ShelterIndicator": "N"},
        {"Description": "Blk 1", "Latitude": 1.3, "Longitude": 103.8, "RackCount": 10},
        {"Description": "Far away", "Latitude": 3.0, "Longitude": 101.0, "RackCount": 5},
    ]}
    spots = parse(sample)
    assert len(spots) == 4, spots
    cashew = next(s for s in spots if s["name"] == "Cashew MRT A")
    assert cashew["racks"] == 62 and cashew["sheltered"] is False
    assert "racks" not in next(s for s in spots if s["name"] == "Bus Stop 43267")
    assert "sheltered" not in next(s for s in spots if s["name"] == "Blk 1")
    a = {"name": "x", "lat": 1.3, "lon": 103.8, "racks": 5}
    b = {"name": "y", "lat": 1.30003, "lon": 103.8, "racks": 9}   # ~3.3 m north
    c = {"name": "z", "lat": 1.3001, "lon": 103.8}                # ~11 m north
    d = dedupe([a, b, c])
    assert [s["name"] for s in d] == ["y", "z"], d
    assert len(dedupe(spots + spots)) == 4
    # Paging works: 1200 records at one point come back over 3 pages.
    lta_pause, globals()["PAUSE"] = PAUSE, 0
    recs = [{"Description": "r%d" % i, "Latitude": 1.3 + (i // 40) * 18e-5, "Longitude": 103.8 + (i % 40) * 18e-5} for i in range(1200)]  # 40x30 grid, 20 m apart
    assert len(fetch(1.3, 103.8, 1.5, "k", lambda la, lo, d, sk, k: {"value": recs[sk:sk + PAGE]})) == 1200
    # $skip ignored (always the first 500 within d): splits into smaller circles and terminates.
    calls = []
    def deaf(la, lo, d, sk, k):
        calls.append(d); near = [r for r in recs if metres({"lat": r["Latitude"], "lon": r["Longitude"]}, {"lat": la, "lon": lo}) <= d * 1000]
        return {"value": near[:PAGE]}
    got = dedupe(parse({"value": [dict(Description=s["name"], Latitude=s["lat"], Longitude=s["lon"]) for s in fetch(1.3, 103.8, 1.5, "k", deaf)]}))
    assert len(got) == 1200 and len(calls) < 200, (len(got), len(calls))
    globals()["PAUSE"] = lta_pause
    # Coverage: every point in the box is within Dist of some centre.
    cs = grid()
    for i in range(41):
        for j in range(41):
            p = {"lat": BOX[0] + (BOX[1] - BOX[0]) * i / 40, "lon": BOX[2] + (BOX[3] - BOX[2]) * j / 40}
            assert min(metres(p, {"lat": la, "lon": lo}) for la, lo in cs) <= DIST_KM * 1000, p
    print("lta checks passed (%d query centres)" % len(cs))

if __name__ == "__main__":
    if "--check" in sys.argv: check(); sys.exit()
    key = os.environ.get("LTA_ACCOUNT_KEY", "").strip()
    if not key: sys.exit("Set LTA_ACCOUNT_KEY first:  read -s LTA_ACCOUNT_KEY && export LTA_ACCOUNT_KEY")
    raw = pull(key)
    spots = dedupe(raw)
    print("%d raw records -> %d spots" % (len(raw), len(spots)))
    if len(spots) < MIN_SPOTS: sys.exit("only %d spots, expected thousands; not writing %s" % (len(spots), OUT))
    out = {"source": "lta", "fetched": datetime.date.today().isoformat(), "spots": spots}
    with open(OUT, "w") as f: json.dump(out, f, indent=0, ensure_ascii=False)
    print("wrote %s" % os.path.normpath(OUT))
