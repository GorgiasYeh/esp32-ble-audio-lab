# MacRx：Mac 當接收端（無人值守測試）

Mac 用 CoreBluetooth 當 central 連板子，收即時串流、統計 seq 缺口。決策見 `docs/decisions/0013-test-automation.md`。

```bash
./run.sh stream --minutes 30 --start     # 連上 → 開始錄音 → 30 分後停止 → 印統計
./run.sh stream                          # 只收（板子用 PWR 開始），Ctrl-C 結束
swift run -c release MacRx decode in.baf out.wav
```

- 輸出：`recordings/mac-rx/rx-mac-*.csv`（欄位同 App 的 `Documents/logs/rx-*.csv`，`app_state` = `mac`）與每段 `mac-S<session>.baf`。
- 結束碼：0 = 沒有缺口、3 = 有缺口。
- 板子同時只服務一個 central：iPhone App 要先斷開。
- 連線要加密（ADR 0012）：Mac 第一次連要在板子可配對時配對（出廠，或資訊頁 → 連線設定 → 配對新手機），Mac 與板子都確認數字；或燒 `BAP_BLE_SECURITY=n` 的韌體。
- 為什麼包成 `.app`：見 `mac-sim/run.sh` 的說明（藍牙權限算在負責的程式身上）。

搭配 `tools/serial-log.py` 記板子 log、送串口測試指令（`rec start`、`bitrate 16000`、`wav on`、`status`、`power`…）。
