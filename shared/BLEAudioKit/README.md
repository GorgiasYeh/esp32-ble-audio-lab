# BLEAudioKit

mac-sim、iOS App 與單元測試共用的 Swift 套件。架構見 `docs/decisions/0002-virtual-device-architecture.md`。

| 檔案 | 內容 |
|---|---|
| `Protocol.swift` | UUID、v0.1 Audio 封包與 Status 編解碼（E0.5，P2 後移除） |
| `ProtocolV2.swift` | 協定 v0.2：Control 指令、Status 訊息、Audio / File 封包、`.baf` header、CRC32（規格：`docs/research/ble-gatt.md`） |
| `StatsTracker.swift` | 依 seq 統計收包、遺失、重複、亂序 |
| `DeviceLink.swift` | App 對裝置的介面與連線狀態 |
| `BLELink.swift` | CoreBluetooth central 實作（重連、狀態還原） |
| `LoopbackLink.swift` | 記憶體內直連虛擬裝置（iOS 模擬器、測試） |
| `VirtualDevice.swift` | 與傳輸無關的裝置邏輯（Control、串流、背壓）；韌體要實作相同行為 |

```sh
swift test
```
