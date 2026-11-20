"""MagSafe 外殼（配置 A：電池疊在板子上、保留排母）。

決策：docs/decisions/0015-magsafe-case-layout.md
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
RIM_T, RIM_H = 1.2, 1.5  # 背蓋插入前殼的定位邊（厚、高）。0.6 噴嘴兩條線至少 1.02，取 1.2

# MagSafe 磁吸環（現成貼片）：Apple 規格外徑 54.1、內徑 46.0。
RING_OD, RING_ID = 54.1, 46.0
RING_T = 0.8            # 貼片厚度，買到後量了再改
RING_FIT = 0.2
RING_GROOVE = False     # 第二次試印：凹槽印得不好，改回平背面。True = 背面挖磁吸環凹槽（貼片貼進去齊平）。False = 平背面，貼片凸出 RING_T。

# 螢幕窗（估：由原廠外殼圖推算，見 docs/hardware/board.md）
WINDOW = 28.0           # 原廠窗 27.8；實測可視區 27.5
WINDOW_CHAMFER = 0.6


def bxy(bx, by_down):
    """板子背面照片座標（從板子左上角量，Y 往下）→ 外殼座標。"""
    return BOARD_X0 + bx, BOARD_Y0 + BOARD_H - by_down


# 以下零件位置都是從板子背面照片量的（約 19.2 px/mm，誤差約 ±0.5 mm）。
SCREEN_C = bxy(17.0, 19.6)                 # 估：螢幕中心
# 排母（左下、右上）。原本照片估 bxy(26.2, 31.5)–bxy(32.7, 14.1)，6.5 × 17.4，比 2×6 排母本體
# （約 5.1 × 15.3）大一圈。第二次試印從背蓋開孔量：排母貼著開孔下緣、右緣，上面空約 2 mm。
# 改成實際本體位置（±0.3）。
HEADER = ((30.3, 17.8), (35.5, 33.4))
HEADER_CLEAR = 0.5      # 開孔每邊比排母大多少
USB_C = bxy(16.85, BOARD_H)                # USB-C 中心（在板子下緣）
USB_Z = BOARD_BACK_Z + 0.75               # USB-C 中心高度（試印照片量：比舊值 +1.6 低約 0.9）
# USB-C 開口（寬、高）：插頭外殼要整個伸進側壁（插座面在外表面內約 1.8），所以開口要比插頭外殼大。
# USB Type-C 規格的插頭外殼最大 12.35 × 6.5 → 13 × 7，兩端全圓（跑道形，跟插頭外殼同形狀）。
# 原本 13 × 8、圓角 2.5：洞頂平的那段 8 mm 要放支撐，拆完邊緣毛毛的；全圓後平的只剩 6 mm，直接橋接。
USB_OPEN = (13.0, 7.0)
SD_C = bxy(0.0, 14.1)                      # SD 卡槽中心（在板子左緣）
SD_OPEN = (13.0, 3.0)
BTN_BOOT = bxy(0.0, 26.0)
BTN_PWR = bxy(0.0, 36.5)
BTN_OVERHANG = 1.1     # 估：按鍵頭凸出板邊多少（照片）
BTN_Z = BOARD_BACK_Z + 2.5   # 按鍵中心高度（試印照片量：按鍵頭比舊值 +1.0 高約 1.5–1.8）

# 按鍵：浮動按鍵帽（PWR、BOOT 都用）。另外印的小零件，裝板子前從殼內側放進側壁的圓孔，
# 內側的凸緣比孔大、卡在側壁內面的沉孔裡，掉不出去；板子上的按鍵頭擋在後面，掉不進來。
# 按下去整顆滑動去壓按鍵，放開靠按鍵自己的彈簧推回來，沒有會彎、會疲勞的地方。
# （之前試過：PWR 彈性舌片 → 不採用；PWR 大洞 → 按鍵頭太深、不好按。）
BTN_CAPS = {            # 名稱: (中心 Y, 桿徑, 凸出外表面多少)
    # 第二次試印後加大、加高（原本 PWR Ø4.0 凸 1.0、BOOT Ø2.5 凸 0.6：太小、太平，不好按）
    "PWR": (BTN_PWR[1], 5.0, 2.0),
    "BOOT": (BTN_BOOT[1], 4.0, 1.5),
}
CAP_HOLE_CLEAR = 0.6    # 孔徑 = 桿徑 + 0.6（0.6 噴嘴印的孔會偏小，太緊會卡住）
CAP_FLANGE_LIP = 1.0    # 凸緣比桿每邊大 1.0（比孔每邊大 0.7）
CAP_FLANGE_T = 0.4      # 凸緣厚（兩層，列印時是貼平台那面）
CAP_CB_D = 0.45         # 側壁內面的沉孔深（放凸緣）；側壁剩 1.05（≥ 兩條線 1.02）
CAP_CB_CLEAR = 0.6      # 沉孔徑 = 凸緣徑 + 0.6
CAP_CHAMFER = 0.4       # 按鍵帽頂端倒角
# 凸緣內面在 x = WALL − CAP_CB_D + CAP_FLANGE_T = 1.45；按鍵頭估在 x ≈ 1.6 → 間隙約 0.15。
# 按鍵頭若比估的深，按鍵帽凸出 0.6–1.0，手指還按得到；若比估的淺，按鍵帽會被頂出去一點，不會一直壓著。


MIC = bxy(26.0, 44.3)
BOARD_HOLES = [bxy(3.5, 1.8), bxy(31.1, 1.8), bxy(2.6, 45.3), bxy(31.1, 45.3)]

# 喇叭（量：15 × 10.5 × 4.6）平放在板子右邊，長方形振膜朝正面
SPK_W, SPK_H, SPK_T = 10.5, 15.0, 4.6
SPK_C = (46.25, 28.5)
SPK_SLOTS = 4            # 出音槽數
SPK_SLOT_W = 1.6         # 槽寬（0.6 噴嘴：≥ 1.5 才不會被填死）
SPK_SLOT_PITCH = 2.8     # 槽間距：肋 1.2（兩條線）；4 條總寬 10.0，在喇叭 10.5 寬之內
SPK_SLOT_L = 11.0        # 槽長（喇叭長 15，兩端各留 2）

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


def slot_y(cx, cy, w, l, z0, z1):
    """沿 Y 的長條槽（兩端半圓），寬 w、總長 l。"""
    r = w / 2
    return (box(cx - r, cy - l / 2 + r, z0, cx + r, cy + l / 2 - r, z1)
            + cyl(cx, cy - l / 2 + r, z0, z1, w) + cyl(cx, cy + l / 2 - r, z0, z1, w))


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


def xcyl(cy, cz, x0, x1, d, d_end=None):
    """沿 X 的圓柱（x0 → x1）；d_end 是 x1 那端的直徑（做倒角用）。"""
    r1 = -1.0 if d_end is None else d_end / 2
    return Manifold.cylinder(x1 - x0, d / 2, r1, 64).rotate((0, 90, 0)).translate((x0, cy, cz))


def cap_dims(name):
    """按鍵帽尺寸：(中心 Y, 桿徑, 孔徑, 沉孔徑)。"""
    y, stem_d, _ = BTN_CAPS[name]
    flange_d = stem_d + 2 * CAP_FLANGE_LIP
    return y, stem_d, stem_d + CAP_HOLE_CLEAR, flange_d + CAP_CB_CLEAR


def button_cap(name):
    """組裝位置的按鍵帽（凸緣在側壁沉孔裡，靠在沉孔底）。"""
    y, stem_d, _, _ = cap_dims(name)
    out = BTN_CAPS[name][2]
    xf = WALL - CAP_CB_D                      # 沉孔底 = 凸緣外面
    flange = xcyl(y, BTN_Z, xf, xf + CAP_FLANGE_T, stem_d + 2 * CAP_FLANGE_LIP)
    stem = xcyl(y, BTN_Z, -out + CAP_CHAMFER, xf + 0.01, stem_d)
    tip = Manifold.cylinder(CAP_CHAMFER, stem_d / 2 - CAP_CHAMFER, stem_d / 2, 64) \
        .rotate((0, 90, 0)).translate((-out, y, BTN_Z))
    return flange + stem + tip


def caps_print():
    """列印方向：凸緣貼平台（Z=0），桿朝上；排在前殼上方（y > OUT_H，平台座標不能是負的）。"""
    parts = None
    x = 5.0
    for name in BTN_CAPS:
        y, stem_d, _, _ = cap_dims(name)
        m = button_cap(name).translate((-(WALL - CAP_CB_D + CAP_FLANGE_T), -y, -BTN_Z))  # 凸緣內面移到 x=0
        m = m.rotate((0, 90, 0))   # x → -z：凸緣在 z 0–0.4，桿朝上
        bb = m.bounding_box()
        m = m.translate((x - bb[0], OUT_H + 5.0 - bb[1], -bb[2]))
        x += (bb[3] - bb[0]) + 4.0
        parts = m if parts is None else parts + m
    return parts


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

    # 喇叭出音孔：振膜朝正面，前壁開長條槽（沿喇叭長邊 Y）。
    # 第一版是 Ø1.0 圓孔、間距 1.8：0.6 噴嘴（線寬 0.65）加上第一層壓扁，孔整個被填死。
    # 槽寬 ≥ 2.5 倍噴嘴才確定會開；槽之間的肋 ≥ 兩條線（1.02）。
    cx, cy = SPK_C
    n = SPK_SLOTS
    for i in range(n):
        x = cx + (i - (n - 1) / 2) * SPK_SLOT_PITCH
        shell -= slot_y(x, cy, SPK_SLOT_W, SPK_SLOT_L, -0.1, FRONT_T + 0.1)
    # 喇叭定位框（高 3，壁 1.0＝兩條線多一點，留 0.2 間隙）
    fw = 1.2   # 0.6 噴嘴：兩條線至少 1.02
    fx0, fy0 = cx - SPK_W / 2 - 0.2, cy - SPK_H / 2 - 0.2
    frame = box(fx0 - fw, fy0 - fw, FRONT_T, fx0 + SPK_W + 0.4 + fw, fy0 + SPK_H + 0.4 + fw, FRONT_T + 3.0)
    frame -= box(fx0, fy0, FRONT_T - 0.1, fx0 + SPK_W + 0.4, fy0 + SPK_H + 0.4, FRONT_T + 3.1)
    # 走線缺口：喇叭線從靠螢幕那側、離 USB-C 遠的那一端出來 → 左壁（朝螢幕）上半段整段拿掉，
    # 只留靠 USB-C 的下半段（試印後改；原本是左壁中間 5 mm 的缺口，線要繞）。
    frame -= box(fx0 - fw - 0.1, cy - 2.5, FRONT_T - 0.01, fx0 + 0.1, fy0 + SPK_H + 0.4 + fw + 0.1, FRONT_T + 3.1)
    shell += frame

    # 板子定位肋：上側（避開螢幕排線缺口）、右側（避開插座）、左側（避開 SD 與按鍵）
    top = BOARD_Y0 + BOARD_H
    z0, z1 = FRONT_T, BOARD_BACK_Z
    ribs = [
        # 左上這根延伸到側壁，跟螺柱連成一塊（原本肋和螺柱之間有 0.4 mm 的楔形窄縫）
        box(BOARD_X0 + 0.0, top + 0.3, z0, BOARD_X0 + 5.0, OUT_H - WALL + 0.01, z1),
        # 上側這根也延伸到側壁（原本離側壁 4.5 mm，是獨立的孤島，噴嘴每層要跳過去，會拉絲）
        box(BOARD_X0 + 29.0, top + 0.3, z0, BOARD_X0 + 34.0, OUT_H - WALL + 0.01, z1),
        box(BOARD_X0 + BOARD_W + 0.3, bxy(0, 31.5)[1], z0,
            BOARD_X0 + BOARD_W + 1.5, bxy(0, 16.0)[1], z1),   # 厚 1.2
        # 左下：停在 PWR 大洞前 0.5（不然肋的尾巴會懸在洞口）
        box(WALL - 0.01, BOARD_Y0 + 1.0, z0, BOARD_X0 - 0.3,
            min(BOARD_Y0 + 8.0, BTN_PWR[1] - cap_dims("PWR")[3] / 2 - 0.5), z1),
        box(WALL - 0.01, bxy(0, 6.0)[1] , z0, BOARD_X0 - 0.3, top - 0.5, z1),
    ]
    for r in ribs:
        shell += r

    # 連接片：把原本獨立的柱子、肋、喇叭框跟側壁連成一塊（試印：孤島之間每層來回跳，拉絲很多）。
    # 寬 1.2 = 兩條線。
    # 右側定位肋 → 喇叭框下緣 → 右側壁：一整片，高度到肋頂（肋比喇叭框高，
    # 只連到框的話，框頂以上的肋還是孤島）。在喇叭框下緣，避開上半段的走線缺口。
    rib_x0 = BOARD_X0 + BOARD_W + 0.3
    shell += box(rib_x0 + 0.5, fy0 - fw, z0, OUT_W - WALL + 0.01, fy0 - fw + 1.2, z1)
    # 喇叭框上緣 ↔ 右側壁
    fx1, fy1 = fx0 + SPK_W + 0.4 + fw, fy0 + SPK_H + 0.4 + fw
    shell += box(fx1 - 0.5, fy1 - 1.2, FRONT_T - 0.01, OUT_W - WALL + 0.01, fy1, FRONT_T + 3.0)

    # 板子下方兩個鎖孔的正面支撐柱：螢幕只撐住板子中間，下緣要靠這兩根。
    # （上方兩個鎖孔附近有螢幕排線，不放。）
    for (x, y) in BOARD_HOLES[2:]:
        shell += cyl(x, y, FRONT_T - 0.01, BOARD_FRONT_Z - 0.05, 3.6)
        # 連到下側壁（原本離側壁 0.9 mm，是孤島）
        shell += box(x - 1.0, WALL - 0.01, FRONT_T - 0.01, x + 1.0, y, BOARD_FRONT_Z - 0.05)

    # 背蓋螺柱
    for (x, y) in SCREWS:
        shell += cyl(x, y, FRONT_T - 0.01, h, BOSS_D)
        # 螺柱跟兩面側壁之間原本只有 0.5 mm 的縫（太窄、印出來半黏半不黏）：
        # 從螺柱到轉角整塊填實，螺柱也比較不會被螺絲撐裂。
        # 背蓋定位邊在這裡已經整塊切掉（寬 BOSS_D + 2·FIT + 0.4），不會撞到。
        r = BOSS_D / 2
        xa, xb = (x, OUT_W - 0.01) if x > CENTER[0] else (0.01, x)
        ya, yb = (y, OUT_H - 0.01) if y > CENTER[1] else (0.01, y)
        fill = (box(xa, y - r, FRONT_T - 0.01, xb, y + r, h)
                + box(x - r, ya, FRONT_T - 0.01, x + r, yb, h)
                + box(xa, ya, FRONT_T - 0.01, xb, yb, h))
        shell += fill ^ outer   # 不超出外殼圓角
        shell -= cyl(x, y, FRONT_T + 1.0, h + 0.1, SCREW_PILOT)

    # 側壁開孔
    ux, _ = USB_C
    shell -= wall_hole("y", (ux, USB_Z), USB_OPEN, -0.1, WALL + 0.5, r=USB_OPEN[1] / 2)
    sd_z = BOARD_BACK_Z + 1.5
    shell -= wall_hole("x", (SD_C[1], sd_z), SD_OPEN, -0.1, WALL + 0.5, r=1.0)
    # SD 卡指甲槽：側壁外面挖一個淺圓弧
    shell -= wall_hole("x", (SD_C[1], sd_z), (8.0, 6.0), -0.1, 0.4, r=3.0)   # 深 0.4，側壁留 1.1
    # 按鍵帽：穿透圓孔 ＋ 側壁內面的沉孔（放凸緣）
    for name in BTN_CAPS:
        y, _, hole_d, cb_d = cap_dims(name)
        shell -= xcyl(y, BTN_Z, -0.1, WALL + 0.1, hole_d)
        shell -= xcyl(y, BTN_Z, WALL - CAP_CB_D, WALL + 0.1, cb_d)
    # 麥克風：下側壁開小孔對著麥克風
    shell -= wall_hole("y", (MIC[0], BOARD_BACK_Z + 1.0), (1.6, 1.6), -0.1, WALL + 0.5, r=0.8)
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
        # 離左右定位邊不到 3 mm 的也橫向連起來（左下那根離左邊只有約 0.55 mm；
        # 左上那根約 1.5 mm，原本是孤島，噴嘴每層要跳過去會拉絲）
        rim_in = WALL + FIT + RIM_T
        if x - 1.8 - rim_in < 3.0:
            plate += box(WALL + FIT + 0.5, y - 1.8, z0 - RIM_H, x, y + 1.8, z0 + 0.01)
        if (OUT_W - rim_in) - (x + 1.8) < 3.0:
            plate += box(x, y - 1.8, z0 - RIM_H, OUT_W - WALL - FIT - 0.5, y + 1.8, z0 + 0.01)
        # 上面的柱子往上連到上側定位邊（旁邊有前殼螺柱的就不行，那根已經橫向連了）
        near_boss = any(abs(x - sx) < 1.8 + BOSS_D / 2 + FIT + 0.2 for sx, sy in SCREWS if sy > CENTER[1])
        if y > CENTER[1] and not near_boss:
            plate += box(x - 1.8, y, z0 - RIM_H, x + 1.8, OUT_H - WALL - FIT - 0.5, z0 + 0.01)

    # 插頭凹槽（底部留 POCKET_SKIN）
    for (px0, py0), (px1, py1) in PLUG_POCKETS:
        pocket = box(px0, py0, z0 - RIM_H - 1, px1, py1, TOTAL_T - POCKET_SKIN)
        if RING_GROOVE:
            # 凹槽底（離背面 0.6）比磁吸環凹槽（深 RING_T）淺：超出環內圈的部分會打穿。
            # 環內圈再往內 0.5 以外的部分，插頭凹槽改淺，底部留在環凹槽上方 POCKET_SKIN。
            inner = cyl(*CENTER, z0 - RIM_H - 2, TOTAL_T + 1, RING_ID - RING_FIT - 1.0)
            shallow = box(px0, py0, z0 - RIM_H - 1, px1, py1, TOTAL_T - RING_T - POCKET_SKIN)
            pocket = (pocket ^ inner) + (shallow - inner)
        plate -= pocket

    # 排母開孔
    (hx0, hy0), (hx1, hy1) = HEADER
    k = HEADER_CLEAR
    plate -= box(hx0 - k, hy0 - k, z0 - RIM_H - 1, hx1 + k, hy1 + k, TOTAL_T + 1)

    # 磁吸環凹槽（貼手機那面），環貼進去後與背面齊平。
    # 列印時這面朝下：凹槽頂是一圈 4 mm 寬的橋接（PETG 15 mm 以內的橋接一般不太垂）。
    if RING_GROOVE:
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
        "USB-C 座": cbox(USB_C[0], USB_C[1] + 3.6, USB_Z, 9.0, 7.2, 3.2),
        "喇叭": cbox(SPK_C[0], SPK_C[1], FRONT_T + SPK_T / 2 + 0.05, SPK_W, SPK_H, SPK_T),
        # 按鍵頭（凸出板邊的部分）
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
    caps = None
    for name in BTN_CAPS:
        cap = button_cap(name)
        caps = cap if caps is None else caps + cap
        for part_name, part in (("前殼", front), ("背蓋", back)):
            v = (part ^ cap).volume()
            if v > 0.01:
                ok = False
                print(f"  干涉：{name} 按鍵帽撞到{part_name}（{v:.2f} mm³）")
        for kname, k in keepouts().items():
            v = (cap ^ k).volume()
            if v > 0.01:
                ok = False
                print(f"  干涉：{name} 按鍵帽撞到 {kname}（{v:.2f} mm³）")
        # 掉不出去：凸緣往外推 0.3 一定會撞到側壁
        if (front ^ cap.translate((-0.3, 0, 0))).volume() < 0.5:
            ok = False
            print(f"  {name} 按鍵帽的凸緣卡不住，會掉出去")
    overlap = (front ^ back).volume()
    if overlap > 0.01:
        ok = False
        print(f"  干涉：前殼與背蓋重疊 {overlap:.2f} mm³")
    print("干涉檢查：" + ("通過" if ok else "有問題"))

    # 列印方向：前殼正面朝下（原本就是 Z=0）；背蓋翻面讓貼手機那面朝下。
    write_stl(front, out / "front_shell.stl")
    # 一定要用「旋轉」翻面，不能用 mirror：鏡像會讓印出來的背蓋左右顛倒（第一次試印就是這樣，排母孔、柱子都錯位）。
    back_print = back.rotate((180, 0, 0)).translate((0, OUT_H, TOTAL_T))
    write_stl(back_print, out / "back_cover.stl")
    write_stl(caps_print(), out / "button_caps.stl")
    # 組裝狀態（預覽用）
    write_stl(front + back + caps, out / "assembly.stl")
    for f in sorted(out.glob("*.stl")):
        print(f"  {f.relative_to(Path(__file__).parent)}  {f.stat().st_size // 1024} KB")


if __name__ == "__main__":
    main()
