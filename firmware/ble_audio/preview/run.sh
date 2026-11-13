#!/bin/bash
# 在 Mac 上預覽電子紙畫面：產生字型 → 編譯 ui_draw.c + preview.c → 輸出 PNG（放大 2 倍）。
#   firmware/ble_audio/preview/run.sh [輸出.png]   # 預設 build/preview/screens.png
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OUT_PNG="${1:-$HERE/../build/preview/screens.png}"
TMP="$(dirname "$OUT_PNG")"
mkdir -p "$TMP"

swift "$ROOT/scripts/make-epd-font.swift" "$TMP/epd_font.c" "$HERE/../main/ui_draw.c"
cc -std=c11 -O1 -Wall -Wextra -Werror \
   -I"$HERE/../main" -I"$ROOT/firmware/components/bap_device/include" -I"$ROOT/firmware/components/bap_proto/include" \
   "$HERE/preview.c" "$HERE/../main/ui_draw.c" "$TMP/epd_font.c" -o "$TMP/preview"
"$TMP/preview" "$TMP/screens.pbm"

# PBM → PNG（只用 Python 標準庫）
python3 -I - "$TMP/screens.pbm" "$OUT_PNG" <<'EOF'
import sys, zlib, struct
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
parts = data.split(b'\n', 2)
w, h = map(int, parts[1].split())
bits = parts[2]
rb = (w + 7) // 8
S = 2
rows = []
for y in range(h):
    row = bytearray()
    for x in range(w):
        ink = bits[y * rb + x // 8] & (0x80 >> (x % 8))
        row += (b'\x14' if ink else b'\xf2') * S
    rows += [b'\x00' + bytes(row)] * S
def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w * S, h * S, 8, 0, 0, 0, 0))
png += chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b'')
open(dst, 'wb').write(png)
EOF
echo "預覽：$OUT_PNG"
