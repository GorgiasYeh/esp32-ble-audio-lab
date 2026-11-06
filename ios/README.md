# ios — BLE Audio Rx

SwiftUI iPhone App（iOS 17+）：掃描 → 連線 → 訂閱 Audio Notify → 寫 Control 0x01，統計收包狀況（E0.5）。

## 建置到 iPhone
1. 用 Xcode 開 `ios/BLEAudioRx.xcodeproj`。
2. Target **BLEAudioRx › Signing & Capabilities** 選你的 Team（免費 Apple ID 也可以）。若 bundle id `lab.esp32bleaudio.rx` 被佔用就改一個。
3. 接上 iPhone，選裝置，Run。第一次要在 iPhone「設定 › 一般 › VPN 與裝置管理」信任開發者，並允許藍牙權限。

## 在 iOS 模擬器測試
模擬器沒有藍牙，App 會預設用**虛擬裝置**（記憶體內的 `VirtualDevice`，行為與 mac-sim 相同）。畫面最上方「裝置來源」可切換虛擬裝置 / BLE，選擇會記住。
```sh
xcodebuild -project BLEAudioRx.xcodeproj -scheme BLEAudioRx -destination 'platform=iOS Simulator,name=iPhone 17' build
```
共用套件的單元測試：`cd ../shared/BLEAudioKit && swift test`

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
| `BLEAudioRx/RxController.swift` | 透過 `DeviceLink` 收包、統計、寫 log、通話/前後景事件、切換裝置來源 |
| `BLEAudioRx/StatsLogger.swift` | CSV log |
| `BLEAudioRx/ContentView.swift` | 畫面 |
| `../shared/BLEAudioKit` | 共用套件：協定、統計、`DeviceLink`、`BLELink`、`LoopbackLink`、`VirtualDevice` |
