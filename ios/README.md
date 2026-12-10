# ios — 耳語（BLEAudioRx）

App 顯示名稱「耳語」，icon 是電子紙波形（ADR 0020；icon 用 `tools/make-app-icon.swift` 產生）。

SwiftUI iPhone App（iOS 17+，協定 v0.2）：連線裝置、從 App 或裝置按鍵開始 / 標記 / 停止錄音、把即時串流存成 `.baf`、播放與匯出 m4a；另保留 E0.5 的收包統計與 log。

## 建置到 iPhone
1. 用 Xcode 開 `ios/BLEAudioRx.xcodeproj`。
2. Target **BLEAudioRx › Signing & Capabilities** 選你的 Team（免費 Apple ID 也可以）。若 bundle id `lab.esp32bleaudio.rx` 被佔用就改一個。
3. 接上 iPhone，選裝置，Run。第一次要在 iPhone「設定 › 一般 › VPN 與裝置管理」信任開發者，並允許藍牙權限。

## 在 iOS 模擬器測試
模擬器沒有藍牙，App 會預設用**虛擬裝置**（記憶體內的 `VirtualDevice`，行為與 mac-sim 相同）。「裝置」分頁最上方可切換虛擬裝置 / BLE，選擇會記住。
```sh
xcodebuild -project BLEAudioRx.xcodeproj -scheme BLEAudioRx -destination 'platform=iOS Simulator,name=iPhone 17' build
```
共用套件的單元測試：`cd ../shared/BLEAudioKit && swift test`

虛擬裝置面板（F9）：
- 200×200 虛擬電子紙：局刷 0.3 s、全刷 2 s（先黑後白），局刷會留殘影；局刷 10 次後全刷一次。
- **PWR**：按下 / 放開分開送給裝置，由裝置判斷短按（< 1 s 放開）與長按（按住滿 1.5 s）。短按開始、長按停止；待機時長按關機，關機時短按開機。
- **觸控螢幕**：錄音中加標記（間隔至少 1 s），待機時顯示資訊頁 10 s；資訊頁再點播放最近一段（ADR 0010）。
- **本機試聽**：同步後的錄音保留在虛擬裝置供試聽；播放中觸控左 / 中 / 右 = 上一段（較新）/ 暫停繼續 / 下一段（較舊），PWR 短按退出，播完自動接下一段。聲音由 App 解碼後播放（模擬器喇叭）。
- **LED**：錄音且連線恆亮、離線慢閃、長按快閃 3 下、標記閃一下。
- 音訊來源：語音範例（`Resources/demo-zh.wav`，由 `scripts/make-demo-wav.sh` 以 macOS TTS 產生）或合成訊號。
- 「模擬超出藍牙範圍」：App 斷線、裝置照錄，回來後自動重連。

## 設定
- `UIBackgroundModes = bluetooth-central`；**沒有**設定 AVAudioSession，也沒有 audio 背景模式。播放錄音用系統預設的 soloAmbient（靜音開關打開時不會出聲）。
- 開啟 CoreBluetooth 狀態還原（restore identifier），App 在背景被系統終止後可由 BLE 事件喚醒。
- 斷線後自動發出不會逾時的 `connect`，裝置回來就重連；連上後依序送 `getInfo` → `setTime` → `getStatus`（不會自動開始錄音）。
- 用 `CXCallObserver` 只「觀察」通話狀態寫進 log，不影響音訊路由。

## 分頁
- **裝置**：連線、虛擬裝置面板、裝置狀態（以裝置回報為準）、從 App 開始 / 標記 / 停止、本次接收的檔案。
- **錄音**：清單（時間、段號、長度、大小、標記位置、缺幾個 frame）、播放（解碼 Opus）、分享（轉 m4a）、左滑刪除。
- **診斷**：收包統計（以 frame 計）、MTU、斷線次數、App / 通話狀態、log 檔、前景保持螢幕常亮。

## 錄音檔
`Documents/recordings/S<段號>-YYYYMMDD-HHmmss.baf` + 同名 `.json`（段號、裝置時間、frame 數、遺失數、標記、是否完整、CRC32）。
格式見 `docs/research/ble-gatt.md`「裝置端檔案格式」；收不到的 frame 以 len = 0 佔位，播放時補靜音。

## Log 檔
`Documents/logs/rx-YYYYMMDD-HHmmss.csv`，每秒一行 `stat`，另有事件列（`connected`、`disconnected`、`gap`、`cmd`、`response`、`session_started`、`marker`、`file_closed`、`app_background`、`screen_locked`、`call_connected`…）。v0.2 起 `received` 是封包數、`lost` / `max_gap` 以 frame 計、`segments` 是看過的段數。

欄位：`time, elapsed_s, event, app_state, protected_data, call, received, lost, dup, out_of_order, gap_events, max_gap, segments, last_seq, kBps_1s, kBps_avg, mtu, detail`

取出方式：
- App 內「分享目前 log 檔」（AirDrop 到 Mac）。
- 「檔案」App › 我的 iPhone › BLE Audio Rx › logs。
- Mac Finder 側邊欄點 iPhone › 檔案 › BLE Audio Rx。

注意：App 在背景時計時器不一定會跑，`stat` 列是收到封包時順便寫的；**若 log 時間出現跳空，就代表那段時間沒收到封包**。`protected_data=0` 表示螢幕已鎖定（iPhone 需設密碼才有此訊號）。

## 檔案
| 檔案 | 內容 |
|---|---|
| `BLEAudioRx/RxController.swift` | 透過 `DeviceLink` 送指令、處理狀態 / 事件、收包統計、寫 log、接虛擬裝置面板 |
| `BLEAudioRx/LiveRecorder.swift` | 即時串流存成 `.baf` + `.json` |
| `BLEAudioRx/RecordingStore.swift` | 錄音清單、播放、匯出 m4a |
| `BLEAudioRx/VirtualDevicePanel.swift` | 虛擬電子紙、LED、PWR 鍵與刷新模擬 |
| `BLEAudioRx/ContentView.swift`、`RecordingsView.swift` | 畫面 |
| `BLEAudioRx/StatsLogger.swift` | CSV log |
| `BLEAudioRx/Resources/demo-zh.wav` | 虛擬裝置的語音範例（TTS 產生） |
| `../shared/BLEAudioKit` | 共用套件：協定、統計、Opus、`.baf`、`DeviceLink`、`BLELink`、`LoopbackLink`、`VirtualDevice` |
