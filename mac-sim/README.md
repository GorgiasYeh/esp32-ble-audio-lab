# mac-sim

在 Mac 上用 `CBPeripheralManager` 模擬 ESP32 BLE 音訊裝置。裝置行為在共用套件 `shared/BLEAudioKit` 的 `VirtualDevice`，這裡只做 BLE 轉接（見 ADR 0002）。協定見 `docs/research/ble-gatt.md`。

## 執行
```sh
./run.sh              # 等 iPhone 寫 Control 0x01 才開始推封包
./run.sh --autostart  # 有人訂閱 Audio 就自動開始（用 LightBlue 等工具測時方便）
```
Ctrl-C 結束。第一次執行 macOS 會詢問藍牙權限，請允許。

`run.sh` 會把執行檔包成 `.build/MacSim.app` 再用 `open` 啟動。原因：macOS TCC 把藍牙權限算在「負責的父程式」（Terminal、IDE）上，直接跑 `swift run` 可能因父程式沒有 `NSBluetoothAlwaysUsageDescription` 被系統終止（crash report 會寫 `namespace: TCC`）。

## 行為
- 廣播名稱 `BLEAudioSim`，service `1C4854DF-…`。
- 收到 0x01：seq 歸零，每 20ms 推一個 70 bytes 封包（10 bytes header + 60 bytes 假 payload）。
- 收到 0x02 或所有訂閱者離開：停止。
- `updateValue` 回傳 false（傳送佇列滿）時暫存，等 `peripheralManagerIsReady` 補送，**不跳 seq**；所以 iPhone 端看到的缺口是 BLE/系統造成的真缺口。暫存超過 3000 個（60 秒）才丟最舊的，並計入 `dropped`。
- 終端機每秒印 `seq / sent / pending / maxPending / queueFull / dropped / subs`。

## 檔案
| 檔案 | 內容 |
|---|---|
| `Sources/MacSim/Simulator.swift` | 把共用套件的 `VirtualDevice` 接到 CBPeripheralManager（GATT、廣播、訂閱轉接） |
| `Sources/MacSim/main.swift` | 進入點、Ctrl-C 處理 |
| `Info.plist` | 藍牙權限說明，編譯時嵌入執行檔 |
| `run.sh` | 編譯、包 .app、啟動 |
