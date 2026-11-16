# mac-sim

在 Mac 上用 `CBPeripheralManager` 模擬 ESP32 BLE 音訊裝置。裝置行為在共用套件 `shared/BLEAudioKit` 的 `VirtualDevice`，這裡只做 BLE 轉接（見 ADR 0002）。協定見 `docs/research/ble-gatt.md`。

## 執行
```sh
./run.sh              # 等 App 送「開始錄音」
./run.sh --autostart  # 有人訂閱 Audio 就自動開始錄音（等同按一下 PWR；用 LightBlue 等工具測時方便）
./run.sh --wav ~/Desktop/demo.wav  # 音訊來源改用固定音檔（預設合成訊號）
./run.sh --no-security  # 不要求加密（只供跟配對無關的測試）
```
iPhone App 只用 AccessorySetupKit（ADR 0012）：mac-sim 開機（按 `p`）後，在 App「裝置」頁選 BLE →「新增裝置」，選擇器會找到它；預設要求加密，第一次連線 iPhone 與 Mac 都會跳出配對確認。
執行中直接按鍵（不用 Enter）操作裝置，等同 iOS 模擬器裡虛擬裝置面板的按鍵：

| 鍵 | 動作 |
|---|---|
| `p` | PWR 短按：開始錄音；關機時開機 |
| `l` | PWR 長按：停止錄音；待機時關機 |
| `t` | 觸控：錄音中加標記；待機時顯示資訊頁 |
| `s` | 印出裝置狀態（畫面、未同步段數、傳檔／補傳量、故障注入） |
| `h` | 說明 |

電子紙畫面與 LED 有變化時印一行，例如 `🖥  [● 錄音中 0 分・標記 1・離線（照錄）] BLE ✗ LED 慢閃（局刷）`。
`run.sh` 用 FIFO（`.build/macsim.keys`）把終端機按鍵轉給 .app 的 stdin；不在終端機執行時（例如背景）可用 `printf p > .build/macsim.keys` 送鍵。

Ctrl-C 結束。第一次執行 macOS 會詢問藍牙權限，請允許。

`run.sh` 會把執行檔包成 `.build/MacSim.app` 再用 `open` 啟動。原因：macOS TCC 把藍牙權限算在「負責的父程式」（Terminal、IDE）上，直接跑 `swift run` 可能因父程式沒有 `NSBluetoothAlwaysUsageDescription` 被系統終止（crash report 會寫 `namespace: TCC`）。

## 行為（協定 v0.3）
- 廣播名稱 `BLEAudioSim`，service `1C4854DF-…`；GATT 有 Audio、Control、Status、File（P3 起送檔案分塊）。P4 的補傳（resend）與故障注入的掉包、降速都可用。
- **關機與「隨機斷線」**：CoreBluetooth 周邊端無法主動中斷 central，改為停止廣播並移除 GATT service（故障斷線 0.5 秒後加回、開機時加回）。App 收到 Service Changed（`didModifyServices`）後失去訂閱、回到探索，再重新訂閱；BLE 連線本身沒有斷，所以 App 的「斷線次數」不會增加（ADR 0006）。iPhone 端行為待實機驗證。
- 裝置行為都在共用套件的 `VirtualDevice`：Control `startRecording` / `stopRecording` / `addMarker` / `setTime` / `getInfo` / `getStatus`，每個指令在 Status 回一則回應；開始 / 停止 / 標記時發出事件。
- 錄音時每 20 ms 從音訊來源（預設合成訊號，`--wav` 改用音檔）取 PCM，用 AudioToolbox 編成 24 kbps Opus，存在記憶體並即時推送（每包一個 frame，約 71 bytes）。
- iPhone 斷線時**照常錄音**（狀態以裝置為準）；重連後從目前的 frame 繼續送。
- `updateValue` 回傳 false（傳送佇列滿）時暫存，等 `peripheralManagerIsReady` 補送，**不跳 seq**；暫存超過 3000 個（60 秒）才丟最舊的，並計入 `dropped`。
- 終端機錄音中每秒印 `session / frames / markers / sent / pending / maxPending / queueFull / dropped / subs`。

## 檔案
| 檔案 | 內容 |
|---|---|
| `Sources/MacSim/Simulator.swift` | 把共用套件的 `VirtualDevice` 接到 CBPeripheralManager（GATT、廣播、訂閱轉接） |
| `Sources/MacSim/main.swift` | 進入點、Ctrl-C 處理、從 stdin 讀按鍵 |
| `Info.plist` | 藍牙權限說明，編譯時嵌入執行檔 |
| `run.sh` | 編譯、包 .app、啟動、把終端機按鍵轉進 FIFO |
