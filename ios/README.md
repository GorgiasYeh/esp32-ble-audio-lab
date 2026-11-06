# ios — BLE Audio Rx

SwiftUI iPhone App（iOS 17+）：掃描 → 連線 → 訂閱 Audio Notify → 寫 Control 0x01，統計收包狀況（E0.5）。

## 建置到 iPhone
1. 用 Xcode 開 `ios/BLEAudioRx.xcodeproj`。
2. Target **BLEAudioRx › Signing & Capabilities** 選你的 Team（免費 Apple ID 也可以）。若 bundle id `lab.esp32bleaudio.rx` 被佔用就改一個。
3. 接上 iPhone，選裝置，Run。第一次要在 iPhone「設定 › 一般 › VPN 與裝置管理」信任開發者，並允許藍牙權限。

模擬器沒有藍牙，只能確認可編譯：
```sh
xcodebuild -project BLEAudioRx.xcodeproj -scheme BLEAudioRx -destination 'generic/platform=iOS Simulator' build
```

## 設定
- `UIBackgroundModes = bluetooth-central`；**沒有**使用 AVAudioSession，也沒有 audio 背景模式。
- 開啟 CoreBluetooth 狀態還原（restore identifier），App 在背景被系統終止後可由 BLE 事件喚醒。
- 斷線後自動發出不會逾時的 `connect`，裝置回來就重連；重連後會再送 0x01（新的一段，seq 歸零）。
- 用 `CXCallObserver` 只「觀察」通話狀態寫進 log，不影響音訊路由。

## 畫面
收到封包數、遺失數（seq 缺口）、最大單次缺口、重複/亂序、段數、吞吐量（1 秒 / 平均，KB/s = 1000 bytes/s）、MTU（`maximumWriteValueLength(.withoutResponse) + 3`）、斷線次數、App 狀態、通話狀態、log 檔名。

## Log 檔
`Documents/logs/rx-YYYYMMDD-HHmmss.csv`，每秒一行 `stat`，另有事件列（`connected`、`disconnected`、`gap`、`app_background`、`screen_locked`、`call_connected`…）。

欄位：`time, elapsed_s, event, app_state, protected_data, call, received, lost, dup, out_of_order, gap_events, max_gap, segments, last_seq, kBps_1s, kBps_avg, mtu, detail`

取出方式：
- App 內「分享目前 log 檔」（AirDrop 到 Mac）。
- 「檔案」App › 我的 iPhone › BLE Audio Rx › logs。
- Mac Finder 側邊欄點 iPhone › 檔案 › BLE Audio Rx。

注意：App 在背景時計時器不一定會跑，`stat` 列是收到封包時順便寫的；**若 log 時間出現跳空，就代表那段時間沒收到封包**。`protected_data=0` 表示螢幕已鎖定（iPhone 需設密碼才有此訊號）。

## 檔案
| 檔案 | 內容 |
|---|---|
| `BLEAudioRx/BLEManager.swift` | CoreBluetooth central、重連、狀態還原、通話/前後景事件 |
| `BLEAudioRx/StatsTracker.swift` | seq 缺口 / 重複 / 亂序統計 |
| `BLEAudioRx/StatsLogger.swift` | CSV log |
| `BLEAudioRx/ContentView.swift` | 畫面 |
| `../mac-sim/Sources/MacSim/Protocol.swift` | 協定（與 mac-sim 共用） |
