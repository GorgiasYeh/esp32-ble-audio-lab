#!/bin/bash
# E1 板子上電用：把官方出廠程式（觸控版 V2/11_FactoryProgram，涵蓋電子紙、觸控、按鈕、SD、音訊、RTC）
# 從 reference/ 複製到 firmware/e1_factory/（不進版控），只改 Flash 大小 4MB → 8MB（board.md「注意」）。
# 先執行 scripts/fetch-reference.sh。編譯：
#   cd firmware/e1_factory && idf.py set-target esp32s3 && idf.py build
#   idf.py -p /dev/cu.usbmodem* flash monitor   # 板子到貨後
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/reference/ESP32-S3-ePaper-1.54/02_Example/ESP-IDF/V2/11_FactoryProgram"
DST="$ROOT/firmware/e1_factory"
[ -d "$SRC" ] || { echo "找不到 $SRC；先執行 scripts/fetch-reference.sh" >&2; exit 1; }
mkdir -p "$DST"
rsync -a --delete --exclude build --exclude sdkconfig --exclude sdkconfig.old \
      --exclude managed_components --exclude dependencies.lock "$SRC/" "$DST/"
sed -i '' 's/CONFIG_ESPTOOLPY_FLASHSIZE_4MB=y/CONFIG_ESPTOOLPY_FLASHSIZE_8MB=y/' "$DST/sdkconfig.defaults"
grep -q "FLASHSIZE_8MB=y" "$DST/sdkconfig.defaults" || { echo "Flash 大小沒改到" >&2; exit 1; }
echo "已準備 $DST（Flash 8MB）"
