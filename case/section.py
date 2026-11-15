"""剖面圖（out/section.png）：說明板子怎麼被夾住固定。
執行：case/.venv/bin/python case/section.py"""
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.patches import Patch, Polygon

import magsafe_case as c

plt.rcParams["font.family"] = ["Heiti TC", "Arial Unicode MS", "sans-serif"]
# (X, Y, Z) → (Y, Z, X)：在新座標的 Z（原本的 X）切片，得到 (Y, Z) 剖面
TO_YZX = np.array([[0, 1, 0, 0], [0, 0, 1, 0], [1, 0, 0, 0]], dtype=np.float32)


def section(m, x):
    return m.transform(TO_YZX).slice(x).to_polygons()


def main():
    ko = c.keepouts()
    layers = [
        ("Front shell 前殼", c.front_shell(), "#e6e6e6"),
        ("Back cover 背蓋", c.back_cover(), "#b8c7da"),
        ("Screen + foam 螢幕＋泡棉", ko["螢幕＋泡棉"], "#4a4a4f"),
        ("Board 板子", ko["板子"], "#2456b8"),
        ("Header 排母", ko["排母"], "#151515"),
        ("Plug + wire 插頭＋線", ko["SPK 插座＋插頭"] + ko["BAT 插座＋插頭"], "#f4f4f4"),
        ("Battery 電池", ko["電池"], "#e0b83a"),
    ]
    cuts = [(c.BOARD_HOLES[1][0], "Cut through right posts, header, plugs\n剖面：右側柱子、排母、插頭"),
            (15.0, "Cut through battery and screen\n剖面：電池、螢幕")]
    fig, axes = plt.subplots(2, 1, figsize=(11, 9.5), dpi=110)
    for ax, (x, title) in zip(axes, cuts):
        for _, m, col in layers:
            for poly in section(m, x):
                ax.add_patch(Polygon(poly, closed=True, facecolor=col, edgecolor="#555",
                                     linewidth=0.5))
        ax.axhline(c.TOTAL_T, color="#c0392b", linewidth=1.5)
        ax.text(57.5, c.TOTAL_T + 0.3, "iPhone back 手機背面", color="#c0392b", fontsize=9)
        ax.text(57.5, -0.9, "Screen side 螢幕面", color="#333", fontsize=9)
        ax.set_xlim(-1, 68); ax.set_ylim(-2, c.TOTAL_T + 2.5)
        ax.set_aspect("equal"); ax.set_title(title, fontsize=11, loc="left")
        ax.set_xlabel("Y (mm)"); ax.set_ylabel("Z (mm)")
    axes[0].legend(handles=[Patch(facecolor=col, edgecolor="#555", label=n) for n, _, col in layers],
                   loc="upper center", bbox_to_anchor=(0.5, -0.25), ncol=4, fontsize=9, frameon=False)
    fig.tight_layout(); fig.subplots_adjust(hspace=0.75)
    out = Path(__file__).parent / "out" / "section.png"
    fig.savefig(out); print(out)


if __name__ == "__main__":
    main()
