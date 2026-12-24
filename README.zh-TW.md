# esp32-ble-audio-lab

[English](README.md)

個人技術學習專案：在 Waveshare ESP32-S3-Touch-ePaper-1.54 上練習收音、Opus 壓縮、
BLE 串流到 iPhone / Mac，以及斷線時用 SD 卡補傳。

這是通用實驗，不含任何公司專案的程式碼、規格、API 或錄音。

## 結構
| 路徑 | 內容 |
|---|---|
| `docs/hardware/` | 板子規格、腳位、注意事項 |
| `docs/research/` | 各主題研究筆記 |
| `docs/decisions/` | 技術決策紀錄（ADR） |
| `docs/plan.md` | 實驗清單與驗收條件 |
| `firmware/` | ESP-IDF 專案 |
| `ios/` | iOS BLE 接收端原型 |
| `android/` | Android 版「耳語」（Kotlin + Compose，ADR 0021） |
| `mac-sim/` | Mac 模擬裝置（CBPeripheralManager） |
| `shared/BLEAudioKit/` | 共用 Swift 套件：協定、統計、傳輸層抽象、虛擬裝置 |
| `scripts/` | 工具腳本 |
| `reference/` | 官方範例（不 commit，用腳本抓） |
| `recordings/` | 測試錄音（不 commit） |

## 開始
```sh
./scripts/fetch-reference.sh   # 抓 Waveshare 官方範例（編譯韌體前必做：電子紙波形表在建置時從這裡抽出）
```
沒有板子也能玩：iOS 模擬器會用虛擬裝置，見 `ios/README.md`。

## 授權
原創部分採 Apache-2.0（`LICENSE`）；第三方程式碼見 `THIRD_PARTY_NOTICES.md`。
