# BLEAudioKit

mac-sim、iOS App 與單元測試共用的 Swift 套件。架構見 `docs/decisions/0002-virtual-device-architecture.md`。

| 檔案 | 內容 |
|---|---|
| `Protocol.swift` | GATT UUID、最小 MTU |
| `ProtocolV2.swift` | 協定 v0.2：Control 指令、Status 訊息、Audio / File 封包、`.baf` header、CRC32（規格：`docs/research/ble-gatt.md`） |
| `StatsTracker.swift` | 依 (session, seq) 統計收到的 frame、遺失、重複、亂序 |
| `Audio.swift` | 音訊來源（合成訊號 / 音檔）、AudioToolbox Opus 編解碼、WAV / m4a 匯出（ADR 0005） |
| `BAF.swift` | `.baf` 錄音檔讀寫；`BAFWriter` 以 seq 對齊、缺的 frame 寫 len = 0 |
| `Resend.swift` | `FrameAssembler`（frame 依 seq 放回原位）與 `ResendClient`（缺口補傳，F4，ADR 0006） |
| `FileSyncClient.swift` | 裝置 → App 檔案同步：列檔、續傳、缺塊立刻重讀、CRC、確認後刪除（F5） |
| `SelfTest.swift` | `ProtocolSelfTest`：依 ble-gatt.md 逐條驗收連線中的裝置（22 項，F8，ADR 0007）；與傳輸無關，App 與 `SelfTestTests` 共用 |
| `DeviceUI.swift` | 裝置畫面 / LED 模型與電子紙刷新策略（device-ux.md） |
| `DeviceLink.swift` | App 對裝置的介面與連線狀態 |
| `BLELink.swift` | CoreBluetooth central 實作（重連、狀態還原） |
| `LoopbackLink.swift` | 記憶體內直連虛擬裝置（iOS 模擬器、測試） |
| `VirtualDevice.swift` | 與傳輸無關的裝置邏輯（協定 v0.2）：錄音狀態機、PWR 短按 / 長按、觸控標記、Control 回應、Opus 串流與背壓、檔案傳輸、補傳、故障注入（setFault）；韌體要實作相同行為（故障注入除外） |

```sh
swift test
```

跨語言測試（ADR 0008）：
- `GoldenVectorTests`：產生並檢查 `firmware/components/bap_proto/test/vectors.txt`（韌體 C 測試、Android `:core` 的 Kotlin 測試都逐 byte 比對）。
- `CFirmwareSelfTests`：用 `firmware/host_sim` 的 `bap_devsim` 對 C 版裝置邏輯跑 `ProtocolSelfTest`；沒有先編譯就略過（`firmware/host_sim/run-tests.sh`）。
