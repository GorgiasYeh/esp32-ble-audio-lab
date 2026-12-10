# android — 耳語（Android 版）

Kotlin + Jetpack Compose，功能目標跟 `ios/` 一樣（ADR 0021）。A1 完成，下一步 A2（虛擬裝置）。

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
```

## 模組
| 模組 | 內容 |
|---|---|
| `core/` | 純 Kotlin/JVM：協定 v0.2 編解碼、`.baf` 讀寫、補傳、收包統計（A1 完成）；虛擬裝置（A2）。`GoldenVectorsTest` 跟 `firmware/components/bap_proto/test/vectors.txt` 逐字比對 |
| `app/` | Compose UI（裝置／錄音／診斷／設定）；之後加 BLE、Opus（MediaCodec）、ML Kit、Claude |

## 版本
AGP 9.5.3（內建 Kotlin 2.5.0）、Gradle 9.9.3、`compileSdk` 37.1、`targetSdk` 36、`minSdk` 31。版本集中在 `gradle/libs.versions.toml`。
