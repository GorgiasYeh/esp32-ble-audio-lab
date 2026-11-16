"""產生外殼預覽圖（out/preview.png）。執行：case/.venv/bin/python case/preview.py"""
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from mpl_toolkits.mplot3d.art3d import Poly3DCollection

import magsafe_case as c


def tris(m):
    mesh = m.to_mesh()
    v = np.asarray(mesh.vert_properties)[:, :3]
    return v[np.asarray(mesh.tri_verts)]


def draw(ax, parts, elev, azim, title):
    light = np.array([0.3, -0.5, 0.8]); light /= np.linalg.norm(light)
    for m, color in parts:
        t = tris(m)
        n = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
        n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-9)
        shade = 0.45 + 0.55 * np.abs(n @ light)
        col = np.clip(np.outer(shade, color), 0, 1)
        ax.add_collection3d(Poly3DCollection(t, facecolors=col, edgecolors="none"))
    ax.set_xlim(0, 57); ax.set_ylim(0, 57); ax.set_zlim(-20, 37)
    ax.set_box_aspect((1, 1, 1)); ax.view_init(elev, azim); ax.set_axis_off()
    ax.set_title(title, fontsize=10)


def main():
    front, back = c.front_shell(), c.back_cover()
    ko = c.keepouts()
    inside = [(ko[k], col) for k, col in (
        ("板子", (0.2, 0.4, 0.8)), ("排母", (0.15, 0.15, 0.15)),
        ("電池", (0.85, 0.75, 0.3)), ("喇叭", (0.6, 0.6, 0.65)))]
    white, grey = (0.95, 0.95, 0.95), (0.8, 0.85, 0.9)
    plt.rcParams["font.family"] = ["Heiti TC", "PingFang TC", "Arial Unicode MS", "sans-serif"]
    fig = plt.figure(figsize=(12, 8), dpi=110)
    views = [
        ([(front, white)], -60, -60, "Front shell, screen side / 前殼正面"),
        ([(front, white)] + inside, 60, -60, "Front shell + parts / 前殼＋零件"),
        ([(back, grey)], 60, -60, "Back cover, phone side / 背蓋貼手機面"),
        ([(back, grey)], -60, -60, "Back cover, inside / 背蓋內側"),
        ([(front, white), (back, grey)], 20, -150, "Assembled, left side (SD, buttons) / 組裝左側"),
        ([(front, white), (back, grey)], 20, -30, "Assembled, bottom (USB-C, mic) / 組裝下側"),
    ]
    for i, (parts, e, a, t) in enumerate(views):
        draw(fig.add_subplot(2, 3, i + 1, projection="3d"), parts, e, a, t)
    fig.tight_layout()
    out = Path(__file__).parent / "out" / "preview.png"
    fig.savefig(out); print(out)


if __name__ == "__main__":
    main()
