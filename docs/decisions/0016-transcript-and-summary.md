# 0016 App 端轉文字與摘要

- 日期：2026-11-17
- 狀態：採用（2026-11-17 定案；P1 轉文字、P2 摘要已在 Mac 上完成；P3 App 已實作、待 iPhone 實測，見 `docs/plan.md` E7）

## 背景
App 已經能收錄音、存 `.baf`（Opus 正本，ADR 0005）、播放、分享 m4a、顯示標記，但只能「聽」。想加兩個功能：
1. 把錄音轉成文字（逐字稿）。
2. 用 AI 把逐字稿整理成摘要。

服務比較見 `docs/research/stt-summary-apis.md`：Claude API 不收音訊；Apple `SpeechTranscriber` 在裝置上、免費；OpenAI 有轉錄模型可當備案。

## 選項
### A. 語音辨識
1. **Apple `SpeechAnalyzer` + `SpeechTranscriber`**（iOS 26 / macOS 26 起）：裝置上、免費、長音訊、每段有時間戳。App 最低版本要從 iOS 18 提高到 26。
2. Apple `SFSpeechRecognizer`（舊 API）：iOS 18 可用，但裝置上辨識每次約 1 分鐘上限，長錄音要切段。
3. OpenAI `gpt-transcribe`：要上傳音訊、要金鑰、要錢。

### B. 什麼時候轉
1. **錄完才轉**（錄音結束自動，或按按鈕）：直接讀 `.baf`，從裝置同步來的檔也能轉；不用處理即時串流的缺口與補傳。
2. 邊錄邊轉：即時看到文字，但要處理掉包、補傳晚到、斷線。
3. 兩者都做。

### C. 摘要格式
1. **固定欄位**：標題、重點、待辦、決議；標記當分段。用 structured outputs 回 JSON，App 原生顯示。
2. 一段短文。
3. 自訂提示詞。

### D. API 金鑰
1. **App 設定頁貼上、存 Keychain**：不進版控、不在 App 檔案裡。
2. 編譯時塞入（git-ignored `.xcconfig`）：金鑰會被包進 App 檔案。

## 決定
使用者 2026-11-17 選：**A1、B1、C1、D1**。

### 架構
- **新 target `NotesKit`**（放在 `shared/BLEAudioKit` 套件裡，依賴 `BLEAudioKit`）。只有 `NotesKit` 標 iOS 26 / macOS 26，`BLEAudioKit` 維持原本的最低版本，`mac-sim` 等工具不受影響。
  - `Transcript`：`[Segment(start, end, text)]` + 語言、辨識引擎、建立時間。
  - `Transcriber`：`.baf` → `OpusDecoder` → `AVAudioPCMBuffer` → `SpeechAnalyzer`。語言先固定 zh-TW；`supportedLocales` 沒有就報錯（不默默改用別的語言）。
  - `Summary`：`title`、`keyPoints`、`todos`、`decisions`、`model`、建立時間。
  - `Summarizer`：呼叫 Claude Messages API。Swift **沒有官方 Anthropic SDK**，所以用 `URLSession` 打 REST（`POST /v1/messages`）。
    - 模型 `claude-sonnet-5-5`；`output_config.format` 給 JSON schema；`fallbacks: "default"`（beta `server-side-fallback-2026-07-01`），被安全分類器拒絕時伺服器自動換模型。
    - 送出內容：逐字稿（每句前面加時間）＋標記位置（`[標記 1 @ 03:12]`）；要求用繁體中文、依標記分段。
- **Mac 先測**（使用者規則：先電腦後手機）：`swift test` 測格式與解析；`tools/notes-cli` 對 `recordings/` 的 `.baf` 跑「轉文字 → 摘要」。
- **App**：
  - 新的錄音詳細頁：播放、標記、逐字稿（點一句從那裡播放）、摘要。
  - 錄音結束（`onFinish`）後自動轉文字；摘要要按按鈕才產生（會花錢、要網路）。
  - 設定頁：貼 API key（Keychain）、測試連線。
- **檔案**：放在 `.baf` 旁邊，`<名稱>.transcript.json`、`<名稱>.summary.json`。
  - `RecordingStore.reload` 目前把所有 `.json` 當成 `RecordingMeta` 解碼：要改成只讀錄音中繼資料，排除這兩種。
  - 刪除錄音、合併重複（`RecordingMerge.duplicates`）時一起刪。
  - 從裝置同步回來取代即時版時，逐字稿要重轉（內容可能多了補回的段落）。

## 影響
- App 最低版本 iOS 18 → **iOS 26**（測試機 iPhone 14 Pro 支援）。AccessorySetupKit 等現有功能不受影響。
- 摘要會把逐字稿送到 Anthropic；只用自己的聲音或公開素材測（CLAUDE.md：不放公司會議錄音）。
- 每次摘要約 US$0.05（一小時錄音、Sonnet 5.5，估計）。
- 待驗證：zh-TW 是否在 `SpeechTranscriber.supportedLocales`、模型能否下載；中英夾雜的辨識品質（跟 E2 一樣用 `tools/asr-cer.py` 比）。
- 之後（不在這次範圍）：邊錄邊轉、跨錄音搜尋、OpenAI 轉錄當備案、說話者標示、自訂提示詞。

## 後續驗證（2026-11-18）
細節見 `docs/research/stt-summary-apis.md` §1.1、§2.1，評分清單在 `recordings/e-stage/ted/rubric.md`（不進版控）。
- **A1（Apple 辨識）維持**：zh-TW 已支援。人工參考稿（TED中文 台灣講者 10 分鐘）字錯率 Apple 4.2%、OpenAI `gpt-transcribe` 3.3%（每小時約 US$0.27）。Claude 用 Apple 辨識稿摘要得 10 / 10，用人工稿 9.6，**辨識錯字不影響摘要**，所以不加 OpenAI。
- **摘要維持 Claude**；Apple 裝置上模型（Foundation Models）評估後不採用：
  - 上下文小：iOS 26 約 4,096 tokens（macOS 27 實測 8,192），長錄音要分段再合併；iOS 27 另有 Private Cloud Compute 約 32K（未測）。
  - 品質：同一場演講 2–7 / 10 分（依設定），實際流程（Apple 辨識稿）約 4 分；會把例子歸錯、編出演講沒有的決議。
  - 預設安全過濾會擋談情緒勒索等正常內容；寬鬆過濾（`permissiveContentTransformations`）只在純文字輸出有效。
  - 程式留著當實驗用：`NotesKit/AppleSummarizer.swift`、`notes-cli summarize --engine apple [--permissive] [--chunk] [--points]`。
  - 2026-11-19 以「免費離線草稿」接進 App，跟 Claude 摘要並存，見 ADR 0018。
