"""MagSafe 外殼（配置 A：電池疊在板子上、保留排母）。

決策：docs/decisions/0012-magsafe-case-layout.md
尺寸：docs/hardware/measurements.md、docs/hardware/iphone-14-pro-magsafe.md

座標（看板子背面，跟板子背面照片同方向）：
  X 往右、Y 往上，原點在外殼左下角外緣。
  Z = 0 是螢幕正面（外殼正面），Z 往手機方向增加；Z = TOTAL_T 是貼手機的背面。
  SD 卡、按鍵在左側；USB-C、麥克風在下側；排母、喇叭/電池插座在板子右側。

產出兩個零件（各自的列印方向已轉好，平面朝下）：
  out/front_shell.stl  前殼（螢幕窗朝下印）
  out/back_cover.stl   背蓋（貼手機那面朝下印，磁吸環凹槽在這面）

執行：case/.venv/bin/python case/magsafe_case.py
"""

from pathlib import Path
import struct

import numpy as np
from manifold3d import CrossSection, Manifold, set_circular_segments

set_circular_segments(64)

# ---------------------------------------------------------------------------
# 參數（mm）。「量」= 實測，「估」= 從照片或原廠圖推算，試印後要校正。
# ---------------------------------------------------------------------------
OUT_W = 57.0            # 外殼寬（X）
OUT_H = 57.0            # 外殼高（Y）
OUT_R = 3.0             # 外殼圓角。轉角對角線壁厚 = √2·WALL − (OUT_R − INNER_R)(√2−1)：
                        # 6.0 時只剩 0.05 mm（印出來轉角會破），3.0 → 1.29 mm
WALL = 1.5              # 側壁厚
INNER_R = 1.0           # 內腔圓角（太大會頂到板子角落）
FRONT_T = 1.0           # 正面壁厚（螢幕窗那面）

SCREEN_STACK = 3.8      # 估：螢幕正面 → 板子正面（含黑色泡棉）
PCB_T = 1.6             # 估：板厚（A3 未量）
HEADER_FROM_SCREEN = 14.4   # 量：螢幕正面 → 排母頂端
HEADER_RECESS = 0.3     # 排母頂端比背面內縮多少（不能碰到手機）

TOTAL_T = FRONT_T + HEADER_FROM_SCREEN + HEADER_RECESS   # 15.7

BOARD_W, BOARD_H = 34.0, 47.7   # 量：板子外形（含凸耳）
BOARD_X0 = WALL + 1.2   # 板子左緣（按鍵凸出板邊約 1.1，留 0.1）
BOARD_Y0 = WALL + 0.3   # 板子下緣（USB-C 那邊貼近下側壁）
BOARD_FRONT_Z = FRONT_T + SCREEN_STACK          # 板子正面
BOARD_BACK_Z = BOARD_FRONT_Z + PCB_T            # 板子背面

# 電池那一疊：板背零件 2.0 + 綠色墊片 0.3 + 電池 4.5 + 餘裕 0.5
BATTERY_T = 4.5         # 量：502535，400 mAh（實際厚度待確認）
BACK_COVER_Z = BOARD_BACK_Z + 2.0 + 0.3 + BATTERY_T + 0.5   # 前殼／背蓋分界
BACK_T = TOTAL_T - BACK_COVER_Z                             # 背蓋厚

FIT = 0.25              # 前殼與背蓋的配合間隙（印表機精度不確定，先放寬）
RIM_T, RIM_H = 1.0, 1.5  # 背蓋插入前殼的定位邊（厚、高）

# MagSafe 磁吸環（現成貼片）：Apple 規格外徑 54.1、內徑 46.0。
RING_OD, RING_ID = 54.1, 46.0
RING_T = 0.8            # 貼片厚度，買到後量了再改
RING_FIT = 0.2

# 螢幕窗（估：由原廠外殼圖推算，見 docs/hardware/board.md）
WINDOW = 28.0           # 原廠窗 27.8；實測可視區 27.5
WINDOW_CHAMFER = 0.6


def bxy(bx, by_down):
    """板子背面照片座標（從板子左上角量，Y 往下）→ 外殼座標。"""
    return BOARD_X0 + bx, BOARD_Y0 + BOARD_H - by_down


# 以下零件位置都是從板子背面照片量的（約 19.2 px/mm，誤差約 ±0.5 mm）。
SCREEN_C = bxy(17.0, 19.6)                 # 估：螢幕中心
HEADER = (bxy(26.2, 31.5), bxy(32.7, 14.1))   # 排母（左下、右上）
USB_C = bxy(16.85, BOARD_H)                # USB-C 中心（在板子下緣）
USB_OPEN = (13.0, 7.5)                     # USB-C 開口（寬、高），夠插線頭
SD_C = bxy(0.0, 14.1)                      # SD 卡槽中心（在板子左緣）
SD_OPEN = (13.0, 3.0)
BTN_BOOT = bxy(0.0, 26.0)
BTN_PWR = bxy(0.0, 36.5)
BTN_OVERHANG = 1.1     # 估：按鍵頭凸出板邊多少（照片）
BTN_Z = BOARD_BACK_Z + 1.0   # 按鍵中心高度
BOOT_HOLE_D = 2.0       # BOOT：圓形針孔（燒錄才用，用 SIM 卡針按，也避免口袋裡誤按）

# PWR：側壁上的彈性舌片（橫向懸臂）
# 舌片沿 Y 方向延伸：轉軸在上方（BOOT 孔下面），自由端在 PWR 按鍵上。
# 這樣彎的時候是順著側壁外牆的線彎，不是拉層與層之間的黏合（FDM 最弱的方向）。
# 估算（E≈3 GPa、按鍵處要動 0.35 mm）：根部應力約 18 MPa、按壓力約 2.6 N。
PWR_TAB_FREE = 1.75     # 自由端超出按鍵中心多少（Y，往下）
PWR_TAB_LEN = 10.25     # 舌片長（自由端 → 轉軸，Y）；轉軸約在 Y 21.5，離 BOOT 孔還有 1 mm
PWR_TAB_H = 5.0         # 舌片高（Z），以按鍵高度為中心
PWR_SLOT = 0.6          # 自由端的縫寬（0.5 剛好卡在會被擠出料黏起來的邊緣）
# 上下兩條橫縫是懸空印的（列印時舌片底面只有轉軸那端有支撐，約 10 mm 懸臂；上縫頂是 10 mm 橋接），
# PETG 會往下垂一點，縫太窄會黏住，所以放寬。
PWR_SLOT_TOP = 0.8      # 上縫
PWR_SLOT_BOTTOM = 1.0   # 下縫（舌片底面懸空，垂最多）
PWR_TAB_T = 0.8         # 舌片厚＝兩圈 0.4 外牆；側壁 1.5，外側挖淺 0.7（也防口袋裡誤按）
PWR_NUB = 0.0           # 舌片內側凸點高度。按了沒反應就加到 0.3、0.5；一直被按住就減少
MIC = bxy(26.0, 44.3)
BOARD_HOLES = [bxy(3.5, 1.8), bxy(31.1, 1.8), bxy(2.6, 45.3), bxy(31.1, 45.3)]

# 喇叭（量：15 × 10.5 × 4.6）平放在板子右邊，長方形振膜朝正面
SPK_W, SPK_H, SPK_T = 10.5, 15.0, 4.6
SPK_C = (46.25, 28.5)

# 白色 MX1.25 插座（BAT、SPK）是上插：插頭從背面插入，電線往手機方向出來再彎。
# 插座本體頂端 = 螢幕正面起 10（量）；插頭＋彎線最高點（估，待量）。
PLUG_TOP_FROM_SCREEN = 14.0
CONN_SPK = (bxy(29.6, 14.6), bxy(33.75, 9.1))
CONN_BAT = (bxy(29.6, 41.9), bxy(33.75, 34.4))
# 背蓋內側在插頭上方挖凹槽，往電線去的方向加寬（喇叭在右、電池在左）
PLUG_POCKETS = [((CONN_SPK[0][0] - 0.8, CONN_SPK[0][1] - 1.0), (40.5, CONN_SPK[1][1] + 1.0)),
                ((26.0, CONN_BAT[0][1] - 1.0), (CONN_BAT[1][0] + 1.0, CONN_BAT[1][1] + 1.0))]
POCKET_SKIN = 0.6       # 凹槽底部留下的背蓋厚度

# 背蓋鎖螺絲（M2 自攻，原廠那種）
SCREWS = [(4.5, OUT_H - 4.5), (OUT_W - 4.5, OUT_H - 4.5), (OUT_W - 4.5, 4.5)]
BOSS_D = 5.0
SCREW_PILOT = 1.6       # 前殼螺柱的導孔
SCREW_CLEAR = 2.3       # 背蓋穿孔
SCREW_HEAD = 4.0        # 沉頭直徑

CENTER = (OUT_W / 2, OUT_H / 2)   # MagSafe 環中心 = 外殼中心


# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------
def rrect(w, h, r):
    """圓角矩形截面，左下角在原點。"""
    r = min(r, w / 2 - 0.01, h / 2 - 0.01)   # 留一點，避免截面寬度變成 0
    return CrossSection.square((w - 2 * r, h - 2 * r)).translate((r, r)).offset(r)


def box(x0, y0, z0, x1, y1, z1):
    return Manifold.cube((x1 - x0, y1 - y0, z1 - z0)).translate((x0, y0, z0))


def cbox(cx, cy, cz, sx, sy, sz):
    return box(cx - sx / 2, cy - sy / 2, cz - sz / 2, cx + sx / 2, cy + sy / 2, cz + sz / 2)


def cyl(cx, cy, z0, z1, d, d_top=None):
    r_top = -1.0 if d_top is None else d_top / 2
    return Manifold.cylinder(z1 - z0, d / 2, r_top).translate((cx, cy, z0))


def _slot_generic(cs, axis, c, a0, a1):
    """把 2D 截面（以原點為中心）擠出成穿過側壁的孔。
    axis="x"：截面座標 (u,v) = (Y,Z)；axis="y"：截面座標 (u,v) = (X,Z)。"""
    m = Manifold.extrude(cs, a1 - a0)   # 點 (u, v, w), w ∈ [0, a1-a0]
    if axis == "x":
        # (u,v,w) → (X=w+a0, Y=u+c0, Z=v+c1)
        mat = [[0, 0, 1, a0], [1, 0, 0, c[0]], [0, 1, 0, c[1]]]
    else:
        # (u,v,w) → (X=u+c0, Y=w+a0, Z=v+c1)
        mat = [[1, 0, 0, c[0]], [0, 0, 1, a0], [0, 1, 0, c[1]]]
    return m.transform(np.array(mat, dtype=np.float32))


def wall_hole(axis, c, size, a0, a1, r=1.0):
    w, h = size
    cs = rrect(w, h, min(r, w / 2, h / 2)).translate((-w / 2, -h / 2))
    return _slot_generic(cs, axis, c, a0, a1)


# ---------------------------------------------------------------------------
# 前殼
# ---------------------------------------------------------------------------
def front_shell():
    h = BACK_COVER_Z
    outer = Manifold.extrude(rrect(OUT_W, OUT_H, OUT_R), h)
    cavity = Manifold.extrude(
        rrect(OUT_W - 2 * WALL, OUT_H - 2 * WALL, INNER_R), h
    ).translate((WALL, WALL, FRONT_T))
    shell = outer - cavity

    # 螢幕窗（正面外側倒角）
    sx, sy = SCREEN_C
    win = cbox(sx, sy, FRONT_T / 2, WINDOW, WINDOW, FRONT_T + 0.2)
    big = WINDOW + 2 * WINDOW_CHAMFER
    cham = Manifold.extrude(
        rrect(big, big, 0.5 + WINDOW_CHAMFER).translate((-big / 2, -big / 2)),
        WINDOW_CHAMFER, scale_top=(WINDOW / big, WINDOW / big),
    ).translate((sx, sy, -0.001))
    shell = shell - win - cham

    # 喇叭出音孔：振膜朝正面，前壁開格柵（1.0 mm 孔，間距 1.8）
    cx, cy = SPK_C
    for i in range(-2, 3):
        for j in range(-3, 4):
            shell -= cyl(cx + i * 1.8, cy + j * 1.8, -0.1, FRONT_T + 0.1, 1.0)
    # 喇叭定位框（高 3，壁 1.0＝兩條線多一點，留 0.2 間隙）
    fw = 1.0
    fx0, fy0 = cx - SPK_W / 2 - 0.2, cy - SPK_H / 2 - 0.2
    frame = box(fx0 - fw, fy0 - fw, FRONT_T, fx0 + SPK_W + 0.4 + fw, fy0 + SPK_H + 0.4 + fw, FRONT_T + 3.0)
    frame -= box(fx0, fy0, FRONT_T - 0.1, fx0 + SPK_W + 0.4, fy0 + SPK_H + 0.4, FRONT_T + 3.1)
    frame -= box(fx0 - 1, cy - 2.5, FRONT_T + 1.0, fx0 + 0.1, cy + 2.5, FRONT_T + 3.1)  # 走線缺口
    shell += frame

    # 板子定位肋：上側（避開螢幕排線缺口）、右側（避開插座）、左側（避開 SD 與按鍵）
    top = BOARD_Y0 + BOARD_H
    z0, z1 = FRONT_T, BOARD_BACK_Z
    ribs = [
        # 左上這根延伸到側壁，跟螺柱連成一塊（原本肋和螺柱之間有 0.4 mm 的楔形窄縫）
        box(BOARD_X0 + 0.0, top + 0.3, z0, BOARD_X0 + 5.0, OUT_H - WALL + 0.01, z1),
        box(BOARD_X0 + 29.0, top + 0.3, z0, BOARD_X0 + 34.0, top + 1.3, z1),
        box(BOARD_X0 + BOARD_W + 0.3, bxy(0, 31.5)[1], z0,
            BOARD_X0 + BOARD_W + 1.3, bxy(0, 16.0)[1], z1),
        box(WALL - 0.01, BOARD_Y0 + 1.0, z0, BOARD_X0 - 0.3, BOARD_Y0 + 8.0, z1),
        box(WALL - 0.01, bxy(0, 6.0)[1] , z0, BOARD_X0 - 0.3, top - 0.5, z1),
    ]
    for r in ribs:
        shell += r

    # 板子下方兩個鎖孔的正面支撐柱：螢幕只撐住板子中間，下緣要靠這兩根。
    # （上方兩個鎖孔附近有螢幕排線，不放。）
    for (x, y) in BOARD_HOLES[2:]:
        shell += cyl(x, y, FRONT_T - 0.01, BOARD_FRONT_Z - 0.05, 3.6)

    # 背蓋螺柱
    for (x, y) in SCREWS:
        shell += cyl(x, y, FRONT_T - 0.01, h, BOSS_D)
        shell -= cyl(x, y, FRONT_T + 1.0, h + 0.1, SCREW_PILOT)

    # 側壁開孔
    ux, _ = USB_C
    usb_z = BOARD_BACK_Z + 1.6
    shell -= wall_hole("y", (ux, usb_z), USB_OPEN, -0.1, WALL + 0.5, r=2.5)
    sd_z = BOARD_BACK_Z + 1.5
    shell -= wall_hole("x", (SD_C[1], sd_z), SD_OPEN, -0.1, WALL + 0.5, r=1.0)
    # SD 卡指甲槽：側壁外面挖一個淺圓弧
    shell -= wall_hole("x", (SD_C[1], sd_z), (8.0, 6.0), -0.1, 0.5, r=3.0)   # 深 0.5，側壁留 1.0
    shell -= wall_hole("x", (BTN_BOOT[1], BTN_Z), (BOOT_HOLE_D, BOOT_HOLE_D),
                       -0.1, WALL + 0.5, r=BOOT_HOLE_D / 2)
    shell = pwr_tab(shell)
    # 麥克風：下側壁開小孔對著麥克風
    shell -= wall_hole("y", (MIC[0], BOARD_BACK_Z + 1.0), (1.6, 1.6), -0.1, WALL + 0.5, r=0.8)
    return shell


def pwr_tab(shell):
    """在左側壁切出 PWR 彈性舌片：U 字形縫 + 外側淺挖 + 內側凸點。"""
    y0 = BTN_PWR[1] - PWR_TAB_FREE          # 自由端
    y1 = y0 + PWR_TAB_LEN                    # 轉軸
    z0, z1 = BTN_Z - PWR_TAB_H / 2, BTN_Z + PWR_TAB_H / 2
    s = PWR_SLOT
    ym = (y0 - s + y1) / 2
    cut = lambda y_c, z_c, w, h: wall_hole("x", (y_c, z_c), (w, h), -0.1, WALL + 0.1, r=0.2)
    sb, st = PWR_SLOT_BOTTOM, PWR_SLOT_TOP
    shell -= cut(ym, z0 - sb / 2, y1 - y0 + s, sb)        # 下面的縫
    shell -= cut(ym, z1 + st / 2, y1 - y0 + s, st)        # 上面的縫
    shell -= cut(y0 - s / 2, (z0 - sb + z1 + st) / 2, s, PWR_TAB_H + sb + st)  # 自由端的縫
    # 外側淺挖，讓舌片變薄（延伸過轉軸 0.5 mm，讓轉軸那段也是薄的；
    # 另一端延伸進自由端的縫，不然圓角會在縫邊留下印不出來的細片）
    ya = y0 - s
    shell -= wall_hole("x", ((ya + y1 + 0.5) / 2, BTN_Z), (y1 + 0.5 - ya, PWR_TAB_H),
                       -0.1, WALL - PWR_TAB_T, r=0.5)
    if PWR_NUB > 0:
        shell += wall_hole("x", (BTN_PWR[1], BTN_Z), (2.5, 2.5), WALL - 0.01, WALL + PWR_NUB, r=1.2)
    return shell


# ---------------------------------------------------------------------------
# 背蓋
# ---------------------------------------------------------------------------
def back_cover():
    z0 = BACK_COVER_Z
    plate = Manifold.extrude(rrect(OUT_W, OUT_H, OUT_R), BACK_T).translate((0, 0, z0))

    # 插進前殼的定位邊
    iw, ih = OUT_W - 2 * WALL - 2 * FIT, OUT_H - 2 * WALL - 2 * FIT
    ir = INNER_R
    rim = Manifold.extrude(rrect(iw, ih, ir), RIM_H)
    rim -= Manifold.extrude(
        rrect(iw - 2 * RIM_T, ih - 2 * RIM_T, max(ir - RIM_T, 0.5)), RIM_H + 0.2
    ).translate((RIM_T, RIM_T, -0.1))
    rim = rim.translate((WALL + FIT, WALL + FIT, z0 - RIM_H))
    for (x, y) in SCREWS:   # 讓開螺柱：圓形讓位，再把圓到轉角之間整塊切掉（不然會留下印不出來的細片）
        d = BOSS_D + 2 * FIT + 0.4
        rim -= cyl(x, y, z0 - RIM_H - 0.1, z0 + 0.1, d)
        xa, xb = (x, OUT_W) if x > CENTER[0] else (0, x)
        ya, yb = (y, OUT_H) if y > CENTER[1] else (0, y)
        rim -= box(xa, y - d / 2, z0 - RIM_H - 0.1, xb, y + d / 2, z0 + 0.1)
        rim -= box(x - d / 2, ya, z0 - RIM_H - 0.1, x + d / 2, yb, z0 + 0.1)
        rim -= box(xa, ya, z0 - RIM_H - 0.1, xb, yb, z0 + 0.1)
    plate += rim

    # 壓板子的柱子（落在板子四個鎖孔的銅墊上）
    for (x, y) in BOARD_HOLES:
        plate += cyl(x, y, BOARD_BACK_Z + 0.2, z0 + 0.01, 3.6)
        # 下面兩根離定位邊很近（留下 0.4 mm 楔形窄縫），在定位邊高度內直接連起來
        if y < CENTER[1]:
            plate += box(x - 1.8, WALL + FIT + 0.5, z0 - RIM_H, x + 1.8, y, z0 + 0.01)

    # 插頭凹槽（磁吸環內圈裡面，不會切到磁鐵）
    for (px0, py0), (px1, py1) in PLUG_POCKETS:
        pocket = box(px0, py0, z0 - RIM_H - 1, px1, py1, TOTAL_T - POCKET_SKIN)
        # 凹槽底（離背面 0.6）比磁吸環凹槽（深 0.8）淺：超出環內圈的部分會打穿。
        # 環內圈再往內 0.5 以外的部分，凹槽改淺，底部留在環凹槽上方 POCKET_SKIN。
        # （隔牆只有 0.5、一層高；再加寬就會撞到 BAT 插頭，插頭角落剛好在環內圈邊上）
        inner = cyl(*CENTER, z0 - RIM_H - 2, TOTAL_T + 1, RING_ID - RING_FIT - 1.0)
        shallow = box(px0, py0, z0 - RIM_H - 1, px1, py1, TOTAL_T - RING_T - POCKET_SKIN)
        plate -= (pocket ^ inner) + (shallow - inner)

    # 排母開孔
    (hx0, hy0), (hx1, hy1) = HEADER
    plate -= box(hx0 - 0.4, hy0 - 0.4, z0 - RIM_H - 1, hx1 + 0.4, hy1 + 0.4, TOTAL_T + 1)

    # 磁吸環凹槽（貼手機那面），環貼進去後與背面齊平
    cx, cy = CENTER
    ring = cyl(cx, cy, TOTAL_T - RING_T, TOTAL_T + 0.1, RING_OD + RING_FIT)
    ring -= cyl(cx, cy, TOTAL_T - RING_T - 0.1, TOTAL_T + 0.2, RING_ID - RING_FIT)
    plate -= ring

    # 螺絲孔＋沉頭（沉頭在貼手機那面，鎖完不凸出）
    for (x, y) in SCREWS:
        plate -= cyl(x, y, z0 - 0.1, TOTAL_T + 0.1, SCREW_CLEAR)
        plate -= cyl(x, y, TOTAL_T - (SCREW_HEAD - SCREW_CLEAR) / 2, TOTAL_T + 0.01,
                     SCREW_CLEAR, SCREW_HEAD)
    return plate


# ---------------------------------------------------------------------------
# 內部零件的佔位體（只用來檢查干涉，不輸出列印）
# ---------------------------------------------------------------------------
def keepouts():
    bx0, by0 = BOARD_X0, BOARD_Y0
    sx, sy = SCREEN_C
    (hx0, hy0), (hx1, hy1) = HEADER
    return {
        "螢幕＋泡棉": cbox(sx, sy, FRONT_T + SCREEN_STACK / 2, 32.0, 32.0, SCREEN_STACK - 0.05),
        "板子": box(bx0, by0, BOARD_FRONT_Z, bx0 + BOARD_W, by0 + BOARD_H, BOARD_BACK_Z),
        "排母": box(hx0, hy0, BOARD_BACK_Z, hx1, hy1, FRONT_T + HEADER_FROM_SCREEN),
        "電池": box(*bxy(1.0, 42.0), BOARD_BACK_Z + 2.3, *bxy(25.0, 6.0),
                   BOARD_BACK_Z + 2.3 + BATTERY_T),
        "SPK 插座＋插頭": box(*CONN_SPK[0], BOARD_BACK_Z, *CONN_SPK[1],
                            FRONT_T + PLUG_TOP_FROM_SCREEN),
        "BAT 插座＋插頭": box(*CONN_BAT[0], BOARD_BACK_Z, *CONN_BAT[1],
                            FRONT_T + PLUG_TOP_FROM_SCREEN),
        "USB-C 座": cbox(USB_C[0], USB_C[1] + 3.6, BOARD_BACK_Z + 1.6, 9.0, 7.2, 3.2),
        "喇叭": cbox(SPK_C[0], SPK_C[1], FRONT_T + SPK_T / 2 + 0.05, SPK_W, SPK_H, SPK_T),
        # 按鍵頭（凸出板邊的部分）。PWR_NUB 太大時這裡會報干涉＝舌片一直壓著按鍵
        "BOOT 按鍵": box(BOARD_X0 - BTN_OVERHANG, BTN_BOOT[1] - 1.5, BTN_Z - 1.0,
                       BOARD_X0, BTN_BOOT[1] + 1.5, BTN_Z + 1.0),
        "PWR 按鍵": box(BOARD_X0 - BTN_OVERHANG, BTN_PWR[1] - 1.5, BTN_Z - 1.0,
                      BOARD_X0, BTN_PWR[1] + 1.5, BTN_Z + 1.0),
    }


# ---------------------------------------------------------------------------
# 輸出
# ---------------------------------------------------------------------------
def write_stl(m: Manifold, path: Path):
    mesh = m.to_mesh()
    v = np.asarray(mesh.vert_properties, dtype=np.float32)[:, :3]
    t = np.asarray(mesh.tri_verts, dtype=np.int64)
    tri = v[t]
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    n /= np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)
    with open(path, "wb") as f:
        f.write(b"magsafe case".ljust(80, b" "))
        f.write(struct.pack("<I", len(t)))
        rec = np.zeros(len(t), dtype=[("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")])
        rec["n"], rec["v"] = n, tri
        f.write(rec.tobytes())


def main():
    out = Path(__file__).parent / "out"
    out.mkdir(exist_ok=True)
    front, back = front_shell(), back_cover()

    print(f"外殼 {OUT_W} × {OUT_H} × {TOTAL_T:.1f} mm；前殼深 {BACK_COVER_Z:.1f}、背蓋厚 {BACK_T:.1f}")
    ok = True
    for name, k in keepouts().items():
        for part_name, part in (("前殼", front), ("背蓋", back)):
            v = (part ^ k).volume()
            if v > 0.01:
                ok = False
                print(f"  干涉：{part_name} 撞到 {name}（{v:.2f} mm³）")
    overlap = (front ^ back).volume()
    if overlap > 0.01:
        ok = False
        print(f"  干涉：前殼與背蓋重疊 {overlap:.2f} mm³")
    print("干涉檢查：" + ("通過" if ok else "有問題"))

    # 列印方向：前殼正面朝下（原本就是 Z=0）；背蓋翻面讓貼手機那面朝下。
    write_stl(front, out / "front_shell.stl")
    back_print = back.mirror((0, 0, 1)).translate((0, 0, TOTAL_T))
    write_stl(back_print, out / "back_cover.stl")
    # 組裝狀態（預覽用）
    write_stl(front + back, out / "assembly.stl")
    for f in sorted(out.glob("*.stl")):
        print(f"  {f.relative_to(Path(__file__).parent)}  {f.stat().st_size // 1024} KB")


if __name__ == "__main__":
    main()
