"""MRT and LRT station exits from DataMall's TrainStationExit layer -> cyclingskibidi/stationexits.json.

    python3 -I scripts/datamall/exits.py           # needs datamall/ (pull.py)
    python3 -I scripts/datamall/exits.py --check

Output: {"fetched": "YYYY-MM-DD", "exits": [{"name": "Hillview MRT Exit A", "station": "Hillview MRT",
"lat", "lon"}]}, sorted, one entry per station and exit code.
"""
import json, os, re, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import shp

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../cyclingskibidi/stationexits.json")
KEEP_UPPER = {"MRT", "LRT", "NS", "EW", "CC", "DT", "NE", "TE"}

def station(stn):
    """'HILLVIEW MRT STATION' -> 'Hillview MRT'; acronyms stay upper case."""
    words = re.sub(r"\s+STATION$", "", stn.strip().upper()).split()
    return " ".join(w if w in KEEP_UPPER else w.capitalize() for w in words)

def build(records):
    seen, out = set(), []
    for (lat, lon), a in records:
        st, code = station(a["stn_name"]), a["exit_code"].strip()
        code = "Exit " + code[5:].strip().upper() if code.lower().startswith("exit ") else code
        if (st, code) in seen: continue
        seen.add((st, code))
        out.append({"name": "%s %s" % (st, code), "station": st, "lat": round(lat, 6), "lon": round(lon, 6)})
    return sorted(out, key=lambda e: (e["station"], e["name"]))

def check():
    assert station("HILLVIEW MRT STATION") == "Hillview MRT"
    assert station("BUANGKOK  LRT STATION ") == "Buangkok LRT"
    rec = lambda s, c: ((1.36, 103.76), {"stn_name": s, "exit_code": c})
    got = build([rec("HILLVIEW MRT STATION", "Exit A"), rec("HILLVIEW MRT STATION", "exit a"), rec("BEDOK MRT STATION", "Exit 1")])
    assert [e["name"] for e in got] == ["Bedok MRT Exit 1", "Hillview MRT Exit A"], got
    print("exits check passed")

if __name__ == "__main__":
    if "--check" in sys.argv: check()
    else:
        exits = build(shp.load("TrainStationExit", ["stn_name", "exit_code"]))
        assert len(exits) > 500, len(exits)
        with open(OUT, "w") as f:
            json.dump({"fetched": shp.fetched("TrainStationExit"), "exits": exits}, f, sort_keys=True, separators=(",", ":"))
            f.write("\n")
        print("%d exits at %d stations, %d bytes" % (len(exits), len({e["station"] for e in exits}), os.path.getsize(OUT)))
