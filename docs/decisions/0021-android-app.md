# 0021 Android 版「耳語」

- 日期：2026-12-10
- 狀態：採用（架構與階段）；轉文字、草稿、翻譯的引擎待實機驗證後再確認

## 背景
iOS 版「耳語」（`ios/`，約 7,500 行 Swift，含 `shared/BLEAudioKit`）已完成：連線裝置、錄音存 `.baf`、播放／匯出、虛擬裝置、
轉文字（ADR 0016）、Claude 摘要、裝置上草稿（ADR 0018）、翻譯（ADR 0019）。使用者想要 **Android 版、功能跟 iOS 一樣**，手邊有 Android 手機可實測。

開發環境（2026-12-10，Mac arm64，全部 brew 安裝）：
- JDK `openjdk@17`（17.0.21）、Gradle 9.9.3、`android-commandlinetools`（SDK 在 `/opt/homebrew/share/android-commandlinetools`）。
- SDK：platform-tools、`platforms;android-36`、`platforms;android-37.1`、build-tools 36.1.0（AGP 自動補 36.0.0）、emulator。
  最新 AndroidX（Compose BOM 2026.12、core-ktx 1.19）要求 compileSdk 37.1，所以 `compileSdk` 用 37.1、`targetSdk` 維持 36。
- 模擬器 `erh-yu-api36`：Pixel 8、Android 16（API 36）、Play 商店映像、arm64-v8a。
- Android Gradle Plugin 9.5.3（內建 Kotlin 2.5.0，不用另外套 `kotlin-android` plugin）。最小 Kotlin APK 已在模擬器跑通。

跟 iOS 不同、要另外決定的地方：
- Android 沒有 AccessorySetupKit、`SpeechTranscriber`、Apple Foundation Models、Translation framework。
- 背景收 BLE：iOS 用 `bluetooth-central` 背景模式；Android 要 foreground service。
- 模擬器連不到真的藍牙裝置（有模擬的藍牙，可以測權限與選擇器，A4 確認），跟 iOS 模擬器一樣要靠虛擬裝置。

## 選項
### A. 語言與 UI
1. **Kotlin + Jetpack Compose（原生）**：BLE、MediaCodec、ML Kit 都是一級支援。
2. Kotlin Multiplatform，跟 iOS 共用：iOS 已經是 Swift，要改寫 iOS 才有意義，範圍太大。
3. Flutter / React Native：BLE、背景、Opus 都靠第三方外掛，除錯多一層。

### B. 協定、`.baf`、虛擬裝置
1. **用 Kotlin 重寫成純 JVM 模組 `:core`**（不依賴 Android）：可以在 Mac 上 `gradle test`，不用開模擬器（先電腦後手機）。
   跟 Swift／韌體用同一份位元組範例 `firmware/components/bap_proto/test/vectors.txt` 比對，三邊一致。
2. 用 NDK 編韌體的 C（`bap_proto`、`bap_device`）：共用最多，但 JNI 讓每個型別都要轉，除錯麻煩；iOS 也沒有這樣做。

### C. Opus
1. **`MediaCodec` 的 `audio/opus`**：系統內建解碼器、API 29 起也有編碼器（虛擬裝置要編碼），不用 NDK。
2. libopus（NDK）：每個 ABI 都要編。只有在某些手機的 MediaCodec 不行時才考慮。

   A2 實作（2026-12-10）：模擬器（Android 16）有 `c2.android.opus.encoder` / `decoder`，送收的是原始 Opus 封包，跟韌體、iOS 相同。解碼器只吃 OpusHead（csd-0），輸出固定 48 kHz，App 每 3 個樣本平均降回 16 kHz。編碼器偶爾一個 tick 沒輸出、下個 tick 出兩個，虛擬裝置把兩個 frame 放進同一包（協定本來就允許）。使用者手機上的編解碼器另外在 A4 確認。

### D. 首次設定與配對（對應 ADR 0012 的 AccessorySetupKit）
1. **`CompanionDeviceManager`**：系統的裝置選擇器，用 service UUID 過濾；配對後 App 只連選過的裝置，跟 iOS「只用 AccessorySetupKit」的精神一樣。
   數字比對由系統配對對話框處理（`createBond`）。
2. 自己掃描 + `BLUETOOTH_SCAN` 權限：要自己做清單、權限說明比較多。

### E. 轉文字（對應 ADR 0016 A）
1. **ML Kit GenAI Speech Recognition**：裝置上、免費、可以直接吃錄好的檔案（`AudioSource.fromFile` / `fromUri`）。
   Basic 模式 API 31 起多數手機可用；Advanced 模式（Gemini）目前主要是 Pixel 10。函式庫還是 alpha。**zh-TW 是否支援未確認。**
2. 平台 `SpeechRecognizer`（`createOnDeviceSpeechRecognizer`）：設計給麥克風即時辨識，餵檔案（`EXTRA_AUDIO_SOURCE`，API 33）文件少。
3. OpenAI `gpt-transcribe`：要上傳、要金鑰、要錢；iOS 評估時字錯率比 Apple 低一點（ADR 0016 後續驗證）。

### F. 摘要（Claude）
1. **官方 Anthropic Java SDK（`com.anthropic:anthropic-java`，Kotlin 直接用）**：跟 iOS 用同一個模型、同一份 prompt 與 JSON schema。
2. OkHttp 自己打 REST：iOS 這樣做是因為 Swift 沒有官方 SDK；Kotlin 有，就用 SDK。

### G. 裝置上草稿（對應 ADR 0018）
1. **ML Kit GenAI（Gemini Nano）**：Summarization API 目前只支援英、日、韓，**沒有中文**；Prompt API（alpha）可以自訂 prompt，但只有部分手機（nano-v2 以上）有。
2. 不做：Android 沒有草稿。

### H. 翻譯（對應 ADR 0019）
1. **ML Kit Translation**：裝置上、免費、每個語言下載一次模型（約 30 MB）。中文只有一個代碼 `zh`，**輸出是繁體還是簡體待確認**；非英文之間會經過英文中轉。
2. Claude 翻譯：要網路、花錢；ADR 0019 已經決定翻譯走裝置上。

### I. 檔案
1. **跟 iOS 完全相同**：`.baf` + `.json`、`.transcript.json`、`.summary.json`、`.summary-*.json`、`.translation.json`，欄位名稱一樣。錄音可以在兩個平台之間搬。
2. Android 自己的格式（例如 Room 資料庫）：查詢方便，但跟 iOS、`notes-cli` 不相容。

## 決定
A1、B1、C1、D1、E1（待驗證）、F1、G1（待驗證，不支援就隱藏，跟 iOS 不支援的裝置一樣）、H1（待驗證）、I1。

### 專案結構（`android/`）
| 模組 | 內容 | 測試 |
|---|---|---|
| `:core` | 純 Kotlin/JVM：協定 v0.2 編解碼、`.baf` 讀寫、補傳（resend）、收包統計、`DeviceLink` 介面、`VirtualDevice`、`LoopbackLink`、Transcript / Summary / TranslatedNotes 資料格式 | Mac 上 `gradle :core:test`；golden vectors 跟 Swift、C 比對 |
| `:app` | Compose UI（裝置／錄音／診斷／設定 分頁、詳細頁）、`AndroidGatt`（`BluetoothGatt`）、Opus（MediaCodec）、foreground service、ML Kit、Claude | 模擬器（虛擬裝置）→ 手機 + mac-sim → 手機 + 板子 |

- Package `lab.esp32bleaudio.rx`（跟 iOS bundle id 一樣）；App 名稱「耳語」；icon 沿用 ADR 0020 的電子紙波形（轉成 adaptive icon）。
- `minSdk 31`（ML Kit GenAI 語音 Basic 模式最低版本；也涵蓋 MediaCodec Opus 編碼的 API 29 與新的藍牙權限 API 31）、`targetSdk 36`。
- Gradle wrapper 固定版本放進版控，`local.properties`（SDK 路徑）不進版控。

### BLE
- `GattLink`（在 `:core`，A4 補充）實作 `:core` 的 `DeviceLink`：連線 → `requestMtu(517)` → 訂閱 Audio / Status / File → `getInfo` → `setTime` → `getStatus`（跟 iOS 順序相同，不自動開始錄音）。
- 所有 characteristic 要求加密（ADR 0012）：第一次讀寫遇到 Insufficient Authentication，Android 會自動配對；裝置在配對模式時手機跳系統數字比對。
- 斷線自動重連（`autoConnect = true`）；收音訊時用 `connectedDevice` 類型的 foreground service，通知欄顯示錄音狀態。
- 解除配對：送 `unpair` → 收到回應後移除 bond 與 companion association。

### A3 實作補充（2026-12-12）
- **接收邏輯放 `:core`（`RxEngine`）**：iOS 的 `RxController` 把它跟畫面放在一起，只能在模擬器上測。Android 版拆開後，可以用虛擬時間跑「掉包 + 斷線 → 補傳 → 同步」的端到端測試，一分鐘的錄音幾毫秒跑完。
- **`kotlinx-serialization-json`**：讀寫中繼資料。`receivedAt` 跟 Swift `Date` 一樣是 2001-01-01 起算的秒數。
- **解碼、播放、匯出都用串流**：一小時的 16 kHz PCM 約 115 MB（16-bit），整段放記憶體可能超過 App 的 heap 上限。位置以輸出時間戳對齊 frame 編號，遺失的 frame 補靜音。
- **`allowBackup="false"`**：錄音與逐字稿不自動備份到雲端。代價是換手機或重裝時不會跟著還原，要自己匯出。
- **分享用 FileProvider**：只開放匯出的 m4a（快取）與 log 資料夾；`.baf` 正本不開放。

### A4 實作補充（2026-12-13）
- **連線流程放 `:core`（`GattLink`），平台呼叫藏在 `GattClient` 介面後面**：Android 的 `BluetoothGatt` 一次只收一個請求，第二個會被直接丟掉，所以全部排隊。順序、逾時、重連、配對失敗都能在 Mac 上用虛擬時間測。
- **先配對再做其他事，先讀 Status 再訂閱**：沒有綁定時連上就 `createBond()`。Status 要求加密，已綁定的手機在讀它時完成加密，趕在裝置踢除未加密連線（10 秒，ADR 0012）之前。
- **重連**：剛斷線先直接連一次（快），失敗改用 `autoConnect = true`（不會逾時、省電）。原本寫的「一律 autoConnect」回連較慢。
- **配對有問題就停下來**：配對被拒或配對資料遺失時不自動重連，免得一直跳配對視窗。遺失的判斷：Android 16 用 `ACTION_KEY_MISSING`；較舊的版本看讀 Status 的認證錯誤，或連續 3 次在就緒前斷線（只提示，繼續重連）。
- **解除配對**：Android 16 起用 `CompanionDeviceManager.removeBond`；更舊的版本沒有公開 API，App 提示使用者到系統設定「忘記裝置」（不用反射呼叫隱藏的 API）。
- **權限**：只要 `BLUETOOTH_CONNECT`；通知權限可以拒絕。
- 協定自我測試的說明與編號跟 iOS 相同，兩邊報告可以直接對照。

### A4 實機補充（2026-12-17，Galaxy A36 + 板子）
- **韌體改了**：連線調整（Data Length 251、2M PHY、連線間隔）原本一連上就送，跟 Samsung 配對時自己發起的連線參數更新衝突，ESP32-S3 控制器 assert（`llc_con_upd.c 299`），接著加密失敗。改成在 `became_secure()` 才送（`tune_link()`），配對成功。iPhone 之前沒遇到，因為它不會在配對中改連線間隔。
- **Samsung 不顯示比對數字**：CompanionDeviceManager 登記過的裝置，系統會自動接受數字比對、不跳視窗。只有板子上的確認，沒有「兩邊數字一樣」的檢查，ADR 0012 防中間人的前提少了一半。已改：App 收 `ACTION_PAIRING_REQUEST`（只讀數字、不回應也不攔截），在「配對」區大字顯示；實機確認跟板子相同（2026-12-17）。

### A5 實作補充（2026-12-13，摘要部分；轉文字等手機）
- **`Summarizer` 放 `:core`**：SDK 是純 JVM，可以在 Mac 上用真的 SDK 打本機假伺服器測。prompt 兩個平台各有一份，測試會讀 `Summarizer.swift` 比對。
- **SDK 3.21 用 `Authorization: Bearer` 送金鑰**（iOS 是 `x-api-key`），API 版本同樣是 `2026-10-21`。
- **代價是體積**：SDK 核心 jar 54 MB，debug APK 從 36 MB 變約 98 MB（沒有用 R8 縮小）。自己用可以接受；在意的話先試 release + R8，再不行改用選項 F2（自己打 REST）。
- **金鑰**：Keystore 裡的 AES-GCM 金鑰加密後存 SharedPreferences。
- 明文連線只在 debug 版、只對 `127.0.0.1` 開放（給測試的假伺服器用）。

### A5 實作補充（2026-12-14，轉文字）
- **E1 可行，但要用串流模式**（`AudioSource.Mode.STREAMING`）。文件建議錄好的檔案用整檔模式（`fromFile`、`ONE_SHOT`），`1.0.0-beta1` 實測會漏掉大量內容，也不給時間。同一段 87 秒英文合成語音、同一個 Basic 模型：

  | 做法 | 錯字率 |
  |---|---|
  | 整檔模式 | 55.0%（加噪音 95.7%） |
  | 整檔模式＋自己在停頓處切段、重試 | 55.4%（加噪音 75.5%） |
  | **串流模式**（8 倍速） | **1.1%（加噪音 1.4%）** |

- 文件說串流模式要用即時速度送；實測 8 倍速沒有漏，引擎來不及時寫入端會等（pipe 滿了），所以採 8 倍速。
- 串流模式給每個字的開始時間，`Transcription.sentences` 用標點與停頓組成句子，「點一句播放」靠這個。
- **要麥克風權限**（`RECORD_AUDIO`）：不開麥克風，但引擎讀檔案也會檢查。畫面有說明；沒給權限或沒下載模型時不自動轉。
- **中文準確度**（2026-12-15，模擬器、Basic 模式）：TED 演講 CER 7.6%（iOS 4.2%）、聊天的 podcast 32.3%（iOS 14.7%）。比 iOS 差，但錄音室音質下夠摘要用；數字記在 `docs/plan.md` E8 A5。
- 中文的「字時間」其實是一整串話的開始時間，`Transcription.splitPhrases` 在中文標點（沒有標點就每 50 字）切開，時間按字數估。
- 語言模型（56.54 MB）由系統下載：App 要在前景，系統才會跳出確認視窗；從測試程式或背景觸發不會跳。
- 有 Advanced（Gemini）模式的手機優先用它；**還沒在這種手機上測過**。
- `:core` 的 `JobQueue`：一次一件；系統擋背景使用模型（`BACKGROUND_USE_BLOCKED`）時留在隊伍裡，回到前景再做。

### A6 實作補充（2026-12-14，草稿）
- `genai-prompt` 已經是正式版（1.0.0）。設定與 prompt 沿用 ADR 0018（每段 800 tokens、8 點、不產生決議與待辦）。
- 存成 `.summary-nano.json`，不覆蓋 iPhone 的 `.summary-apple.json`；兩個都有就顯示新的。
- 沒有 Gemini Nano 的手機顯示原因，不提供按鈕（G1 的「不支援就隱藏」）。

### A6 實作補充（2026-12-13，翻譯部分）
- **ML Kit 的中文輸出是簡體**（輸入繁體沒問題）：目標是繁體中文時，用 Android 內建的 ICU（`Simplified-Traditional`）轉字，再用 `TaiwanWording` 換掉沒有歧義的詞（軟件 → 軟體）。不加轉換套件。
- ML Kit 沒有網路時下載會一直等，所以下載前先檢查網路，並設 5 分鐘逾時。
- 只包 arm64 的函式庫，APK 少約 46 MB（debug 版約 116 MB）。
- **隱私**：文字不離開手機，但 ML Kit 會把裝置資訊與使用統計傳給 Google（[說明](https://developers.google.com/ml-kit/android-data-disclosure)），設定頁有寫。

### 階段（記在 `docs/plan.md` E8）
| 階段 | 內容 | 在哪裡驗證 |
|---|---|---|
| **A1** | Gradle 專案骨架、`:core` 協定 v0.2 + golden vectors | Mac `gradle :core:test`、模擬器開得起來 |
| **A2** | `VirtualDevice` + `LoopbackLink`、虛擬裝置面板、MediaCodec Opus | 模擬器：從 App 與虛擬按鍵錄音 |
| **A3** | 錄音清單、播放、匯出 m4a、診斷頁與 log | 模擬器 |
| **A4** | `GattLink`、`AndroidGatt`、CompanionDeviceManager、配對、foreground service | 手機 + mac-sim，再手機 + 板子 |
| **A5** | 轉文字、Claude 摘要（金鑰存 Android Keystore） | 手機（先確認 zh-TW） |
| **A6** | 裝置上草稿、翻譯 | 手機 |

## 影響
- 協定改版時多一個要跟上的實作：`vectors.txt` 變了，`:core` 測試會失敗（跟韌體一樣的保護）。
- 模擬器連不到真的藍牙裝置；Gemini Nano 在模擬器上不能用，只能在手機驗證。ML Kit 的翻譯與語音（Basic 模式）可以在模擬器跑。
- 待驗證（A5、A6 開始前先在使用者的手機確認）：
  - ML Kit GenAI 語音支援 zh-TW（A5 補充）；中文辨識品質還沒量（用 `tools/asr-cer.py` 跟 iOS 比）。不支援就回到選項 E3，另外再做決定。
  - 手機是否支援 Gemini Nano Prompt API、中文輸出品質。
  - ~~ML Kit `zh` 譯文是繁體還是簡體~~：簡體，已加簡轉繁（A6 補充）。
- 研究來源（2026-12-10）：[ML Kit GenAI Speech Recognition](https://developers.google.com/ml-kit/genai/speech-recognition/android)、
  [GenAI Summarization](https://developers.google.com/ml-kit/genai/summarization/android)、
  [ML Kit Translation 支援語言](https://developers.google.com/ml-kit/language/translation/translation-language-support)、
  [RecognizerIntent](https://developer.android.com/reference/android/speech/RecognizerIntent)。
