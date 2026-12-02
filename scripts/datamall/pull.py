"""Pulls the DataMall map layers this app uses into datamall/<LayerID>/ (gitignored). Build time only.

    python3 -I scripts/datamall/pull.py [LayerID ...]          # all of LAYERS by default
    python3 -I scripts/datamall/pull.py --check                # no network

By default the zips come from DataMall's static-data page: public, no key. Their names carry
a date (CyclingPath_Oct2026.zip), so they're found by layer ID on the page each run. With
LTA_ACCOUNT_KEY set (read -s in your own terminal), the GeospatialWholeIsland API is used
instead; the key is never printed or written. Refreshed quarterly by LTA.
"""
import datetime, io, json, os, re, shutil, sys, urllib.request, zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from shp import ROOT

LAYERS = ["CyclingPath", "Footpath", "CoveredLinkWay", "TrafficLight", "RoadCrossing",
          "PedestrainOverheadbridge_UnderPass", "SchoolZone", "SilverZone", "TrainStationExit", "RoadSectionLine"]
SITE = "https://datamall.lta.gov.sg"
PAGE = SITE + "/content/datamall/en/static-data.html"
API = "https://datamall2.mytransport.sg/ltaodataservice/GeospatialWholeIsland?ID="
UA = {"User-Agent": "build-script"}

def fetch(url, headers=UA):
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=120) as r: return r.read()

def static_link(layer, html):
    """The page's zip for `layer`: <ID>_<Mon><Year>.zip or <ID>.zip, newest name if several."""
    names = re.findall(r'(/content/dam/datamall/datasets/Geospatial/%s(?:_[A-Za-z]+\d*)?\.zip)"' % re.escape(layer), html)
    return SITE + sorted(set(names))[-1] if names else None

def api_link(layer, key):
    body = json.loads(fetch(API + layer, {**UA, "AccountKey": key, "accept": "application/json"}))
    rows = body.get("value") if isinstance(body.get("value"), list) else [body]
    link = next((r.get("Link") for r in rows if r.get("Link")), None)
    if not link: sys.exit("%s: DataMall returned no Link" % layer)
    return link

def unpack(layer, data, root=ROOT):
    dest = os.path.join(root, layer)
    shutil.rmtree(dest, ignore_errors=True); os.makedirs(dest)
    with zipfile.ZipFile(io.BytesIO(data)) as z:   # extractall drops ".." and absolute paths
        z.extractall(dest)
    open(os.path.join(dest, "fetched.txt"), "w").write(datetime.date.today().isoformat() + "\n")

def check():
    html = '<a href="/content/dam/datamall/datasets/Geospatial/CyclingPath_Oct2026.zip">x</a>' \
           '<a href="/content/dam/datamall/datasets/Geospatial/TrainStationExit.zip">' \
           '<a href="/content/dam/datamall/datasets/Geospatial/TrainStation_Sep2026.zip">'
    assert static_link("CyclingPath", html).endswith("/CyclingPath_Oct2026.zip")
    assert static_link("TrainStation", html).endswith("/TrainStation_Sep2026.zip"), "must not take TrainStationExit"
    assert static_link("TrainStationExit", html).endswith("/TrainStationExit.zip")
    assert static_link("Footpath", html) is None
    print("pull check passed")

def main(layers):
    key = os.environ.get("LTA_ACCOUNT_KEY", "").strip()
    html = None if key else fetch(PAGE).decode("utf-8", "replace")
    for layer in layers:
        try:
            link = api_link(layer, key) if key else static_link(layer, html)
        except urllib.error.HTTPError as e:
            sys.exit("%s: HTTP %d%s" % (layer, e.code, " (check the key)" if e.code in (401, 403) else ""))
        if not link: sys.exit("%s: not on the static-data page; set LTA_ACCOUNT_KEY to use the API" % layer)
        data = fetch(link)   # an S3 or DataMall link: never send the key here
        unpack(layer, data)
        print("%-36s %6.1f MB  %s" % (layer, len(data) / 1e6, "API" if key else link.rsplit("/", 1)[1]))

if __name__ == "__main__":
    if "--check" in sys.argv: check()
    else: main([a for a in sys.argv[1:]] or LAYERS)
