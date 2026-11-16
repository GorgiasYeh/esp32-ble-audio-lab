#!/bin/bash
# 用 PrusaSlicer 命令列切片：Original Prusa i3 MK3S+、0.4 噴嘴、Generic PETG、0.20mm QUALITY。
# 前殼與背蓋排在同一盤，輸出 out/magsafe_case_MK3S_PETG.gcode（拷到 SD 卡）。
# 需要：brew install --cask prusaslicer；先跑 magsafe_case.py 產生 STL。
set -euo pipefail
cd "$(dirname "$0")"
P=/Applications/PrusaSlicer.app/Contents/MacOS/PrusaSlicer
D=out/prusaslicer-data   # 獨立的設定資料夾，不影響 GUI 的設定

mkdir -p "$D/vendor"
cp /Applications/PrusaSlicer.app/Contents/Resources/profiles/PrusaResearch.ini "$D/vendor/"
printf '[vendor:PrusaResearch]\nmodel:MK3S = 0.4\n\n[presets]\nprinter = Original Prusa i3 MK3S & MK3S+\n' > "$D/PrusaSlicer.ini"

# 兩件合成一個 STL（PrusaSlicer 命令列的 --merge 在 2.9.7 會失敗）
.venv/bin/python - <<'EOF'
import numpy as np, struct
dt = np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")])
def rd(p):
    b = open(p, "rb").read(); n = struct.unpack("<I", b[80:84])[0]
    return np.frombuffer(b[84:84 + n * 50], dtype=dt).copy()
f, k = rd("out/front_shell.stl"), rd("out/back_cover.stl")
k["v"][:, :, 0] += 57 + 10   # 背蓋放在前殼右邊，間隔 10 mm
r = np.concatenate([f, k])
with open("out/plate.stl", "wb") as o:
    o.write(b"plate".ljust(80, b" ")); o.write(struct.pack("<I", len(r))); o.write(r.tobytes())
EOF

G=out/magsafe_case_MK3S_PETG.gcode
"$P" --datadir "$D" \
  --printer-profile "Original Prusa i3 MK3S & MK3S+" \
  --print-profile "0.20mm QUALITY @MK3" \
  --material-profile "Generic PETG" \
  --export-gcode --output "$G" out/plate.stl
grep -E "^; (estimated printing time \(normal|filament used \[g\])" "$G"
