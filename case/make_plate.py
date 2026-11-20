"""把前殼、背蓋排成一盤，輸出 PrusaSlicer 的 3MF（slice.sh 會呼叫）。

- 前殼放左邊、背蓋放右邊，間隔 10 mm（PrusaSlicer 命令列的 --merge 在 2.9.7 會失敗，所以自己排）。
- 按鍵帽（button_caps.stl）也排在同一盤（前殼上方）。
- 只在磁吸環凹槽上下兩端放「支撐強制區」（SupportEnforcer）：切片時只有這裡長支撐，
  其他地方（USB-C、SD、按鍵帽孔、麥克風孔）照樣用橋接。slice.sh 要開 support_material、關 auto。
"""
import struct
import zipfile
from pathlib import Path

import numpy as np

import magsafe_case as c

HERE = Path(__file__).parent
OUT = HERE / "out"
GAP = 10.0


def read_stl(p):
    b = p.read_bytes()
    n = struct.unpack("<I", b[80:84])[0]
    dt = np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")])
    return np.frombuffer(b[84:84 + n * 50], dtype=dt)["v"].astype(np.float64)


def box_tris(x0, y0, z0, x1, y1, z1):
    v = np.array([[x, y, z] for z in (z0, z1) for y in (y0, y1) for x in (x0, x1)])
    f = [(0, 2, 1), (1, 2, 3), (4, 5, 6), (5, 7, 6), (0, 1, 4), (1, 5, 4),
         (2, 6, 3), (3, 6, 7), (0, 4, 2), (2, 4, 6), (1, 3, 5), (3, 7, 5)]
    return v[np.array(f)]


USB_SUPPORT = False


def enforcers():
    """前殼列印方向（Z=0 是螢幕面，朝下）的支撐強制區。"""
    ux = c.USB_C[0]
    usb_z = c.USB_Z
    w, h = c.USB_OPEN
    # 強制區只畫在牆裡面（不超出外表面）：超出的話，PrusaSlicer 會在牆外從平台長一根支撐塔上來。
    # USB-C 開孔改成跑道形（兩端全圓）後，洞頂平的只剩 6 mm，直接橋接，不放支撐。
    # 要放回來：USB_SUPPORT = True。
    if not USB_SUPPORT:
        return []
    return [
        # USB-C：下側壁（Y 0–WALL）
        box_tris(ux - w / 2 - 0.5, 0.1, usb_z - h / 2 - 0.5, ux + w / 2 + 0.5, c.WALL + 0.5, usb_z + h / 2 + 0.5),
    ]


RING_SUPPORT_DY = 20.0   # 磁吸環凹槽：離中心線（沿橋接方向）超過這個距離的兩端才放支撐


def ring_enforcers():
    """磁吸環凹槽的支撐強制區（背蓋列印方向，凹槽在平台面 z 0–RING_T）。

    PrusaSlicer 在整圈凹槽頂只用一個橋接方向（目前是 X）。環的左右兩段跨距只有約 4–7 mm，
    但上下兩端（橋接線順著環走）跨距會到 ~29 mm，會下垂。只在這兩端放支撐：
    凹槽開口朝外（貼手機那面），印完從外面用鑷子把支撐挑掉。"""
    if not c.RING_GROOVE:
        return []
    cx, cy = c.CENTER
    r1 = (c.RING_OD + c.RING_FIT) / 2 + 0.3
    r0 = (c.RING_ID - c.RING_FIT) / 2 - 0.3
    ring = c.cyl(cx, cy, 0.05, c.RING_T + 0.3, 2 * r1) - c.cyl(cx, cy, -1, c.RING_T + 1, 2 * r0)
    d = RING_SUPPORT_DY
    bands = c.box(cx - r1, cy + d, -1, cx + r1, cy + r1, 5) + c.box(cx - r1, cy - r1, -1, cx + r1, cy - d, 5)
    m = (ring ^ bands).translate((c.OUT_W + GAP, 0, 0)).to_mesh()
    v = np.asarray(m.vert_properties)[:, :3]
    return [v[np.asarray(m.tri_verts)]]


def indexed(tris):
    v, idx = np.unique(np.round(tris.reshape(-1, 3), 5), axis=0, return_inverse=True)
    return v, idx.reshape(-1, 3)


def main():
    front = read_stl(OUT / "front_shell.stl")
    back = read_stl(OUT / "back_cover.stl").copy()
    back[:, :, 0] += c.OUT_W + GAP
    caps = read_stl(OUT / "button_caps.stl")   # 已經排在前殼上方
    part = np.concatenate([front, back, caps])
    enf_list = enforcers() + ring_enforcers()

    v1, t1 = indexed(part)
    n1 = len(t1)
    if enf_list:   # USB_SUPPORT = False、RING_GROOVE = False 時沒有支撐強制區
        v2, t2 = indexed(np.concatenate(enf_list))
        verts = np.vstack([v1, v2])
        tris = np.vstack([t1, t2 + len(v1)])
    else:
        t2 = np.zeros((0, 3), int)
        verts, tris = v1, t1

    vx = "\n".join(f'<vertex x="{x:.5f}" y="{y:.5f}" z="{z:.5f}"/>' for x, y, z in verts)
    tx = "\n".join(f'<triangle v1="{a}" v2="{b}" v3="{d}"/>' for a, b, d in tris)
    model = f"""<?xml version="1.0" encoding="UTF-8"?>
<model unit="millimeter" xml:lang="en-US" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:slic3rpe="http://schemas.slic3r.org/3mf/2017/06">
<metadata name="slic3rpe:Version3mf">1</metadata>
<resources>
<object id="1" type="model">
<mesh>
<vertices>
{vx}
</vertices>
<triangles>
{tx}
</triangles>
</mesh>
</object>
</resources>
<build>
<item objectid="1"/>
</build>
</model>
"""
    enf_xml = "" if not len(t2) else f"""<volume firstid="{n1}" lastid="{len(tris) - 1}">
<metadata type="volume" key="name" value="support_usbc_ring"/>
<metadata type="volume" key="volume_type" value="SupportEnforcer"/>
</volume>
"""
    config = f"""<?xml version="1.0" encoding="UTF-8"?>
<config>
<object id="1" instances_count="1">
<metadata type="object" key="name" value="magsafe_case"/>
<volume firstid="0" lastid="{n1 - 1}">
<metadata type="volume" key="name" value="front_and_back"/>
<metadata type="volume" key="volume_type" value="ModelPart"/>
</volume>
{enf_xml}</object>
</config>
"""
    ct = """<?xml version="1.0" encoding="UTF-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
</Types>
"""
    rels = """<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
</Relationships>
"""
    with zipfile.ZipFile(OUT / "plate.3mf", "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", ct)
        z.writestr("_rels/.rels", rels)
        z.writestr("3D/3dmodel.model", model)
        z.writestr("Metadata/Slic3r_PE_model.config", config)
    print(f"out/plate.3mf：零件 {n1} 面、支撐強制區 {len(t2)} 面")


if __name__ == "__main__":
    main()
