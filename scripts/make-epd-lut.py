#!/usr/bin/env python3
"""從 Waveshare 官方範例抽出電子紙波形表（LUT），產生 epd_lut.h。

官方 repo 沒有授權檔，所以波形表不放進版控，建置時才從 reference/ 取得。
用法：python3 -I scripts/make-epd-lut.py <輸出 epd_lut.h>
"""
import hashlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "reference/ESP32-S3-ePaper-1.54/02_Example/ESP-IDF/V2/11_FactoryProgram/components/port_bsp/port_display.cpp"
# (官方名稱, 本專案名稱, 內容的 SHA-256)：官方改了波形就停下來，不把沒測過的波形燒進板子
TABLES = [
    ("WF_Full_1IN54", "LUT_FULL", "fad1972d34e698401354c2c986b14a6de9b5eda7cf04cb98f50cdda04d70967e"),
    ("WF_PARTIAL_1IN54", "LUT_PARTIAL", "76d105c1cdb460c2aa9419816e014d8b6d28016cf0b1e6fa45eb6d8cfbf45de2"),
]


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    if not SOURCE.exists():
        sys.exit(f"找不到 {SOURCE}\n請先執行 ./scripts/fetch-reference.sh")
    text = SOURCE.read_text(encoding="utf-8", errors="replace")
    out = ["// 由 scripts/make-epd-lut.py 產生，不要手改。", "#pragma once", "", "#include <stdint.h>", ""]
    for official, name, digest in TABLES:
        match = re.search(rf"{official}\s*\[\s*159\s*\]\s*=\s*\{{(.*?)\}}", text, re.S)
        if not match:
            sys.exit(f"官方範例裡找不到 {official}[159]")
        body = re.sub(r"//[^\n]*|/\*.*?\*/", "", match.group(1), flags=re.S)
        values = bytes(int(v, 0) for v in re.findall(r"0[xX][0-9a-fA-F]+|\d+", body))
        actual = hashlib.sha256(values).hexdigest()
        if len(values) != 159 or actual != digest:
            sys.exit(f"{official} 跟測試過的版本不同（{len(values)} bytes，SHA-256 {actual}）")
        out.append(f"static const uint8_t {name}[159] = {{")
        out += ["    " + " ".join(f"0x{b:02X}," for b in values[i : i + 16]) for i in range(0, 159, 16)]
        out += ["};", ""]
    Path(sys.argv[1]).write_text("\n".join(out), encoding="utf-8")


if __name__ == "__main__":
    main()
