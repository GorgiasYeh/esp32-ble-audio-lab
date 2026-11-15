#!/usr/bin/env bash
# 編譯 MacRx 並包成 .app 後啟動（理由同 mac-sim/run.sh：藍牙權限要算在 MacRx 自己身上）。
# 用法：./run.sh stream [--minutes N] [--start] [--out 目錄]     Ctrl-C 結束（會印統計）
# 預設輸出到 <repo>/recordings/mac-rx/（不進版控）。結束碼：0 = 沒有缺口、3 = 有缺口。
set -euo pipefail
cd "$(dirname "$0")"
REPO="$(cd ../.. && pwd)"

swift build -c release
APP=.build/MacRx.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/MacRx "$APP/Contents/MacOS/MacRx"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null

ARGS=("$@")
if [[ "${1:-}" == "stream" && ! " $* " =~ " --out " ]]; then ARGS+=(--out "$REPO/recordings/mac-rx"); fi
LOG=.build/macrx.log
: > "$LOG"
open -n -W --stdout "$PWD/$LOG" --stderr "$PWD/$LOG" "$APP" --args "${ARGS[@]}" &
OPEN_PID=$!
tail -f "$LOG" &
TAIL_PID=$!
trap 'pkill -INT -f "$APP/Contents/MacOS/MacRx" || true; wait $OPEN_PID 2>/dev/null; kill $TAIL_PID 2>/dev/null; exit 0' INT TERM
wait $OPEN_PID || true
sleep 0.5
kill $TAIL_PID 2>/dev/null || true
