"""Matches OSM edges onto DataMall lines, in SVY21 metres. Build time only.

    python3 -I scripts/datamall/match.py --check

Index(lines): a grid over the segments of many polylines [(x, y), ...].
along(index, a, b, tol): the mean distance from edge a-b to the lines, when the edge runs
along them (at least MIN_SHARE of its samples within `tol` of a segment pointing the same
way, give or take MAX_ANGLE), else None. Lower is a closer match.
"""
import math, sys
from collections import defaultdict

MIN_SHARE = 0.8
MAX_ANGLE = 25    # degrees; a path crossing a line is never "along" it
STEP = 4.0        # metres between samples on an edge

class Index:
    def __init__(self, lines, cell=25.0):
        self.cell, self.grid = cell, defaultdict(list)
        for line in lines:
            for p, q in zip(line, line[1:]):
                if p == q: continue
                seg = (p, q)
                x0, x1 = sorted((p[0], q[0])); y0, y1 = sorted((p[1], q[1]))
                for i in range(int(x0 // cell), int(x1 // cell) + 1):
                    for j in range(int(y0 // cell), int(y1 // cell) + 1):
                        self.grid[(i, j)].append(seg)

    def nearest(self, p, heading, tol):
        """Distance to the closest segment within tol that runs within MAX_ANGLE of heading (radians)."""
        best, c = None, self.cell
        for i in range(int((p[0] - tol) // c), int((p[0] + tol) // c) + 1):
            for j in range(int((p[1] - tol) // c), int((p[1] + tol) // c) + 1):
                for (ax, ay), (bx, by) in self.grid.get((i, j), ()):
                    dx, dy = bx - ax, by - ay
                    d = abs((math.degrees(math.atan2(dy, dx) - heading) + 90) % 180 - 90)   # undirected
                    if d > MAX_ANGLE: continue
                    t = max(0.0, min(1.0, ((p[0] - ax) * dx + (p[1] - ay) * dy) / (dx * dx + dy * dy)))
                    dist = math.hypot(p[0] - ax - t * dx, p[1] - ay - t * dy)
                    if dist <= tol and (best is None or dist < best): best = dist
        return best

def along(index, a, b, tol):
    length = math.hypot(b[0] - a[0], b[1] - a[1])
    if length == 0: return None
    heading = math.atan2(b[1] - a[1], b[0] - a[0])
    n = max(3, int(length / STEP) + 1)
    hits = []
    for k in range(n):
        f = k / (n - 1)
        d = index.nearest((a[0] + f * (b[0] - a[0]), a[1] + f * (b[1] - a[1])), heading, tol)
        if d is not None: hits.append(d)
    return sum(hits) / len(hits) if len(hits) >= MIN_SHARE * n else None

def check():
    cyc = Index([[(0, 0), (100, 0)]])
    foot = Index([[(0, 2), (100, 2)]])   # a footpath 2 m beside the cycling path
    assert along(cyc, (10, 0.3), (50, 0.3), 3) is not None, "on the line"
    # Side by side: both match at 3 m, the closer one must win.
    on_foot = (along(cyc, (10, 1.8), (50, 1.8), 3), along(foot, (10, 1.8), (50, 1.8), 3))
    assert on_foot[1] < on_foot[0], on_foot
    on_cyc = (along(cyc, (10, 0.4), (50, 0.4), 3), along(foot, (10, 0.4), (50, 0.4), 3))
    assert on_cyc[0] < on_cyc[1], on_cyc
    assert along(cyc, (10, 5), (50, 5), 3) is None, "5 m off is a different path"
    assert along(cyc, (50, -20), (50, 20), 3) is None, "crossing at 90° is not along"
    assert along(cyc, (90, 0), (130, 0), 3) is None, "only a quarter of it on the line"
    assert along(cyc, (50, 0), (10, 0), 3) is not None, "direction doesn't matter"
    bent = Index([[(0, 0), (30, 0), (60, 30)]])
    assert along(bent, (32, 2), (58, 28), 3) is not None, "the second leg of a polyline"
    print("match check passed")

if __name__ == "__main__" and "--check" in sys.argv: check()
