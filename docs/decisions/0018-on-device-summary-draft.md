# 0018 裝置上摘要草稿（Apple Foundation Models）

- 日期：2026-11-19
- 狀態：採用（Mac CLI、iPhone Duo 模擬器測過；Duo 實機錄音與摘要正常，速度、發熱、背景待測）

## 背景
ADR 0016 後續驗證（2026-11-18）評估過 Apple 裝置上模型：免費、離線、逐字稿不離開手機，但品質不夠當正式摘要
（實際流程約 4 / 10 分，Claude 10 分），結論是「最多當離線草稿」，程式只接到 `notes-cli`。

現在想在**有本地模型的手機**（支援 Apple Intelligence 的 iPhone，例如 iPhone Duo）上把它接進 App：
沒網路、沒金鑰、不想花錢時也能先看到大概內容。

實測的教訓（`docs/research/stt-summary-apis.md` §2.1）：
- 預設安全過濾會擋正常內容；寬鬆過濾（`permissiveContentTransformations`）只在純文字輸出有效。
- 切小段（約 800 tokens）、每段最多 8 點，涵蓋率從 4/12 提高到 9.5–11/12。
- 最大扣分來源是硬編出來的「決議／待辦」。

## 選項
角色：
1. 取代 Claude：品質差太多。
2. 沒金鑰時才用：有金鑰的人看不到免費草稿，兩者也不能對照。
3. **兩份獨立摘要**：Apple 草稿（免費、離線）＋ Claude 摘要（要按按鈕、花錢），各自存檔、各自顯示。

模型：
1. **只用裝置上模型（`SystemLanguageModel`）**：完全離線。
2. 另加 Private Cloud Compute（iOS 27，約 32K）：可能一次放得下一小時，但要網路、資料送 Apple、未實測。

決議／待辦：
1. 一律產生：實測錯最多。
2. 有標記才產生：標記不代表一定有決議。
3. **不產生**：草稿只有標題、總結、各段小標＋重點。

存檔：
1. 同一個 `summary.json`，後產生的覆蓋：草稿會蓋掉付費的 Claude 摘要。
2. **分兩個檔**。

## 決定
角色 3、模型 1、決議／待辦 3、存檔 2。

- 草稿存 `<名稱>.summary-apple.json`（`Summary.draftURL(forRecording:)`），格式跟 Claude 摘要一樣（`Summary`），
  `decisions`、`todos` 永遠是空陣列；`model` 寫 `apple-on-device (…)`。
- `AppleSummarizer.draft()`：寬鬆過濾＋純文字、每段最多 800 tokens、每段最多 8 點、不產生決議／待辦。
  CLI：`notes-cli summarize --engine apple --draft`（跟 App 同一組設定）。
- App：
  - 轉文字完成後，裝置支援就**自動產生草稿**（設定頁可關）；一次只跑一段錄音（排隊），避免同時佔用模型、發熱。
  - 詳細頁：「摘要（Claude）」在上，「草稿（手機上・免費）」在下，草稿顯示第幾步／共幾步。
  - 清單：標題優先用 Claude 摘要，沒有就用草稿；標籤分「摘要」「草稿」。
  - 不支援的裝置（沒有 Apple Intelligence、沒打開、模型沒下載、系統低於 iOS 26.4）：不跑，設定頁與詳細頁顯示原因。
- 逐字稿重轉後，草稿跟 Claude 摘要一樣用 `transcriptCreatedAt` 判斷過期；自動模式會重新產生草稿。

## 影響
- Claude 摘要的程式、檔案、`isSummaryStale` 都不變。
- 待驗證（iPhone Duo 實機）：51 分鐘錄音要多久、會不會發燙；App 進背景時模型會不會中斷；TED 片段重新評分。
- 模擬器可以跑 Foundation Models（用 Mac 的 Apple Intelligence，2026-11-19 Duo 模擬器實測），但速度與發熱要看實機。
- 純文字格式不用「（…）」佔位、每點限 40 字，解析容忍照抄的佔位與編號（實測見 `docs/plan.md` E7 P5）。
