#!/usr/bin/env bash
# 產生虛擬裝置用的語音範例（ADR 0005）：macOS 內建 TTS 合成自己寫的句子，16 kHz / 16-bit / 單聲道 WAV。
# 內容是自寫的測試句，不含任何真實錄音。重新產生：./scripts/make-demo-wav.sh
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=ios/BLEAudioRx/Resources/demo-zh.wav
TEXT="這是虛擬裝置的語音範例。現在時間是下午兩點三十分，今天要測試錄音、標記，還有即時串流。一、二、三、四、五。如果你聽得到這段話，代表 Opus 編碼、藍牙傳輸和解碼都正常。"
say -v Meijia -o "$OUT" --file-format=WAVE --data-format=LEI16@16000 "$TEXT"
afinfo "$OUT" | grep -E "Data format|estimated duration"
