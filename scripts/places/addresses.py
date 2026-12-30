"""Bundled street addresses for offline search.

Reads the OSM extract and writes cyclingskibidi/addresses.txt (ODbL), one street per line:

    Street name<TAB>number|postcode|lat|lon;number|postcode|lat|lon...

lat and lon are whole 1e-5 degrees (about 1 m). Build time only; the app never goes online for these.

    .venv/bin/python -I scripts/places/addresses.py sg.osm.pbf
    python3 -I scripts/places/addresses.py --check
"""
import os, re, sys
from collections import Counter, defaultdict

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../cyclingskibidi/addresses.txt")
CLEAN = re.compile(r"[\t\n\r|;]+")


def numbers(raw):
    """House numbers in one tag: "10;12" is two, "Blk 5a" is 5A. "Level 2" and "Tower" aren't house numbers."""
    out = []
    for n in re.split(r"[;,]", raw or ""):
        n = re.sub(r"^(blk|block|no\.?)\s*", "", n.strip(), flags=re.I).upper()
        if re.fullmatch(r"[A-Z]{0,2}\d[\dA-Z/ -]{0,10}", n): out.append(n)
    return out


def postcode(raw):
    m = re.fullmatch(r"(?:S(?:INGAPORE)?\s*)?\(?(\d{6})\)?", (raw or "").strip().upper())
    return m.group(1) if m else ""


SHORT = {"avenue": "ave", "street": "st", "road": "rd", "drive": "dr", "crescent": "cres", "close": "cl", "place": "pl",
         "lane": "ln", "terrace": "ter", "jalan": "jln", "lorong": "lor", "bukit": "bt", "upper": "upp"}


def same(street):
    """One key for "Ang Mo Kio Avenue 6" and "Ang Mo Kio Ave 6"."""
    return " ".join(SHORT.get(w, w) for w in re.sub(r"[.'\u2019]", "", street.lower()).split())


def group(rows):
    """{street: {number: (postcode, lat, lon)}}. A shop and its building share an address: one with a postcode wins."""
    streets, spelt = defaultdict(dict), defaultdict(Counter)
    for street, num, post, lat, lon in rows:
        # "Canberra Road #01-01", "Orchard Road, Isetan", "435 Orchard Road": just the street.
        street = re.sub(r"^\d+[A-Za-z]?\s+(?=[A-Za-z])", "", " ".join(CLEAN.sub(" ", re.split("[#,]", street or "")[0]).split()))
        if not street: continue
        name, street = street, same(street)
        for n in numbers(num):
            spelt[street][name] += 1
            old = streets[street].get(n)
            if old is None or (not old[0] and postcode(post)):
                streets[street][n] = (postcode(post), round(lat * 1e5), round(lon * 1e5))
    return {spelt[s].most_common(1)[0][0]: v for s, v in streets.items() if v}   # the usual spelling


def south_of(border, lat, lon):
    """In Singapore, not Johor: a line due north crosses the strait border an odd number of times.
    `border` is [(lat, lon), (lat, lon)] segments; the extract has no other land south of it."""
    hits = 0
    for (la1, lo1), (la2, lo2) in border:
        if (lo1 > lon) != (lo2 > lon) and la1 + (lon - lo1) / (lo2 - lo1) * (la2 - la1) > lat: hits += 1
    return hits % 2 == 1


def lines(streets):
    key = lambda n: (int(re.search(r"\d+", n).group()), n)
    for s in sorted(streets):
        yield s + "\t" + ";".join(f"{n}|{p}|{la}|{lo}" for n, (p, la, lo) in sorted(streets[s].items(), key=lambda kv: key(kv[0])))


def read(pbf):
    import osmium
    ways = set()
    for r in osmium.FileProcessor(pbf, osmium.osm.RELATION).with_filter(osmium.filter.TagFilter(("ISO3166-1", "SG"))):
        if r.tags.get("admin_level") == "2": ways |= {m.ref for m in r.members if m.type == "w"}
    border = []
    for w in osmium.FileProcessor(pbf).with_locations().with_filter(osmium.filter.EntityFilter(osmium.osm.WAY)):
        if w.id in ways:
            pts = [(n.lat, n.lon) for n in w.nodes if n.location.valid()]
            border += zip(pts, pts[1:])
    if not border: sys.exit("Singapore's boundary is missing from this extract")
    seen = osmium.FileProcessor(pbf).with_areas().with_filter(osmium.filter.KeyFilter("addr:housenumber"))
    for o in seen:
        t = o.tags
        if "addr:street" not in t: continue
        if o.is_node(): pts = [(o.location.lat, o.location.lon)]
        elif o.is_area(): pts = [(n.lat, n.lon) for r in o.outer_rings() for n in r]
        else: continue   # its area comes later
        if not pts: continue
        lat, lon = ((min(p[i] for p in pts) + max(p[i] for p in pts)) / 2 for i in (0, 1))
        if south_of(border, lat, lon): yield (t["addr:street"], t["addr:housenumber"], t.get("addr:postcode"), lat, lon)


def check():
    assert numbers("Blk 5a") == ["5A"] and numbers("10;12") == ["10", "12"] and numbers("Tower") == [] and numbers("Level 2") == [] and numbers("1\n2") == []
    assert postcode("S(560123)") == "560123" and postcode("Singapore 560123") == "560123" and postcode("81100 JB") == ""
    g = group([("A  Road", "1", None, 1.3, 103.8), ("A Road", "1", "560123", 1.3, 103.8), ("A Road", "10", None, 1.3, 103.8), ("A Road", "2", None, 1.3, 103.8)])
    assert list(lines(g)) == ["A Road\t1|560123|130000|10380000;2||130000|10380000;10||130000|10380000"]
    g = group([("B Avenue 6", "1", None, 1.3, 103.8), ("B Avenue 6", "2", None, 1.3, 103.8), ("B Ave 6", "3", None, 1.3, 103.8)])
    assert list(g) == ["B Avenue 6"] and len(g["B Avenue 6"]) == 3
    assert list(group([(s, "1", None, 1.3, 103.8) for s in ("C Road", "C Road, Shaw", "435 C Road", "C Road #01-01")])) == ["C Road"]
    border = [((1.44, 103.7), (1.46, 103.8)), ((1.46, 103.8), (1.44, 103.9))]
    assert south_of(border, 1.40, 103.75) and not south_of(border, 1.47, 103.75) and not south_of(border, 1.40, 104.2)
    print("addresses.py checks passed")


if __name__ == "__main__":
    if "--check" in sys.argv: check(); sys.exit()
    g = group(read(sys.argv[1]))
    with open(OUT, "w", encoding="utf-8") as f: f.write("\n".join(lines(g)) + "\n")
    print(f"{len(g)} streets, {sum(map(len, g.values()))} addresses, {sum(1 for v in g.values() for a in v.values() if a[0])} with a postcode, {os.path.getsize(OUT) / 1e6:.1f} MB")
