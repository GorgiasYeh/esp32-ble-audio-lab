#!/usr/bin/env bash
# 編譯 MacSim 並包成 .app 後啟動。
# 為什麼要包 .app：macOS TCC 把藍牙權限算在「負責的父程式」（Terminal、IDE…）身上，
# 直接執行 CLI 可能因父程式沒有 NSBluetoothAlwaysUsageDescription 而被系統終止。
# 用 `open` 啟動 .app，MacSim 自己就是負責程式，第一次會跳出藍牙權限詢問。
# 用法：./run.sh [--autostart]     結束：Ctrl-C
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=.build/MacSim.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/MacSim "$APP/Contents/MacOS/MacSim"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null

LOG=.build/macsim.log
: > "$LOG"
open -n -W --stdout "$PWD/$LOG" --stderr "$PWD/$LOG" "$APP" --args "$@" &
OPEN_PID=$!
tail -f "$LOG" &
TAIL_PID=$!
trap 'pkill -INT -f "$APP/Contents/MacOS/MacSim" || true; wait $OPEN_PID 2>/dev/null; kill $TAIL_PID 2>/dev/null' INT TERM
wait $OPEN_PID || true
kill $TAIL_PID 2>/dev/null || true
