# 0019 裝置上翻譯（Apple Translation framework）

- 日期：2026-11-19
- 狀態：採用（Duo 模擬器測過畫面與錯誤處理；Mac 實測 51 分鐘 17.8 秒；iPhone 實機待測）

## 背景
錄音轉成逐字稿、摘要、草稿之後，想看另一種語言的版本（例如中文會議給英文同事看，或英文演講看中文）。
研究（`docs/research/stt-summary-apis.md` §3，2026-11-18）：

- Apple Translation framework 在裝置上翻譯：免費、離線、沒有用量限制、文字不離開手機。
- **不需要 Apple Intelligence**（跟 P5 草稿不同）；每組語言要先下載模型，第一次用時系統會跳出下載提示。
- iOS 26 起可以直接 `TranslationSession(installedSource:target:)`（限模型已下載）；要觸發下載得用 SwiftUI `.translationTask`。
- 模擬器不能用（跟 `SpeechTranscriber` 一樣），Mac 可以。
- 逐句翻、沒有詞彙表：技術描述翻得好，會議口語、專案自創詞會翻錯。

## 選項
翻譯引擎：
1. **Apple Translation（裝置上）**：免費、離線。
2. Claude：品質好，但要網路、花錢；研究結論是「要給人看的摘要，直接在 Claude 摘要 prompt 要求另一種語言」，那是另一個功能。

翻什麼：
1. 只翻逐字稿。
2. **逐字稿＋Claude 摘要＋草稿**：摘要、草稿字數少，多翻一點幾乎不花時間，看翻譯的人最想看的是摘要。

觸發：
1. 自動（轉完文字就翻）：大多數錄音不需要翻，還會跳下載提示。
2. **使用者按按鈕**。

存檔：
1. 每種語言一個檔。
2. **一個檔 `<名稱>.translation.json`，一次一種目標語言**；換語言就重翻覆蓋。夠用、簡單。

## 決定
引擎 1、翻什麼 2、觸發 2、存檔 2。

- `TranslatedNotes`（NotesKit）：來源／目標語言、逐字稿每句的譯文（跟 `Transcript.segments` 一一對應）、摘要與草稿的譯文（`Summary.Content`），
  以及翻譯時用的逐字稿／摘要／草稿版本（`createdAt`），用來判斷過期。
- `NotesTranslator.translate(…, using: TranslationSession)`：批次送出（`translations(from:)`），每批 20 句回報進度。
  App 用 SwiftUI `.translationTask` 拿 session（系統負責下載提示）；CLI 用 `TranslationSession(installedSource:target:)`。
- 目標語言：設定頁選（English、日本語、한국어、繁體中文）；預設：逐字稿是中文 → English，其他 → 繁體中文。
- App 詳細頁：「翻譯」區塊有「翻成 English」按鈕與進度；翻好後頁面上方出現「原文／譯文」切換，摘要、草稿、逐字稿一起切換。
- 錄音清單：有翻譯時加「譯」標籤。

## 影響
- 錄音資料夾多一種檔案：`RecordingMeta.isMetaFile` 改成「檔名只有一個副檔名才是 meta」，以後加檔案不用再改。
- 待驗證（實機）：下載提示流程、速度（Mac 每句 0.3–0.4 秒）、3 分鐘與 51 分鐘錄音要多久；中翻英的會議口語品質。
- 模擬器不能翻譯，只能驗證按鈕、錯誤訊息與版面。
- Mac 實測（2026-11-19，細節在 `docs/plan.md` E7 P6）：3 分鐘 2.1 秒、10 分鐘 3.2 秒、51 分鐘 17.8 秒，沒有漏翻。
  Claude 摘要翻得好；逐字稿譯文會照翻辨識錯字（餘韻→魚韻→fish rhyme）、專有名詞變拼音（輝達→Huida），只適合對照大意。

## 修訂（2026-11-19）：語言在詳細頁選、長按翻一句
原本目標語言只能在設定頁選，每次換語言都要離開錄音頁，而且看不出哪個語言的模型已經下載。改成：

- 詳細頁翻譯區塊直接放「翻成 ⌃」選單（`Picker` `.menu`），每個語言標示 ✓ 已下載／↓ 需下載（`LanguageAvailability`）。
  選了就記住（UserDefaults `translationTarget`），設定頁的「預設目標語言」是同一個值。
- 預設（自動）改成**手機語言**；錄音已經是手機語言時改英文，英文錄音改繁體中文（`TranslatedNotes.defaultTarget`）。
- 選單：常用語言（英、日、韓、繁中）＋手機語言，拿掉跟錄音同語言的（中文簡繁算同一種）。
- 目前譯文的語言跟選的不一樣：顯示「目前的譯文是X」，按鈕變「重新翻譯」；存檔仍是一次一種語言（覆蓋）。
- 長按逐字稿一句：「翻譯這句」用系統面板（`.translationPresentation`）臨時看，不存檔、不用先整份翻；同一個選單放「從這裡播放」「拷貝」。
