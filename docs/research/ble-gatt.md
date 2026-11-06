# BLE GATT 協定（草稿 v0.1）

## 原則
- 音訊當作**資料**走自訂 GATT，不做成 HFP / 藍牙麥克風，避免通話時被系統接管。
- App 端只用 CoreBluetooth 收 bytes，不啟用錄音的 AVAudioSession。
- 所有多位元組欄位一律 **little-endian**（ESP32 與 Apple 平台原生位元組序）。

## Service
| 名稱 | UUID | 備註 |
|---|---|---|
| Audio Service | `1C4854DF-5173-4C5C-A90E-9CE03FB69429` | 放在廣播封包裡，App 以此過濾掃描 |

## Characteristics
| 名稱 | UUID | 屬性 | 內容 |
|---|---|---|---|
| Audio | `E01BC75C-CFE0-4002-86A1-CB3443FE13AC` | Notify | 音訊封包 |
| Control | `3ED2127A-8539-4300-94F5-2D99FCF1B173` | Write, Write Without Response | 開始 / 停止 / 要求補傳 |
| Status | `9AAA06BA-BAC7-4399-B21A-FE46726B4825` | Read, Notify | 錄音狀態、已送封包數（之後加電量、SD 積壓量） |

UUID 以 `uuidgen` 產生（2026-11-06）。程式端的單一來源是 `shared/BLEAudioKit/Sources/BLEAudioKit/Protocol.swift`（mac-sim、iOS App、測試共用）。

## Audio 封包格式
Header 固定 10 bytes，後接 payload。

| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | seq | uint32 | 封包序號，從 0 遞增；每次「開始」重設為 0 |
| 4 | timestamp | uint32 | 自「開始」起的毫秒數（E5 改為 RTC 時間，待定） |
| 8 | flags | uint8 | bit0=補傳封包、bit1=錄音段開始（seq=0 的那個封包會設） |
| 9 | len | uint8 | payload 長度（bytes） |
| 10 | payload | len bytes | 一個或多個 Opus frame |

E0.5 模擬器：每 20ms 一個封包、payload 60 bytes 假資料（24 kbps Opus 20ms frame 約 60 bytes），總長 70 bytes → 需 ATT MTU ≥ 73。
吞吐量 70 B × 50 /s = **3.5 KB/s**（payload 只算 3.0 KB/s）。

## Control 指令
| opcode | 參數 | 說明 |
|---|---|---|
| 0x01 | — | 開始錄音 / 串流（seq 歸零） |
| 0x02 | — | 停止 |
| 0x10 | from_seq u32, to_seq u32 | 要求補傳（E5 實作） |

## Status 格式（v0.1）
| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | state | uint8 | 0=閒置、1=串流中 |
| 1 | sent | uint32 | 本次已送出的封包數 |

## 待確認
- iOS 實際協商到的 MTU、連線間隔、是否支援 2M PHY（E0.5 App 會記錄 MTU）
- 一個 Notify 塞幾個 Opus frame 最划算
- 加密：LE Secure Connections 配對與 bonding
