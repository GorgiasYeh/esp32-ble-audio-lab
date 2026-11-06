# 0005 虛擬裝置音訊來源、Opus 編解碼與 App 存檔格式

- 日期：2026-11-06
- 狀態：採用

## 背景
P2 起虛擬裝置要送出真的 Opus frame（不再是假 bytes），App 要能存檔、播放、分享。
限制：App 不得啟用錄音用的 AVAudioSession（E0.5 的背景 / 鎖屏 / 通話驗證以此為前提）；CLAUDE.md 禁止使用公司或會議錄音。

## 選項
音訊來源：A 假 bytes、B 程式合成訊號、C 固定 WAV、D 麥克風即時收音。
Opus：Apple AudioToolbox 或 libopus。
App 存檔：Ogg Opus、CAF、原始 `.baf`、m4a。

## 決定
**音訊來源（三種並存，皆先產生 16 kHz 單聲道 PCM 再編成 Opus）**
- **B 合成訊號**：單元測試與自動驗收（P3 / P4）。每秒音高不同（例如第 n 秒 400 + 20n Hz），解碼後可推回位置，缺口、錯位、重複都能寫成斷言。
- **C 固定 WAV**：iOS 模擬器展示與手動測試（P2）。用 macOS `say` 合成自己寫的中文句子再轉 16 kHz，無版權與公司資料疑慮。
- **D 麥克風**：**只在 mac-sim**（macOS 不需 AVAudioSession），選用，P5 用 iPhone 實機連 mac-sim 演練。iOS App 內的虛擬裝置**不**收麥克風。
- A 假 bytes 隨 v0.1 一起移除。

**Opus**：用 AudioToolbox（`AVAudioConverter` + `kAudioFormatOpus`）。2026-11-06 macOS 實測 16 kHz、20 ms、24 kbps：每 frame 30–94 bytes、平均 62，解碼正常。2026-11-06 P2 於 iOS 模擬器確認可編碼與解碼；不需 libopus。

**App 存檔**
- 正本：裝置傳回的**原始 `.baf`**（與裝置 byte 一致，可用 CRC32 對帳；即時串流收到的也存成同格式）。
- App 內播放直接解碼 Opus。
- 「分享／匯出」時才轉 `.m4a`（AAC）。語音辨識、音質比對一律從 Opus 正本解碼，不用 m4a（避免二次有損）。

## 影響
- `VirtualDevice` 需要可抽換的音訊來源介面（合成 / WAV / 麥克風）與 Opus 編碼器。
- repo 需放一段自製的測試 WAV（小檔、16 kHz），或提供產生腳本；`recordings/` 仍不進版控。
- App 需 `.baf` 讀寫、Opus 解碼播放、m4a 匯出。
