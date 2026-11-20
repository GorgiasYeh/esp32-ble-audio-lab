#!/bin/bash
# 用 PrusaSlicer 命令列切片：Original Prusa i3 MK3S+、0.6 噴嘴（手邊那台裝的是 0.6）、Generic PETG、
# 0.20mm DETAIL（0.6 噴嘴裡最細的常用層高，縫、舌片、0.6 mm 凹槽底需要）。
# 前殼與背蓋排在同一盤，輸出 out/case_<版本>.gcode，拷到 SD 卡（印表機、線材寫在 G-code 裡，檔名不用重複）。
# 用法：./slice.sh v3。版本一定要給：輸出檔名都一樣的話，SD 卡上分不出哪個是新版
# （第三次試印就選到 V1 的舊檔，印表機螢幕一行 20 字，所以檔名要短、版本要看得到）。
# 按鍵帽也在同一盤（前殼上方）。列印支撐只長在 USB-C 開孔（make_plate.py 的支撐強制區；自動支撐關掉）。
# 支撐樣式用 snug：預設的 grid 會往外擴，在牆外從平台長出支撐塔。
# 噴嘴 220、熱床 75（預設 240 / 90）：240 拉絲、噴嘴積焦料（第一次試印）。215 / 60 太保守，
# 改 220 / 75：PETG 層間黏合比較穩、第一層比較黏（2026-11-18）。第一層也一樣。
# 拉絲還是多就先試加大回抽，再考慮降回 215。
# 料變冷、流動變慢，最大體積流量 8 → 6 mm³/s，不然高速段會擠不出來（缺料）。
# 避免跨越外牆（avoid crossing perimeters）：空移沿著已印的牆走，不直線穿過空腔。
# 模型裡的柱子、肋已經跟側壁連成一塊，這個設定才有路可走。量過（G-code 空移取樣）：
# 懸空的空移 37 m → 10 m，多約 5 分鐘。只把孤島連起來、不開這個，只少 5%。
# 需要：brew install --cask prusaslicer。STL 每次都重新產生（magsafe_case.py），不會切到舊的 STL。
set -euo pipefail
cd "$(dirname "$0")"
V=${1:?用法：$0 <版本>，例如 $0 v3}
P=/Applications/PrusaSlicer.app/Contents/MacOS/PrusaSlicer
D=out/prusaslicer-data   # 獨立的設定資料夾，不影響 GUI 的設定

mkdir -p "$D/vendor"
cp /Applications/PrusaSlicer.app/Contents/Resources/profiles/PrusaResearch.ini "$D/vendor/"
printf '[vendor:PrusaResearch]\nmodel:MK3S = 0.4; 0.6\n\n[presets]\nprinter = Original Prusa i3 MK3S & MK3S+ 0.6 nozzle\n' > "$D/PrusaSlicer.ini"

# 重新產生 STL（改了 magsafe_case.py 沒重跑的話，切出來的還是舊模型）
.venv/bin/python magsafe_case.py > /dev/null

# 前殼、背蓋、按鍵帽排成一盤＋USB-C 的支撐強制區 → out/plate.3mf
.venv/bin/python make_plate.py

G=out/case_${V}.gcode
rm -f "$G"   # PrusaSlicer 切片失敗（例如零件超出平台）也會回傳 0，先刪掉舊檔才看得出來
"$P" --datadir "$D" \
  --printer-profile "Original Prusa i3 MK3S & MK3S+ 0.6 nozzle" \
  --print-profile "0.20mm DETAIL @0.6 nozzle MK3" \
  --material-profile "Generic PETG" \
  --support-material --support-material-auto=0 --support-material-style=snug \
  --temperature 220 --first-layer-temperature 220 \
  --bed-temperature 75 --first-layer-bed-temperature 75 \
  --filament-max-volumetric-speed 6 \
  --avoid-crossing-perimeters \
  --export-gcode --output "$G" out/plate.3mf
[ -s "$G" ] || { echo "切片失敗：沒有產生 $G" >&2; exit 1; }
grep -E "^; (estimated printing time \(normal|filament used \[g\])" "$G"
