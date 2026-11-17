#!/bin/bash
# 用 PrusaSlicer 命令列切片：Original Prusa i3 MK3S+、0.6 噴嘴（手邊那台裝的是 0.6）、Generic PETG、
# 0.20mm DETAIL（0.6 噴嘴裡最細的常用層高，縫、舌片、0.6 mm 凹槽底需要）。
# 前殼與背蓋排在同一盤，輸出 out/magsafe_case_MK3S_PETG.gcode（拷到 SD 卡）。
# 按鍵帽也在同一盤（前殼上方）。列印支撐只長在 USB-C 開孔（make_plate.py 的支撐強制區；自動支撐關掉）。
# 支撐樣式用 snug：預設的 grid 會往外擴，在牆外從平台長出支撐塔。
# 需要：brew install --cask prusaslicer；先跑 magsafe_case.py 產生 STL。
set -euo pipefail
cd "$(dirname "$0")"
P=/Applications/PrusaSlicer.app/Contents/MacOS/PrusaSlicer
D=out/prusaslicer-data   # 獨立的設定資料夾，不影響 GUI 的設定

mkdir -p "$D/vendor"
cp /Applications/PrusaSlicer.app/Contents/Resources/profiles/PrusaResearch.ini "$D/vendor/"
printf '[vendor:PrusaResearch]\nmodel:MK3S = 0.4; 0.6\n\n[presets]\nprinter = Original Prusa i3 MK3S & MK3S+ 0.6 nozzle\n' > "$D/PrusaSlicer.ini"

# 前殼、背蓋、按鍵帽排成一盤＋USB-C 的支撐強制區 → out/plate.3mf
.venv/bin/python make_plate.py

G=out/magsafe_case_MK3S_PETG.gcode
rm -f "$G"   # PrusaSlicer 切片失敗（例如零件超出平台）也會回傳 0，先刪掉舊檔才看得出來
"$P" --datadir "$D" \
  --printer-profile "Original Prusa i3 MK3S & MK3S+ 0.6 nozzle" \
  --print-profile "0.20mm DETAIL @0.6 nozzle MK3" \
  --material-profile "Generic PETG" \
  --support-material --support-material-auto=0 --support-material-style=snug \
  --export-gcode --output "$G" out/plate.3mf
[ -s "$G" ] || { echo "切片失敗：沒有產生 $G" >&2; exit 1; }
grep -E "^; (estimated printing time \(normal|filament used \[g\])" "$G"
