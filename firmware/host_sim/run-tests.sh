#!/bin/bash
# 韌體的 host 測試（不需要板子）：
#   1. bap_proto 的位元組範例與 Swift 產生的 vectors.txt 逐 byte 相同
#   2. frame 位置索引（分塊）：> 1M frames 與小分塊的換塊邊界都能補傳正確的 frame
#   3. 編譯 bap_devsim，用 Swift 的 ProtocolSelfTest 驗收 C 版裝置邏輯（CFirmwareSelfTests）
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="$ROOT/firmware/host_sim/build"

echo "== bap_proto 位元組範例"
cmake -S "$ROOT/firmware/components/bap_proto/test" -B "$BUILD/proto-test" -G Ninja >/dev/null
cmake --build "$BUILD/proto-test" >/dev/null
"$BUILD/proto-test/test_bap_proto"

echo "== bap_devsim + 協定自我測試"
cmake -S "$ROOT/firmware/host_sim" -B "$BUILD" -G Ninja >/dev/null
cmake --build "$BUILD" >/dev/null

echo "== frame 位置索引（分塊，ADR 0013）"
OFFSETS_TMP="$(mktemp -d)"
trap 'rm -rf "$OFFSETS_TMP"' EXIT
"$BUILD/test_offsets_small" "$OFFSETS_TMP/small" 2000
"$BUILD/test_offsets" "$OFFSETS_TMP/large" 1100000
rm -rf "$OFFSETS_TMP/large"  # 約 70 MB
cd "$ROOT/shared/BLEAudioKit"
BAP_DEVSIM="$BUILD/bap_devsim" swift test --filter 'CFirmwareSelfTests|GoldenVectorTests' 2>&1 | grep -E "error:|passed \(|failed \(|Executed .* tests" | sort -u
