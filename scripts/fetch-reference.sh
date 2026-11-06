#!/usr/bin/env bash
# 抓 Waveshare 官方範例到 reference/（不進版控）
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=reference/ESP32-S3-ePaper-1.54
if [ -d "$DEST/.git" ]; then
  git -C "$DEST" pull --ff-only
  exit 0
fi
if ! git clone --depth 1 https://github.com/waveshareteam/ESP32-S3-ePaper-1.54.git "$DEST"; then
  rm -rf "$DEST"
  git clone --depth 1 https://gitee.com/waveshare/ESP32-S3-ePaper-1.54.git "$DEST"
fi
echo "完成：$DEST"
