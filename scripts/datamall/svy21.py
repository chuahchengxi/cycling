"""SVY21 (Singapore's grid, which every DataMall map layer uses) <-> WGS84 lat/lon.

    python3 -I scripts/datamall/svy21.py --check

Transverse Mercator on WGS84, origin 1°22'N 103°50'E, scale 1.0, false northing
38744.572 m, false easting 28001.642 m. Redfearn's series: well under a millimetre
across Singapore.
"""
import math, sys

A, F = 6378137.0, 1 / 298.257223563
B = A * (1 - F)
E2 = 2 * F - F * F
E4, E6 = E2 * E2, E2 ** 3
LAT0, LON0 = math.radians(1 + 22 / 60), math.radians(103 + 50 / 60)
N0, E0, K = 38744.572, 28001.642, 1.0

A0 = 1 - E2 / 4 - 3 * E4 / 64 - 5 * E6 / 256
A2 = 3 / 8 * (E2 + E4 / 4 + 15 * E6 / 128)
A4 = 15 / 256 * (E4 + 3 * E6 / 4)
A6 = 35 * E6 / 3072

def _m(lat):   # meridian arc from the equator
    return A * (A0 * lat - A2 * math.sin(2 * lat) + A4 * math.sin(4 * lat) - A6 * math.sin(6 * lat))
M0 = _m(LAT0)

def _radii(lat):
    s2 = math.sin(lat) ** 2
    rho = A * (1 - E2) / (1 - E2 * s2) ** 1.5
    v = A / math.sqrt(1 - E2 * s2)
    return rho, v, v / rho

def from_wgs84(lat, lon):
    """(lat, lon) in degrees -> (northing, easting) in metres."""
    lat, w = math.radians(lat), math.radians(lon) - LON0
    _, v, psi = _radii(lat)
    s, c, t = math.sin(lat), math.cos(lat), math.tan(lat)
    t2, t4, t6 = t * t, t ** 4, t ** 6
    p2, p3, p4 = psi ** 2, psi ** 3, psi ** 4
    n = (w ** 2 / 2 * v * s * c
         + w ** 4 / 24 * v * s * c ** 3 * (4 * p2 + psi - t2)
         + w ** 6 / 720 * v * s * c ** 5 * (8 * p4 * (11 - 24 * t2) - 28 * p3 * (1 - 6 * t2) + p2 * (1 - 32 * t2) - psi * 2 * t2 + t4)
         + w ** 8 / 40320 * v * s * c ** 7 * (1385 - 3111 * t2 + 543 * t4 - t6))
    e = (1 + w ** 2 / 6 * c ** 2 * (psi - t2)
         + w ** 4 / 120 * c ** 4 * (4 * p3 * (1 - 6 * t2) + p2 * (1 + 8 * t2) - psi * 2 * t2 + t4)
         + w ** 6 / 5040 * c ** 6 * (61 - 479 * t2 + 179 * t4 - t6))
    return N0 + K * (_m(lat) - M0 + n), E0 + K * v * w * c * e

def to_wgs84(n, e):
    """(northing, easting) in metres -> (lat, lon) in degrees."""
    m = M0 + (n - N0) / K
    nn = (A - B) / (A + B)
    g = A * (1 - nn) * (1 - nn ** 2) * (1 + 9 * nn ** 2 / 4 + 225 * nn ** 4 / 64)
    sg = m / g
    lp = (sg + (3 * nn / 2 - 27 * nn ** 3 / 32) * math.sin(2 * sg) + (21 * nn ** 2 / 16 - 55 * nn ** 4 / 32) * math.sin(4 * sg)
          + 151 * nn ** 3 / 96 * math.sin(6 * sg) + 1097 * nn ** 4 / 512 * math.sin(8 * sg))
    rho, v, psi = _radii(lp)
    t = math.tan(lp); t2, t4, t6 = t * t, t ** 4, t ** 6
    p2, p3, p4 = psi ** 2, psi ** 3, psi ** 4
    de = e - E0
    x = de / (K * v)
    q = t / (K * rho)
    lat = (lp - q * de * x / 2
           + q * de * x ** 3 / 24 * (-4 * p2 + 9 * psi * (1 - t2) + 12 * t2)
           - q * de * x ** 5 / 720 * (8 * p4 * (11 - 24 * t2) - 12 * p3 * (21 - 71 * t2) + 15 * p2 * (15 - 98 * t2 + 15 * t4) + 180 * psi * (5 * t2 - 3 * t4) + 360 * t4)
           + q * de * x ** 7 / 40320 * (1385 + 3633 * t2 + 4095 * t4 + 1575 * t6))
    sec = 1 / math.cos(lp)
    lon = (LON0 + x * sec
           - x ** 3 * sec / 6 * (psi + 2 * t2)
           + x ** 5 * sec / 120 * (-4 * p3 * (1 - 6 * t2) + p2 * (9 - 68 * t2) + 72 * psi * t2 + 24 * t4)
           - x ** 7 * sec / 5040 * (61 + 662 * t2 + 1320 * t4 + 720 * t6))
    return math.degrees(lat), math.degrees(lon)

def check():
    lat, lon = to_wgs84(N0, E0)
    assert abs(lat - (1 + 22 / 60)) < 1e-7 and abs(lon - (103 + 50 / 60)) < 1e-7, (lat, lon)
    for n in (22000, 50200):
        for e in (3000, 50100):
            n2, e2 = from_wgs84(*to_wgs84(n, e))
            assert abs(n2 - n) < 0.001 and abs(e2 - e) < 0.001, (n, e, n2, e2)
    print("svy21 check passed")

if __name__ == "__main__" and "--check" in sys.argv: check()
