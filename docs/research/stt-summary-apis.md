# App 端語音辨識與摘要：服務比較

- 日期：2026-11-17
- 目的：App 收到錄音後，加上「語音轉文字」與「摘要」兩個功能。語音辨識先用 Apple 內建，另外查 Claude 與 OpenAI API 能不能做、多少錢、品質如何。
- **價格以 2026-11-17 官方價目頁為準**（來源見文末），之後可能變動。品質沒有實測，下面只寫已知特性。
- 測試只用自己的聲音或公開素材；不得用公司會議錄音（CLAUDE.md）。

## 結論
1. **Claude API 不能直接收音訊**，只能做摘要；語音轉文字要另外處理。
2. 建議流程：**Apple `SpeechTranscriber`（裝置上、免費）→ 文字 → Claude 摘要**。Apple 辨識不夠準時，再加 OpenAI `gpt-transcribe` 當備案。
3. 一小時錄音的成本：辨識用 Apple 是 0，用 OpenAI 約 US$0.18–0.27；摘要約 US$0.003–0.10（看模型）。**錢主要花在辨識，不是摘要。**

## 1. 語音轉文字
| 選項 | 價格 | 串流 | 講者分離 | 備註 |
|---|---|---|---|---|
| Apple `SpeechAnalyzer` + `SpeechTranscriber`（iOS 26 / macOS 26 起） | 免費 | 有 | 沒有 | 在裝置上辨識、可離線、音訊不離開手機。上市時支援語言有「Chinese」，**沒查到明確寫 zh-TW**；執行時要查 `SpeechTranscriber.supportedLocales`，並實際 `downloadAndInstall()` 一次（論壇有「列為支援但模型下載失敗」的案例）。不支援時改用 `DictationTranscriber`。 |
| OpenAI `gpt-transcribe` | US$0.0045 / 分 | 無（檔案） | 無 | 最新的檔案辨識模型，看起來是預設選擇。 |
| OpenAI `gpt-4o-mini-transcribe` | US$0.003 / 分 | 無（檔案） | 無 | 最便宜。 |
| OpenAI `gpt-4o-transcribe` | US$0.006 / 分 | 無（檔案） | 無 | |
| OpenAI `gpt-4o-transcribe-diarize` | US$0.006 / 分 | 無（檔案） | **有** | 會標出誰在說話，適合多人對話。 |
| OpenAI `whisper-1` | US$0.006 / 分 | 無（檔案） | 無 | 舊模型。二手資料（CostBench）說已在 2026-08-26 公告棄用、2027-02-26 移除；官方價目頁沒寫。**新程式不要用。** |
| OpenAI `gpt-live-transcribe` / `gpt-realtime-whisper` | US$0.017 / 分 | **有** | 無 | 邊講邊出字。 |
| Claude API | — | — | — | **不支援音訊輸入。** 官方價目頁沒有任何音訊價格；SDK 上還有開著的「Messages API 支援音訊輸入」功能請求。Claude App 的語音模式是消費者功能，不是 API。 |

### 跟本專案的接法
- 韌體送的是 Opus frame（ADR 0008，16 kHz）。App 已能解碼成 PCM：
  - Apple：PCM 直接餵 `SpeechAnalyzer`（`AnalyzerInput` 吃 `AVAudioPCMBuffer`），不用存檔。可以邊收 BLE 邊辨識。
  - OpenAI 檔案模型：要先包成檔案（App 已有匯出 m4a 的功能）再上傳。
- E2 的真人測試是主觀判定，Podcast 用本機 whisper；Apple `SpeechTranscriber` 還沒測，要補一次同素材比較。

## 2. 摘要
價格是每百萬 token（輸入 / 輸出）。一小時中文估計：輸入約 2 萬 token、輸出約 1 千 token（語速不同會差很多）。

| 模型 | 價格（輸入 / 輸出） | 一小時估計 |
|---|---|---|
| Claude Haiku 5.5 | US$0.10 / 0.50 | 約 US$0.003 |
| Claude Sonnet 5.5 | US$2 / 10 | 約 US$0.05 |
| Claude Opus 5.5 | US$4 / 20 | 約 US$0.10 |
| OpenAI gpt-6-luna（最小一級） | US$0.10 / 0.50 | 約 US$0.003 |
| OpenAI gpt-6.1-terra | US$1 / 5 | 約 US$0.025 |
| OpenAI gpt-6.1-sol | US$2 / 10 | 約 US$0.05 |

- 兩家都有 Batch API，打 5 折，適合不急著看的摘要。
- Claude 可用 structured outputs（`output_config.format`）直接回 JSON（例如 `{重點, 待辦, 決議}`），App 直接顯示。
- 沒找到中文摘要的獨立評測。**決定前拿 5–10 段自己的錄音，每個候選模型各跑一次比較。**

## 3. 注意事項
- **API 金鑰不要寫死在 App 裡**（可以被反編譯取出）。個人實驗：App 設定頁手動輸入、存 Keychain。要給別人用就要有後端代理。
- **隱私**：Apple 辨識資料不離開手機；送 OpenAI / Claude 就是上傳到雲端。兩家 API 依各自的政策預設不拿 API 資料訓練（正式使用前再確認條款）。
- 依「先電腦後手機」：先在 Mac 上用 `recordings/` 的檔案跑通「辨識 → 摘要」，再搬到 iPhone。`SpeechAnalyzer` 在 macOS 26 也有。

## 待驗證
- [ ] `SpeechTranscriber.supportedLocales` 有沒有 zh-TW；裝置上模型能否下載成功
- [ ] Apple vs `gpt-transcribe` 在同一段錄音的錯字率（沿用 `tools/asr-cer.py`）
- [ ] 中英夾雜、台語夾雜的表現
- [ ] 摘要模型比較（Haiku 5.5 / Sonnet 5.5 / OpenAI 同級）
- [ ] 選定後寫 ADR

## 來源
- [OpenAI API pricing](https://developers.openai.com/api/docs/pricing)
- [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing)
- [CostBench – Whisper 棄用說明（二手）](https://costbench.com/software/ai-transcription-apis/openai-whisper/)
- [Claude 音訊輸入功能請求](https://claudeissues.com/issue/73566-feature-allow-claude-to-hear-and-process-audio)
- [Vomo – Can Claude transcribe audio](https://vomo.ai/guide/can-claude-ai-transcribe-audio)
- [Addpipe – SpeechAnalyzer API](https://blog.addpipe.com/apple-speechanalyzer-api/)
- [iOS 26 SpeechAnalyzer guide](https://antongubarenko.substack.com/p/ios-26-speechanalyzer-guide)
- [Apple 論壇 – SpeechAnalyzer asset not found](https://developer.apple.com/forums/thread/797835)
