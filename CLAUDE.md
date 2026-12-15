# CLAUDE.md

## 專案性質
個人技術學習專案。目標是驗證「ESP32-S3 收音 → Opus → BLE → iPhone」這條路可不可行。
**不得**加入任何公司專案名稱、公司程式碼、API 網址、規格文件或會議錄音。

## 硬體
- 板子：Waveshare **ESP32-S3-Touch-ePaper-1.54**（觸控版只有一個版本）
- SoC：ESP32-S3-PICO-1-N8R8（8MB Flash / 8MB PSRAM），Xtensa LX7 雙核 240MHz
- 音訊 codec：**ES8311**（I2S），板載麥克風與喇叭接頭
- 觸控：**FT6336**（I2C）
- 螢幕：1.54 吋黑白電子紙 200×200，全刷約 2s、局刷約 0.3s
- 其他：PCF85063 RTC、SHTC3 溫濕度、TF 卡槽（FAT32）、MX1.25 鋰電池接頭
- 燒錄：Type-C；按住 BOOT 再上電進下載模式
- 詳細腳位見 `docs/hardware/board.md`（待從官方範例確認）

## 開發框架
- 韌體：**ESP-IDF**（版本待定，記錄於 docs/decisions）
- BLE：NimBLE
- iOS / Mac：Swift + CoreBluetooth

## 規則
- `reference/` 是官方範例，**只讀參考，不要修改**；要用的程式碼複製到 `firmware/` 再改。
- 官方範例要用**觸控版**的設定（repo 1.2.0 版起支援）。
- 腳位、暫存器設定一律以官方範例或電路圖為準，不要憑記憶猜。不確定時先查 `reference/`。
- 每個技術決策寫一份 `docs/decisions/NNNN-標題.md`。
- 錄音檔只放 `recordings/`，不進版控。

## 目前進度
見 `docs/plan.md`。目前在：E2 收音、E3 Opus 已通過；E4 只剩通話測試（延後）。E1 剩 RTC 斷電保持、E1.6 剩電池驗證（都延後）。E1.7 配對與加密（ADR 0012）已完成，剩第二支手機、iOS 設定移除配件、加密下自我測試。E7 App 轉文字與摘要（ADR 0016）：P1 轉文字、P2 摘要已在 Mac 完成（`NotesKit`、`tools/notes-cli`）；P3 App 程式完成、模擬器 UI 測過，剩 iPhone 實測（模擬器沒有 SpeechTranscriber）。P4 研究（Apple 裝置上模型摘要、OpenAI 辨識）已做，結論是流程不變（ADR 0016 後續驗證）。P5 裝置上摘要草稿（ADR 0018）：App 程式完成、Duo 模擬器測過、Duo 實機錄音與摘要正常，剩速度、發熱、背景。P6 裝置上翻譯（ADR 0019）：App 程式完成、Duo 模擬器測過畫面、Mac CLI 實測（51 分鐘 17.8 秒），剩 iPhone 實機。E5 斷線補傳程式已有（F3–F5），剩板子走遠再回來的驗收。E8 Android 版（ADR 0021）：開發環境裝好，A1 骨架在模擬器跑起來，A1–A3 完成（`:core` 協定、虛擬裝置、接收邏輯 `RxEngine`；錄音清單、播放、匯出 m4a、診斷在模擬器測過）；A4 BLE 程式完成（`GattLink`、配對、前景服務、自我測試，`:core` 103 項測試），剩手機 + mac-sim、手機 + 板子實測；A5 的 Claude 摘要、設定頁、詳細頁完成（模擬器測過），轉文字完成（ML Kit 串流模式；模擬器實測中文 TED 演講 CER 7.6%，iOS 4.2%）；A6 的翻譯（ML Kit）完成（模擬器測過），草稿程式完成（Gemini Nano 待手機測）。
