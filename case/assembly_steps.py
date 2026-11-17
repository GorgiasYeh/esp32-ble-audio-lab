"""組裝步驟圖（out/assembly_steps.png、out/exploded.png）。
執行：case/.venv/bin/python case/assembly_steps.py
零件形狀是簡化方塊，只表示位置與順序。"""
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from mpl_toolkits.mplot3d.art3d import Poly3DCollection

import magsafe_case as c
from magsafe_case import Manifold, box, bxy, cbox, cyl

OUT = Path(__file__).parent / "out"
plt.rcParams["font.family"] = ["Heiti TC", "PingFang TC", "Arial Unicode MS", "sans-serif"]

WHITE, GREY = (0.93, 0.93, 0.93), (0.78, 0.83, 0.9)
COL = {
    "ring": (0.25, 0.45, 0.85), "speaker": (0.7, 0.7, 0.75), "screen": (0.3, 0.3, 0.32),
    "board": (0.15, 0.35, 0.75), "header": (0.1, 0.1, 0.1), "sheet": (0.15, 0.45, 0.35),
    "battery": (0.9, 0.75, 0.25), "plug": (1.0, 1.0, 1.0), "screw": (0.55, 0.55, 0.55), "caps": (0.95, 0.5, 0.1),
}


def parts():
    ko = c.keepouts()
    cx, cy = c.CENTER
    # 磁吸環貼片：有凹槽就貼進凹槽（齊平），平背面就貼在上面（凸出 RING_T）
    rz = c.TOTAL_T - c.RING_T if c.RING_GROOVE else c.TOTAL_T
    ring = cyl(cx, cy, rz, rz + c.RING_T, c.RING_OD) - \
        cyl(cx, cy, rz - 0.1, rz + c.RING_T + 0.1, c.RING_ID)
    z_sheet = c.BOARD_BACK_Z + 2.0
    sheet = box(*bxy(0.5, 43.0), z_sheet, *bxy(25.5, 5.0), z_sheet + 0.3)
    plugs = box(*bxy(29.0, 41.9), c.BOARD_BACK_Z, *bxy(c.BOARD_W, 34.4), c.FRONT_T + 9.5) + \
        box(*bxy(29.0, 14.6), c.BOARD_BACK_Z, *bxy(c.BOARD_W, 9.1), c.FRONT_T + 9.5)
    screws = None
    for (x, y) in c.SCREWS:
        s = cyl(x, y, c.FRONT_T + 3, c.TOTAL_T, 2.0) + cyl(x, y, c.TOTAL_T - 0.9, c.TOTAL_T, 3.8)
        screws = s if screws is None else screws + s
    return {
        "front": (c.front_shell(), WHITE), "back": (c.back_cover(), GREY),
        "ring": (ring, COL["ring"]), "speaker": (ko["喇叭"], COL["speaker"]),
        "screen": (ko["螢幕＋泡棉"], COL["screen"]),
        "board": (ko["板子"] + ko["USB-C 座"], COL["board"]),
        "header": (ko["排母"], COL["header"]), "sheet": (sheet, COL["sheet"]),
        "battery": (ko["電池"], COL["battery"]), "plugs": (plugs, COL["plug"]),
        "screws": (screws, COL["screw"]),
        "caps": (c.button_cap("PWR") + c.button_cap("BOOT"), COL["caps"]),
    }


def draw(ax, items, elev, azim, title, zlim=(-20, 37)):
    """所有零件的三角形放進同一個集合，matplotlib 才會跨零件排序遠近。"""
    light = np.array([0.3, -0.5, 0.8]); light /= np.linalg.norm(light)
    all_t, all_c = [], []
    for m, color, alpha in items:
        mesh = m.to_mesh()
        v = np.asarray(mesh.vert_properties)[:, :3]
        t = v[np.asarray(mesh.tri_verts)]
        n = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
        n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-9)
        shade = 0.45 + 0.55 * np.abs(n @ light)
        rgb = np.clip(np.outer(shade, color), 0, 1)
        all_t.append(t)
        all_c.append(np.hstack([rgb, np.full((len(t), 1), alpha)]))
    ax.add_collection3d(Poly3DCollection(np.vstack(all_t), facecolors=np.vstack(all_c),
                                         edgecolors="none"))
    ax.set_xlim(0, 57); ax.set_ylim(0, 57); ax.set_zlim(*zlim)
    ax.set_box_aspect((1, 1, (zlim[1] - zlim[0]) / 57)); ax.view_init(elev, azim)
    ax.set_axis_off(); ax.set_title(title, fontsize=11, loc="left")


def steps(p):
    def it(*names, new=()):
        return [(p[n][0], p[n][1], 1.0 if (n in new or n in ("front", "back")) else 0.55)
                for n in names]

    return [
        ([(p["back"][0], GREY, 1.0), (p["ring"][0].translate((0, 0, 0.05)), COL["ring"], 1.0)], 55, -60,
         "1. Stick the MagSafe ring into the groove\n   磁吸環貼進背蓋外側的凹槽"),
        (it("front", "speaker", "caps", new=("speaker", "caps")), 55, -60,
         "2. Button caps into the side holes, speaker into its frame\n   按鍵帽從內側塞進側壁孔；喇叭放進框，振膜朝下"),
        (it("front", "speaker", "caps", "screen", "board", "header", new=("screen", "board", "header")),
         55, -60,
         "3. Board in, screen face down, USB-C to the bottom hole\n   板子放入，螢幕朝下，USB-C 對下側開孔"),
        (it("front", "speaker", "board", "header", "sheet", "battery", "plugs",
            new=("sheet", "battery", "plugs")), 55, -60,
         "4. Green sheet, battery, then plug both connectors\n   綠色墊片、電池，再插電池和喇叭插頭"),
        (it("front", "back", "screws", new=("screws",)), 55, -60,
         "5. Back cover on, 3 screws\n   蓋上背蓋，鎖 3 顆螺絲"),
        (it("front", "back"), -50, -60,
         "Done: screen side\n   完成：螢幕那面"),
    ]


def exploded(p):
    order = [("front", 0), ("caps", 0), ("speaker", 14), ("screen", 18), ("board", 24), ("header", 24),
             ("plugs", 24), ("sheet", 30), ("battery", 34), ("back", 46), ("ring", 54),
             ("screws", 60)]
    return [(p[n][0].translate((0, 0, dz)), p[n][1], 1.0) for n, dz in order]


def main():
    p = parts()
    fig = plt.figure(figsize=(13, 9), dpi=110)
    for i, (items, e, a, t) in enumerate(steps(p)):
        draw(fig.add_subplot(2, 3, i + 1, projection="3d"), items, e, a, t)
    fig.tight_layout(); fig.savefig(OUT / "assembly_steps.png")

    fig = plt.figure(figsize=(7, 9), dpi=110)
    ax = fig.add_subplot(projection="3d")
    draw(ax, exploded(p), 18, -60,
         "Exploded view (phone side on top)\n爆炸圖（上方是貼手機那面）", zlim=(-2, 80))
    from matplotlib.patches import Patch
    legend = [("MagSafe ring 磁吸環", COL["ring"]), ("Back cover 背蓋", GREY),
              ("Battery 電池", COL["battery"]), ("Green sheet 墊片", COL["sheet"]),
              ("Header 排母", COL["header"]), ("Board 板子", COL["board"]),
              ("Screen 螢幕", COL["screen"]), ("Speaker 喇叭", COL["speaker"]),
              ("Button caps 按鍵帽", COL["caps"]), ("Front shell 前殼", WHITE)]
    ax.legend(handles=[Patch(facecolor=c_, edgecolor="0.5", label=t) for t, c_ in legend],
              loc="lower left", fontsize=10, frameon=False)
    fig.tight_layout(); fig.savefig(OUT / "exploded.png")
    print(OUT / "assembly_steps.png", OUT / "exploded.png")


if __name__ == "__main__":
    main()
