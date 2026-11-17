"""可列印性檢查（FDM，0.4 噴嘴，0.2 層高），用列印方向的 STL：

（噴嘴 0.6、線寬 0.65；Arachne 最細的線 = 85% 噴嘴 ≈ 0.51）
1. 懸空面：朝下、跟水平夾角 < 45° 的面（不在平台上），依位置分群。
2. 薄壁：逐層切片，比 2 條最細的線（1.02 mm）薄的地方；比 1 條最細的線（0.51 mm）薄的會直接消失。
3. 窄縫：比 0.6 mm（約一個噴嘴寬）窄的縫或孔，容易被擠出的料黏起來。
4. 切片軟體實際產生的懸空外牆、橋接（讀 G-code 的 ;TYPE: 標記）。

用法：case/.venv/bin/python case/printability.py   （先跑 magsafe_case.py、slice.sh）
"""
import re
import struct
from collections import defaultdict
from pathlib import Path

import numpy as np
from manifold3d import Manifold, Mesh, CrossSection, JoinType

OUT = Path(__file__).parent / "out"
LAYER = 0.2
NOZZLE = 0.6
MIN_BEAD = 0.85 * NOZZLE   # 0.51：比這更細的線切片軟體印不出來
GAP = 0.6
PARTS = {"前殼": "front_shell.stl", "背蓋": "back_cover.stl", "按鍵帽": "button_caps.stl"}


def read_stl(p):
    b = p.read_bytes()
    n = struct.unpack("<I", b[80:84])[0]
    dt = np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")])
    return np.frombuffer(b[84:84 + n * 50], dtype=dt)["v"].astype(np.float64)


def to_manifold(tri):
    v, idx = np.unique(np.round(tri.reshape(-1, 3), 5), axis=0, return_inverse=True)
    return Manifold(Mesh(vert_properties=v.astype(np.float32),
                         tri_verts=idx.reshape(-1, 3).astype(np.uint32)))


def clusters(points, eps=1.5):
    """很簡單的格點分群：把相鄰（eps 內）的點歸成一群。"""
    keys = {tuple(k) for k in np.floor(points / eps).astype(int)}
    seen, groups = set(), []
    for k in keys:
        if k in seen:
            continue
        stack, g = [k], []
        seen.add(k)
        while stack:
            c = stack.pop()
            g.append(c)
            for d in np.ndindex(3, 3, 3):
                nb = (c[0] + d[0] - 1, c[1] + d[1] - 1, c[2] + d[2] - 1)
                if nb in keys and nb not in seen:
                    seen.add(nb)
                    stack.append(nb)
        groups.append(np.array(g) * eps)
    return groups


def overhangs(tri):
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    area = np.linalg.norm(n, axis=1) / 2
    n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)
    zc = tri[:, :, 2].mean(axis=1)
    sel = (n[:, 2] < -0.71) & (zc > 0.05) & (area > 1e-4)   # 比 45° 更平、朝下
    if not sel.any():
        return []
    cen = tri[sel].mean(axis=1)
    res = []
    for g in clusters(cen):
        lo, hi = g.min(axis=0), g.max(axis=0) + 1.5
        m = np.all((cen >= lo - 1e-6) & (cen <= hi + 1e-6), axis=1)
        res.append((cen[m].min(axis=0), cen[m].max(axis=0), area[sel][m].sum()))
    return sorted(res, key=lambda r: -r[2])


def thin_and_gaps(m):
    zmax = m.bounding_box()[5]
    thin1, thin2, gaps = defaultdict(float), defaultdict(float), defaultdict(float)
    z = LAYER / 2
    while z < zmax:
        cs = m.slice(z)
        a = cs.area()
        if a > 0:
            for d, store in ((MIN_BEAD / 2, thin1), (MIN_BEAD, thin2)):
                opened = cs.offset(-d, JoinType.Miter).offset(d, JoinType.Miter)
                lost = cs - opened
                for poly in lost.decompose():
                    if poly.area() > 0.02:
                        bb = poly.bounds()
                        store[(round(z, 1), tuple(np.round(bb, 1)))] += poly.area()
            closed = cs.offset(GAP / 2, JoinType.Miter).offset(-GAP / 2, JoinType.Miter)
            for poly in (closed - cs).decompose():
                if poly.area() > 0.02:
                    gaps[(round(z, 1), tuple(np.round(poly.bounds(), 1)))] += poly.area()
        z += LAYER
    return thin1, thin2, gaps


def merge_layers(d):
    """同一個 XY 位置連續很多層的，合併成一筆（z 範圍）。"""
    by_xy = defaultdict(list)
    for (z, bb), a in d.items():
        by_xy[tuple(np.round(np.array(bb) / 0.5) * 0.5)].append((z, a, bb))
    out = []
    for key, items in by_xy.items():
        zs = [i[0] for i in items]
        bb = items[0][2]
        out.append((min(zs), max(zs), bb, max(i[1] for i in items), len(items)))
    return sorted(out, key=lambda r: (-r[4], r[0]))


def gcode_origin(path):
    """整盤在平台上的左下角：第 2–4 層外牆的最小 x、y（避開第一層的 skirt），再補半條線寬。"""
    x = y = 0.0
    z = 0.0
    t = None
    xs, ys = [], []
    for ln in path.read_text().splitlines():
        if ln.startswith(";Z:"):
            z = float(ln[3:])
        elif ln.startswith(";TYPE:"):
            t = ln[6:]
        elif ln.startswith("G1") and t == "External perimeter" and 0.3 < z < 1.0:
            m = dict(re.findall(r"([XYE])([-\d.]+)", ln))
            if "E" in m:
                xs.append(float(m.get("X", x)))
                ys.append(float(m.get("Y", y)))
        if ln.startswith("G1"):
            m = dict(re.findall(r"([XY])([-\d.]+)", ln))
            x, y = float(m.get("X", x)), float(m.get("Y", y))
    return (min(xs) - 0.33, min(ys) - 0.33)


def gcode_types(path, origin):
    """回傳每種 ;TYPE: 的路徑總長，以及懸空外牆 / 橋接的位置分群（物件座標）。"""
    x = y = 0.0
    z = 0.0
    t = None
    pts = defaultdict(list)
    length = defaultdict(float)
    for ln in path.read_text().splitlines():
        if ln.startswith(";Z:"):
            z = float(ln[3:])
        elif ln.startswith(";TYPE:"):
            t = ln[6:]
        elif ln.startswith("G1"):
            m = dict(re.findall(r"([XYE])([-\d.]+)", ln))
            nx, ny = float(m.get("X", x)), float(m.get("Y", y))
            if "E" in m and float(m["E"]) > 0 and t and ("X" in m or "Y" in m):   # 只算有移動的擠出（排除回抽後的補料）
                L = np.hypot(nx - x, ny - y)
                length[t] += L
                if t in ("Overhang perimeter", "Bridge infill", "Support material"):
                    pts[t].append(((x + nx) / 2 - origin[0], (y + ny) / 2 - origin[1], z))
            x, y = nx, ny
    return length, {k: np.array(v) for k, v in pts.items()}


def main():
    for name, fn in PARTS.items():
        tri = read_stl(OUT / fn)
        m = to_manifold(tri)
        print(f"\n===== {name}（{fn}，列印方向）=====")
        print("1) 懸空面（朝下、比 45° 平）：")
        for lo, hi, a in overhangs(tri):
            if a < 0.3:
                continue
            print(f"   x {lo[0]:5.1f}–{hi[0]:5.1f}  y {lo[1]:5.1f}–{hi[1]:5.1f}  z {lo[2]:5.1f}–{hi[2]:5.1f}"
                  f"  面積 {a:6.1f} mm²")
        thin1, thin2, gaps = thin_and_gaps(m)
        for title, d in ((f"2a) 比 1 條線（{MIN_BEAD:.2f}）薄、會消失", thin1),
                         (f"2b) 比 2 條線（{2 * MIN_BEAD:.2f}）薄、會很弱", thin2),
                         (f"3) 比 {GAP} 窄的縫", gaps)):
            rows = merge_layers(d)
            print(f"{title}：{'無' if not rows else ''}")
            for z0, z1, bb, a, n in rows[:25]:
                print(f"   x {bb[0]:5.1f}–{bb[2]:5.1f}  y {bb[1]:5.1f}–{bb[3]:5.1f}  z {z0:4.1f}–{z1:4.1f}"
                      f"（{n} 層，最大 {a:.2f} mm²）")
            if len(rows) > 25:
                print(f"   …還有 {len(rows) - 25} 筆")

    g = OUT / "magsafe_case_MK3S_PETG.gcode"
    if g.exists():
        origin = gcode_origin(g)
        length, pts = gcode_types(g, origin)
        print("\n===== G-code（切片軟體實際產生）=====")
        for k in ("Overhang perimeter", "Bridge infill", "Support material"):
            print(f"{k}：總長 {length.get(k, 0):.0f} mm")
            if k in pts:
                for grp in clusters(pts[k], eps=2.0):
                    lo, hi = grp.min(axis=0), grp.max(axis=0) + 2.0
                    part = "前殼" if lo[0] < 60 else "背蓋"
                    xo = 0 if part == "前殼" else 67
                    print(f"   {part}  x {lo[0]-xo:5.1f}–{hi[0]-xo:5.1f}  y {lo[1]:5.1f}–{hi[1]:5.1f}"
                          f"  z {lo[2]:4.1f}–{hi[2]:4.1f}")


if __name__ == "__main__":
    main()
