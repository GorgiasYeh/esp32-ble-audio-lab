#!/usr/bin/env bash
# 編譯 MacSim 並包成 .app 後啟動。
# 為什麼要包 .app：macOS TCC 把藍牙權限算在「負責的父程式」（Terminal、IDE…）身上，
# 直接執行 CLI 可能因父程式沒有 NSBluetoothAlwaysUsageDescription 而被系統終止。
# 用 `open` 啟動 .app，MacSim 自己就是負責程式，第一次會跳出藍牙權限詢問。
# 用法：./run.sh [--autostart] [--wav 檔案]   執行中按 p / l / t / s / h 操作裝置，Ctrl-C 結束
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
KEYS=.build/macsim.keys   # FIFO：終端機按鍵 → MacSim 的 stdin（.app 由 open 啟動，拿不到這個終端機）
: > "$LOG"
rm -f "$KEYS"; mkfifo "$KEYS"
open -n -W --stdin "$PWD/$KEYS" --stdout "$PWD/$LOG" --stderr "$PWD/$LOG" "$APP" --args "$@" &
OPEN_PID=$!
exec 3>"$KEYS"            # 等 MacSim 打開 FIFO 才會往下
tail -f "$LOG" &
TAIL_PID=$!
cleanup() {
  [ -t 0 ] && stty sane
  pkill -INT -f "$APP/Contents/MacOS/MacSim" || true
  wait $OPEN_PID 2>/dev/null
  kill $TAIL_PID 2>/dev/null
  exec 3>&-
  rm -f "$KEYS"
}
trap 'cleanup; exit 0' INT TERM

if [ -t 0 ]; then
  # 一次讀一個鍵（不用按 Enter）：p / l / t / s / h，Ctrl-C 結束
  while kill -0 $OPEN_PID 2>/dev/null; do
    if IFS= read -rsn1 -t 1 key; then printf '%s' "$key" >&3; fi
  done
else
  wait $OPEN_PID || true
fi
cleanup
