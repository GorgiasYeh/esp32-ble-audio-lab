# App 端語音辨識與摘要：服務比較

- 日期：2026-11-17（2026-11-18 補 §1.1 OpenAI 字錯率實測、§2.1 Apple 內建模型、§3 Apple 翻譯）
- 目的：App 收到錄音後，加上「語音轉文字」與「摘要」兩個功能。語音辨識先用 Apple 內建，另外查 Claude 與 OpenAI API 能不能做、多少錢、品質如何。
- **價格以 2026-11-17 官方價目頁為準**（來源見文末），之後可能變動。品質沒有實測，下面只寫已知特性。
- 測試只用自己的聲音或公開素材；不得用公司會議錄音（CLAUDE.md）。

## 結論
1. **Claude API 不能直接收音訊**，只能做摘要；語音轉文字要另外處理。
2. 建議流程：**Apple `SpeechTranscriber`（裝置上、免費）→ 文字 → Claude 摘要**。Apple 辨識不夠準時，再加 OpenAI `gpt-transcribe` 當備案。
3. 一小時錄音的成本：辨識用 Apple 是 0，用 OpenAI 約 US$0.18–0.27；摘要約 US$0.003–0.10（看模型）。**錢主要花在辨識，不是摘要。**
4. **2026-11-18 實測後確認**（§1.1、§2.1）：
   - 辨識：人工參考稿（TED 演講）上 Apple 4.2%、OpenAI 3.3%。差距小，而且 **Claude 用 Apple 辨識稿摘要跟用人工稿一樣好**（10 vs 9.6 分），所以不需要付費辨識。
   - 摘要：Apple 裝置上模型（Foundation Models）免費、離線，但實際流程（Apple 辨識稿）只有約 4 / 10 分（Claude 10 分）；預設安全過濾還會擋正常內容。**不採用為主要摘要**，最多當離線草稿。
   - 最終流程不變：**Apple `SpeechTranscriber` → Claude Sonnet 摘要**。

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
- E2 的真人測試是主觀判定，Podcast 用本機 whisper；Apple `SpeechTranscriber` 的結果見 `docs/plan.md` E7 P1。

### 1.1 Apple vs OpenAI `gpt-transcribe` 字錯率（2026-11-18，Mac 實測）

**人工參考稿（最可信）**：TED中文 podcast〈你是否被情緒勒索了？〉（台灣講者、台灣國語、錄音室音質）。音檔從 TED中文 RSS（acast）下載，只取演講本身（70.6–697.4 秒，10.4 分鐘，去掉主持人片頭片尾）；參考答案 = TED 網站的繁體文字稿（2,458 字，人工整理：保留「那、就是、然後」，去掉部分「啊、哦」，加標點）。檔案在 `recordings/e-stage/ted/`（不進版控）。
| 辨識器 | CER | 替換 | 刪除 | 插入 | 備註 |
|---|---|---|---|---|---|
| Apple `SpeechTranscriber` | 4.2% | 65 | 8 | 30 | 6.9 秒轉完；插入多半是文字稿刪掉的「啊、哦」 |
| OpenAI `gpt-transcribe` | **3.3%** | 15 | 51 | 16 | 14 秒，約 US$0.047；有標點 |
| Android ML Kit GenAI 語音（Basic，2026-12-15 模擬器） | 7.6% | 141 | 12 | 35 | 79 秒（8 倍速送音）；ADR 0021 |
| 本機 whisper large-v3-turbo | 87.3% | 175 | 1967 | 4 | 輸出簡體，約 1 分鐘後開始只剩「對、他、買」的重複幻覺，等於失敗 |

- 乾淨音質下 **Apple 和 OpenAI 都很準，只差 0.9 個百分點**。
- **真正的錯字（替換）Apple 是 OpenAI 的 4 倍**（65 vs 15）；OpenAI 的刪除較多，大多是把重複、口頭語省掉（跟人工文字稿的整理方式接近）。
- 對摘要來說，4% 的錯字 Claude 可以依上下文修正；差別主要在逐字稿給人直接讀時。

**下面是板子錄音的比較（沒有人工參考稿）**：
素材：E2 的公開 podcast 3 分鐘片段（原始音檔）＋ 板子錄的三個 Opus 版本。OpenAI 用 `gpt-transcribe`、`language=zh`，4 個檔共 12.3 分鐘，約 US$0.055；每檔 8–17 秒回來。工具：`tools/asr-cer.py`（`.txt` 模式）。

**還沒有人工校對的參考稿**，所以用三個辨識器各自辨識原始音檔的結果輪流當參考答案：
| 錄音 | 參考 = whisper（Apple、OpenAI 都不偏袒） | | | 參考 = OpenAI | | 參考 = Apple | |
|---|---|---|---|---|---|---|---|
| | whisper | Apple | OpenAI | Apple | OpenAI | Apple | OpenAI |
| 原始音檔 | — | 14.7% | **10.0%** | 12.6% | — | — | 12.1% |
| Opus 16 kbps（S33） | 37.7% | 29.4% | **25.4%** | 26.6% | 20.6% | 22.8% | 26.8% |
| Opus 24 kbps（S38） | 54.9% | 26.4% | **20.7%** | 24.5% | 14.8% | 20.5% | 21.8% |
| Opus 32 kbps（S37） | 31.7% | 18.3% | **17.5%** | 17.4% | 11.3% | 12.4% | 19.4% |

- **每個辨識器拿自己當參考時都最好看**（Apple 參考下 Apple 贏、OpenAI 參考下 OpenAI 贏），所以只看「whisper 當參考」這欄比較公平：**OpenAI 比 Apple 好約 1–6 個百分點**。差距不大。
- 原始音檔上，OpenAI 跟 whisper 最接近（10%），Apple 跟另外兩個都差 12–15%。
- OpenAI 的好處：**有標點**（逗號、句號）、外文名稱較準（Sangiovese、Montalcino 正確；Apple 是 Centravasion、Montachino）。
- 三個 Opus 錄音不管哪個辨識器都有 100 字以上的**刪除**：板子錄音本身有小聲、聽不清的段落，不是辨識器的問題。
- whisper 的參考稿少了片段開頭幾個字，三者都受同樣影響。
- 人工參考稿草稿：`recordings/e-stage/podcast-clip-3min.ref.md`（從 OpenAI 結果開始，要邊聽邊改；不進版控）。**草稿來自 OpenAI，沒改乾淨的話會偏向 OpenAI。**
- 結論：OpenAI 略準（人工參考稿 3.3% vs 4.2%；替換錯誤少很多）、有標點，但一小時約 US$0.27；Apple 免費、離線，錯字摘要時 Claude 大多能依上下文修正。**維持 Apple 為預設**，OpenAI 當備案（逐字稿要給人直接讀、或外文名詞多時）。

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

### 2.1 Apple 內建模型（Foundation Models）
2026-11-18 補查與 Mac 實測。

**框架與上下文大小**
| 模型 | 系統 | 上下文（tokens，輸入＋輸出共用） | 資料去哪 | 備註 |
|---|---|---|---|---|
| 裝置上模型（`SystemLanguageModel`） | iOS 26 / macOS 26 起 | **4,096**（Apple WWDC26 Lab 的說法） | 不離開裝置 | 要支援 Apple Intelligence 的裝置（iPhone 15 Pro 以後）、打開 Apple Intelligence、模型下載完成。約 3B 參數。 |
| 同上，較新系統 | iOS 27 / macOS 27 | 二手資料說較新裝置 8,192；**本機 macOS 27.2.1 實測 `contextSize` = 8192** | 不離開裝置 | Apple 文件沒寫明「依裝置不同」，以執行時讀到的值為準。 |
| Private Cloud Compute 模型（`PrivateCloudComputeLanguageModel`） | iOS 27 / macOS 27 起 | 約 32K（32,768；推理 token 也算在內） | 送到 Apple 的私有雲 | 一小時逐字稿大概一次放得下（未實測）。要網路，NotesKit 最低版本要升到 27。 |

- iOS 26.4 / macOS 26.4 起有 `contextSize` 與 `tokenCount(for:)`，可以執行時量，不用寫死。
- guided generation（`@Generable` / `@Guide`）回傳 Swift struct，等於 Claude 的 structured outputs。
- 本機 `supportedLanguages` 有 `zh-Hant-TW`。

**實作**：`NotesKit/AppleSummarizer.swift`，`notes-cli summarize --engine apple [--budget 4096]`。
- 上下文放不下整份逐字稿，所以先**分段**（遇到標記一定換段，每段不超過預算），每段各自整理成「小標、重點、決議、待辦」，再把各段重點交給模型寫整份的標題與總結。
- 每段開新的 `LanguageModelSession`，上下文不累積。
- `--budget` 可以設得比裝置上限小，用來在 macOS 27 上**模擬 iOS 26 的 4K**。注意：模型本身仍是 macOS 27 的版本，iOS 26 的實際品質可能更差，最後要在 iOS 26 iPhone 上確認。

**Mac 實測**（macOS 27.2.1，M 系列 Mac；素材：公開 podcast 51 分鐘，Apple `SpeechTranscriber` 轉出 107 句、20,743 字）
| 素材 | 預算 | 分段 | 時間 | 輸入 / 輸出 tokens |
|---|---|---|---|---|
| mac-S37（3 分鐘，1,139 字） | 4,096 | 1 段 | 6.8 秒 | 1,534 / 176 |
| podcast-ep714（51 分鐘） | 4,096 | 6 段（每段約 3,100） | 46 秒 | 17,054 / 858 |
| podcast-ep714（51 分鐘） | 8,192 | 3 段（每段約 7,200） | 40 秒 | 15,585 / 418 |

- **能跑**：4K 預算下 51 分鐘分 6 段，沒有超過上下文的錯誤，不到一分鐘、免費、離線。
- **品質明顯比 Claude Sonnet 差**（同一段 mac-S37 比較）：
  - 太籠統：Claude 寫出「1998 年份、歐頌堡 2016、卡本內弗朗與梅洛」，Apple 只寫「風味厚實且中庸」；還補了逐字稿沒有的「團隊也期待更多合作」。
  - 決議 / 待辦照抄辨識錯字的原句，或把假設當事實（「如果老黃出去創業」變成決議「老黃決定要出去創業」）。
  - 陣列不肯留空，會填「沒有明確的決定」→ 程式裡已過濾。
  - 混進廣東話用字（「嘅」）；廣告段落（VPN 業配）也被當成內容。
  - 標題跟著辨識錯字走（節目名稱寫錯），Claude 會依上下文修正。
- **4K 比 8K 涵蓋的話題多**：8K 每段太長，前半段好幾個話題被壓成 5 個重點，最後只剩 3 段；4K 分 6 段反而保留較多話題。但 4K 沒有標記時段數會超過 ADR 0016 的「最多 5 段」。
- 結論：Apple 模型適合當**免費、離線的草稿摘要**；要給人看的正式摘要仍建議用 Claude。

**安全過濾會擋正常內容**（2026-11-18，TED 演講〈你是否被情緒勒索了？〉）
- 預設過濾（`Guardrails.default`）整段拒絕：「May contain unsafe content」。演講談情緒勒索、「滾出去」、土石流等，內容完全正常。
- `Guardrails.permissiveContentTransformations`（Apple 給摘要、改寫用的寬鬆過濾）**只在回傳純文字（String）時有效**；用 `@Generable` 結構化輸出時還是拒絕。四種組合實測：預設＋結構化、預設＋文字、寬鬆＋結構化都失敗，只有寬鬆＋文字成功。
- 所以 `AppleSummarizer` 加了 `permissiveGuardrails`（CLI `--permissive`）：改用純文字＋固定格式（小標／重點／決議／待辦），程式自己解析。App 若要用 Apple 摘要，**應該預設寬鬆模式**，否則一般對話也可能被擋。

**摘要評分**（2026-11-18；同一場 TED 演講，10.4 分鐘）
- 方法：看摘要前先從人工文字稿列 12 個重點（`recordings/e-stage/ted/rubric.md`），每個摘要涵蓋 1 分、一半 0.5 分；事實錯誤 -1、編出決議／待辦 -0.5。評分者是 Claude（評自己的摘要），先寫清單是為了減少偏袒，但仍可能有偏差。
- 輸入兩種：Apple 辨識的逐字稿（實際流程，CER 4.2%）、TED 人工文字稿。

| | Claude（辨識稿） | Claude（人工稿） | Apple 4K（辨識稿） | Apple 4K（人工稿） |
|---|---|---|---|---|
| 重點涵蓋 / 12 | **12** | 11.5 | 4 | 4 |
| 扣分 | 0 | 0 | -1.5 | -0.5 |
| 換算 10 分 | **10** | 9.6 | 2.1 | 2.9 |
| 時間 | 9.9 秒 | 8.6 秒 | 8.0 秒 | 6.7 秒 |
| 花費 | 約 US$0.02 | 約 US$0.02 | 0 | 0 |

- **Claude 用辨識稿跟用人工稿一樣好**：4% 的辨識錯字完全不影響摘要。所以花錢買更準的辨識（OpenAI）對摘要沒有幫助。
- Apple 兩種輸入都只有 5 個重點：整場演講放得進一段，而格式限制每段 2–5 點，所以**涵蓋少有一部分是提示詞設計造成的**（Claude 最多 5 段 × 5 點）。但就算只看寫出來的 5 點，也有例子張冠李戴、把建議當成決議的問題。

**第二輪：切小段、放寬點數**（`--chunk 800`、`--points 8`，同一份評分清單；細項在 `recordings/e-stage/ted/rubric.md`）
| 設定 | 段數 | 輸入 = Apple 辨識稿 | 輸入 = 人工稿 |
|---|---|---|---|
| 第一輪（不切、5 點） | 1 | 2.1 | 2.9 |
| 不切、8 點 | 1 | 3.8 | 4.6 |
| 切 800、5 點 | 3 | 3.8 | 4.6 |
| **切 800、8 點** | 3 | **4.2**（不算決議 5.4） | **7.1**（不算決議 8.3） |
| Claude（參考） | 1 | 10 | 9.6 |

- **切小段＋放寬點數，涵蓋率從 4/12 拉到 9.5–11/12**，接近 Claude。涵蓋少確實大多是我們的設定造成的。
- 但**錯誤跟著變多**：把兩個情境混在一起、把例子歸錯元素、跟演講相反的「決議」。小模型每段看得少，跨段的關係容易接錯。
- **決議／待辦是最大扣分來源**：演講沒有任何決議，小模型還是硬寫，甚至照抄提示詞裡的「就這樣做」。Apple 引擎應該**不產生決議與待辦**（或只在有標記的會議錄音才產生）。
- **辨識錯字對 Apple 的傷害比對 Claude 大**：最好的設定下，人工稿 7.1、辨識稿只有 4.2；Claude 兩者幾乎一樣。小模型沒有能力依上下文修正錯字。
- 速度：切 3 段約 15–18 秒，仍比 Claude（9–10 秒）慢。
- 結論不變：要給人看的摘要用 Claude；Apple 只適合當離線草稿，而且要用寬鬆過濾＋切小段＋不產生決議／待辦。

**同一段 51 分鐘 podcast：Claude vs Apple**（2026-11-18）
| | Claude Sonnet 5.5 | Apple 4K | Apple 8K |
|---|---|---|---|
| 時間 | 13.9 秒（一次送完） | 46 秒（6 段） | 40 秒（3 段） |
| tokens（輸入 / 輸出） | 24,911 / 1,350 | 17,054 / 858 | 15,585 / 418 |
| 花費 | 約 US$0.06 | 0 | 0 |
| 紅酒準備（開頭） | 有：對象、選酒理由、三支酒的年份與名稱、結果 | 一句「紅酒測試」，意思錯 | 沒有 |
| AI 時代與「有靈魂」 | 有，4 點 | 沒有 | 沒有 |
| 老黃辭職的影響 | 有：本益比、接班、創業兩種情境、台灣供應鏈原因、講者自己的操作 | 有，但籠統；把「如果創業」當決議 | 有，籠統 |
| 聽眾 QA（備孕、酸民、家庭、外資、婚姻） | 全部都有，每題一句重點 | 備孕、婚姻有；家庭、外資沒有 | 只有婚姻 |
| 業配廣告 | 自動略過 | 當成內容 | 略過 |
| 辨識錯字修正 | 節目與人名正確（輝達、黃仁勳、Brunello） | 標題照抄錯字 | 部分 |

- Claude 一次看完整份逐字稿，能抓到整集的結構（開場 → 主題 → QA）；Apple 分段後每段只看到一小塊，**跨段的結構與脈絡會掉**。
- Claude 比 Apple 快（雲端大模型一次推論 vs 本機小模型跑 7 次）。
- 輸出檔：`recordings/e-stage/podcast-ep714.summary.json`（Claude）、`.apple-4096.summary.json`、`.apple-8192.summary.json`（不進版控）。

## 3. 翻譯（Apple Translation framework）
2026-11-18 補查與 Mac 實測。

**API 與系統版本**
| 系統 | 能用什麼 |
|---|---|
| iOS 17.4 / macOS 14.4 | 只有 `.translationPresentation`（系統翻譯面板），程式拿不到結果 |
| iOS 18 / macOS 15 | `TranslationSession`，但要透過 SwiftUI `.translationTask` 取得；支援批次 `translations(from:)`、`LanguageAvailability` 查狀態 |
| iOS 26 / macOS 26 | 可以直接 `TranslationSession(installedSource:target:)`，不需要 SwiftUI view；限語言模型已下載 |

- 在裝置上翻譯、免費、沒有用量限制、文字不離開裝置。
- **沒有機型限制**（能跑 iOS 18 的 iPhone 都可以），跟 Foundation Models / 即時翻譯要 Apple Intelligence 不同。這點是查到的說法，**沒有對照 Apple 文件確認**。
- 每組語言要先下載模型；第一次用時系統會跳出下載提示。使用者可以在「設定 → App → 翻譯」刪掉，狀態會變回 `.supported`，App 要處理。
- **模擬器不能用**（跟 `SpeechTranscriber` 一樣）；Mac 可以。
- 沒有詞彙表、不能指定語氣，逐句翻、上下文少。

**本機支援語系**（macOS 27.2.1，`LanguageAvailability().supportedLanguages`，共 47 個）
```
ar-AE, ar-SA, da, de, de-AT, de-CH, en, en-AU, en-CA, en-GB, en-IE, en-IN, en-NZ,
en-SG, en-ZA, es, es-CL, es-MX, es-US, fi, fr, fr-BE, fr-CA, fr-CH, he, hi, id, it,
it-CH, ja, ko, ms, nb, nl, nl-BE, pl, pt, pt-PT, ru, sv, th, tr, uk, vi, zh, zh-HK, zh-TW
```
- 中文有 `zh`（簡體）、`zh-TW`、`zh-HK`。用 `zh-Hant` 查也回 `installed`。
- 清單可能因系統版本、地區不同，**App 執行時要查，不要寫死**。

**iOS 支援語系**（2026-11-19，iPhone Duo 模擬器 iOS 27.1；命令列程式編成模擬器版，用 `xcrun simctl spawn booted` 執行）
- `supportedLanguages` 一樣 47 個、25 種語言，跟 macOS 27.2 完全相同（`maximalIdentifier` 逐一比對）。
  中文是 `zh-Hans-CN`、`zh-Hant-TW`、`zh-Hant-HK`；App 選單的英、日、韓、繁中都在。
- 模擬器上 `status(from:to:)` 每組都回 `unsupported`（zh-Hant → en / ja / ko），同一時間 Mac 回 `installed`：
  模擬器知道有哪些語言，但沒有翻譯引擎，只能測畫面。
- 繁 ↔ 簡（zh-Hant → zh-Hans）在 Mac 也是 `unsupported`：框架不做簡繁轉換，跟 App 把簡繁當同一種語言一致。
- 網路上找不到 Apple 官方的 iOS 語言清單（各家數字不一，多半是講「翻譯」App 或即時翻譯，不是 framework）。
- 實機（地區設定不同時）與 iOS 26 的清單還沒查。

**Mac 實測**（macOS 27.2.1，Swift 命令列程式，用 `TranslationSession(installedSource:target:)`，不需要 SwiftUI）
- 語言狀態：en↔zh-Hant、en→zh-Hans、en→ja、ja→zh-Hant 都是 `installed`（這台 Mac 本來就下載過；新 iPhone 不一定有）。
- 速度：第一句 1.1 秒（載入模型），之後每句 0.3–0.4 秒。

| 原文 | 翻譯 | 評語 |
|---|---|---|
| The ESP32-S3 records audio, encodes it with Opus, and streams it over Bluetooth Low Energy to the iPhone. | ESP32-S3 錄製音訊，使用 Opus 進行編碼，並透過 Bluetooth 低能耗傳輸到 iPhone。 | ✅ 正確，「Bluetooth」沒翻 |
| 今天的會議決定下週先完成斷線補傳，電池驗證延後。 | The meeting today decided to complete the disconnection and backup transmission next week, and postpone battery verification. | ❌「斷線補傳」被拆成兩個詞 |
| Let's circle back on the BLE MTU issue after the standup. | 在簡報結束後，讓我們再次討論BLE MTU問題。 | ❌「standup」翻成「簡報」 |

- 平鋪直敘的技術描述翻得好；**會議口語和專案自創詞會翻錯**（沒有詞彙表、逐句翻）。
- 結論：逐字稿全文可以用 Apple 免費翻；要給人看的摘要，直接在 Claude 摘要 prompt 裡要求輸出另一種語言，不必另接翻譯 API。
- 2026-11-19：App 接上 Apple 翻譯（逐字稿＋摘要＋草稿），見 ADR 0019。同一台 Mac 這天查語言狀態全部變回 `supported`（模型被系統移除或過期），**不能假設下載過就一直在**，App 每次都透過 `.translationTask` 處理下載。

## 4. 注意事項
- **API 金鑰不要寫死在 App 裡**（可以被反編譯取出）。個人實驗：App 設定頁手動輸入、存 Keychain。要給別人用就要有後端代理。
- **隱私**：Apple 辨識資料不離開手機；送 OpenAI / Claude 就是上傳到雲端。兩家 API 依各自的政策預設不拿 API 資料訓練（正式使用前再確認條款）。
- 依「先電腦後手機」：先在 Mac 上用 `recordings/` 的檔案跑通「辨識 → 摘要」，再搬到 iPhone。`SpeechAnalyzer` 在 macOS 26 也有。

## 待驗證
- [ ] `SpeechTranscriber.supportedLocales` 有沒有 zh-TW；裝置上模型能否下載成功
- [x] Apple vs `gpt-transcribe` 在同一段錄音的錯字率（§1.1：OpenAI 好約 1–6 個百分點）
- [x] 人工參考稿比較（§1.1：TED中文，Apple 4.2%、OpenAI 3.3%）
- [ ] 板子錄同一段 TED 演講（喇叭播放），看麥克風＋Opus 讓字錯率增加多少
- [ ] 中英夾雜、台語夾雜的表現
- [ ] 摘要模型比較（Haiku 5.5 / Sonnet 5.5 / OpenAI 同級）
- [x] Apple 裝置上模型能不能做中文長篇摘要（§2.1：能，品質較差）
- [x] 同一段 51 分鐘 podcast 跑 Claude，跟 Apple 4K / 8K 並排比較（§2.1：Claude 明顯較好）
- [ ] iOS 26 iPhone 上實測 4K（Mac 只能模擬預算，模型版本不同）
- [ ] Private Cloud Compute（32K）一次摘要的品質（PCC 的安全過濾是否一樣嚴）
- [x] Apple 摘要改小段／放寬點數後重評（最好 7.1 / 10，辨識稿只有 4.2）
- [ ] Apple 引擎拿掉決議／待辦欄位後重評
- [x] Apple Translation 在 Mac 能不能不靠 SwiftUI 翻譯（§3：能；技術描述正確，口語、專案用語會錯）
- [ ] Translation 長篇逐字稿（批次 `translations(from:)`）的速度與品質
- [ ] iPhone 上語言模型未下載時的流程（`.supported` → 下載提示）
- [x] iOS 上 Translation 支援哪些語言（§3：iOS 27.1 模擬器 47 個，跟 macOS 相同）
- [ ] iPhone 實機、iOS 26 的 Translation 語言清單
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
- [TED中文 文字稿 – 周慕姿〈你是否被情緒勒索了？〉](https://www.ted.com/podcasts/tedinchinese-transcripts-choumutzu2017)
- [WWDC26 – Coding Intelligence, ML & AI Group Lab](https://developer.apple.com/videos/play/wwdc2026/8121/)
- [Foundation Models, Year Two](https://ivanmagda.dev/posts/wwdc26-foundation-models-year-two/)
- [Foundation Models on Private Cloud Compute](https://blakecrosley.com/blog/foundation-models-private-cloud-compute)
- [Apple Foundation Models in iOS 27 – ChatForest](https://chatforest.com/builders-log/apple-foundation-models-ios-27-on-device-llm-api-builder-guide/)
- [Choosing and Implementing Apple Foundation Models in OS 27](https://deployedwork.com/writing/apple-foundation-models-primer)
