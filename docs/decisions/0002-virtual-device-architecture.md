# 0002 虛擬裝置與傳輸層抽象架構

- 日期：2026-11-06
- 狀態：採用（2026-11-06 P0 完成：`shared/BLEAudioKit`，15 個單元測試通過；iOS 模擬器連虛擬裝置收包 0 遺失）

## 背景
板子尚未到貨，但想先把錄音控制、即時串流、檔案傳輸、補傳等功能在 App 端做完並可測試。
iOS 模擬器沒有藍牙，無法用 BLE 連 mac-sim；同一台 Mac 也無法同時當 central 連自己的 peripheral。
E0.5 的 mac-sim 與 iOS App 共用 `Protocol.swift`，但裝置邏輯寫死在 mac-sim 的 CBPeripheralManager 程式裡。

## 選項
1. 只用 mac-sim + iPhone 實機開發：每次改動都要上實機，無法自動化測試。
2. 每個平台各寫一份假裝置：邏輯分岔，之後很難保證和韌體行為一致。
3. **共用套件 + 傳輸層抽象**：裝置邏輯寫一次（`VirtualDevice`），外面依環境套不同傳輸層。

## 決定
採用選項 3：
- 新增共用 Swift 套件 `shared/BLEAudioKit`，內含：協定編解碼、統計、`DeviceLink` 介面、`VirtualDevice`（狀態機、模擬儲存、串流、畫面模型）、`LoopbackLink`。
- `DeviceLink`：App 對裝置的唯一介面（送指令、收音訊 / 狀態 / 檔案資料、連線事件）。實作有：
  - `LoopbackLink`：記憶體內直連 `VirtualDevice`，給 iOS 模擬器與單元測試。
  - `BLELink`：CoreBluetooth central，給 iPhone 實機連 mac-sim 或 ESP32。
- mac-sim 改為「`VirtualDevice` + CBPeripheralManager 轉接」。
- ESP32 韌體依 `docs/research/ble-gatt.md` 實作同一份協定；App 的協定自我測試（F8）作為一致性驗收。

## 影響
- App 大部分功能可在 iOS 模擬器與 `swift test` 開發、測試，不依賴實機。
- 協定規格成為 App、mac-sim、韌體三方的合約，任何改動要先改 `ble-gatt.md`。
- 原 `mac-sim/Sources/MacSim/Protocol.swift` 與 `ios/BLEAudioRx/StatsTracker.swift` 已搬進套件；iOS 的 `BLEManager` 拆成套件內的 `BLELink` 與 App 的 `RxController`。
- P2 起 `VirtualDevice` 實作協定 v0.2：錄音狀態機、PWR 鍵 / 觸控、LED 與畫面模型（`DeviceUI`）、Opus 串流；檔案讀取、補傳、故障注入在 P3 / P4 加入。
- `VirtualDevice` 的行為不等於真實硬體（無線干擾、時序、耗電），背景 / 通話等情境仍需在實機重測（P5）。
