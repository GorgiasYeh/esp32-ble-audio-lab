# android — 耳語（Android 版）

Kotlin + Jetpack Compose，功能目標跟 `ios/` 一樣（ADR 0021）。A1–A6 程式完成、模擬器測過，等實機驗證（BLE、中文辨識品質、Gemini Nano）。

## 環境（brew 安裝）
```sh
export JAVA_HOME=/opt/homebrew/opt/openjdk@17
export ANDROID_HOME=/opt/homebrew/share/android-commandlinetools
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$PATH"
```
第一次 clone 後建立 `local.properties`（不進版控）：`sdk.dir=/opt/homebrew/share/android-commandlinetools`

## 建置與測試
```sh
./gradlew :core:test           # 純 JVM，Mac 上直接跑；含跟 Swift / 韌體共用的 golden vectors
./gradlew :app:assembleDebug
emulator -avd erh-yu-api36 &   # Pixel 8、Android 16
adb install -r app/build/outputs/apk/debug/app-debug.apk
./gradlew :app:connectedDebugAndroidTest   # 模擬器 / 手機上跑：MediaCodec Opus 編解碼、匯出 m4a
```
語音範例 `demo-zh.wav` 跟 iOS 共用（`app/build.gradle.kts` 把 `ios/BLEAudioRx/Resources` 當 assets 目錄）。

## 模組
| 模組 | 內容 |
|---|---|
| `core/` | 純 Kotlin/JVM：協定 v0.2 編解碼、`.baf` 讀寫、補傳、收包統計（A1）；`VirtualDevice`、`LoopbackLink`、`Scheduler`（正式用單一執行緒、測試用虛擬時間）（A2）；`RxEngine`（App 端接收邏輯）、`FileSyncClient`、`RecordingFiles`、`StatsLogger`（A3）；`GattLink`（BLE 連線流程）、`ProtocolSelfTest`（A4）；`Notes`（逐字稿、摘要格式）、`Summarizer`（Claude，A5）；`Transcription`、`JobQueue`（轉文字，A5）；`TranslatedNotes`、`DraftSummarizer`（A6）。`GoldenVectorsTest` 跟 `firmware/components/bap_proto/test/vectors.txt` 逐字比對 |
| `app/` | Compose UI（裝置／錄音／診斷／設定）、虛擬裝置面板、Opus（MediaCodec，A2）；錄音清單、串流播放、匯出 m4a、診斷（A3）；`AndroidGatt`、`DeviceSetup`（系統選擇器）、`RxService`（前景服務）（A4）；`NotesStore`、`ApiKeyStore`、詳細頁與設定頁（A5 摘要）；`NotesTranslator`（ML Kit 翻譯，A6）；`OnDeviceModels`（ML Kit 語音、Gemini Nano） |

## 測 BLE
手機接 USB 並打開「USB 偵錯」，`adb devices` 看得到就可以 `./gradlew :app:installDebug`。先跟 `mac-sim` 測（`../mac-sim/run.sh`），再跟板子測：
App「裝置」分頁選 BLE →「新增裝置」→ 比對數字 →「診斷」分頁跑協定自我測試。
沒有手機時，可以在模擬器登記一台假裝置，看重連與前景服務：`adb shell cmd companiondevice associate 0 lab.esp32bleaudio.rx C0:11:22:33:44:55`

## 資料位置（App 私有資料夾，不備份到雲端）
`files/recordings/*.baf` + 同名 `.json`（格式跟 iOS 相同）、`files/recordings/incoming/`（收到一半、可續傳）、`files/logs/*.csv`。
debug 版可以直接看：`adb shell run-as lab.esp32bleaudio.rx ls files/recordings`

## 版本
AGP 9.5.3（內建 Kotlin 2.5.0）、Gradle 9.9.3、`compileSdk` 37.1、`targetSdk` 36、`minSdk` 31。版本集中在 `gradle/libs.versions.toml`。
