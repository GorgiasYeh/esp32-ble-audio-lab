# 0020 App 名稱「耳語」與 icon

- 日期：2026-11-20
- 狀態：採用（Duo 模擬器主畫面確認）

## 背景
App 原本顯示名稱是「BLE Audio Rx」，是技術代號；也沒有 icon（沒有 Asset Catalog，主畫面是空白格）。

## 名稱
- 顯示名稱改成 **耳語**：主畫面（`CFBundleDisplayName`）、首頁標題、配對選單裡的裝置名稱（「耳語 錄音機」）。
- **不改** Xcode target、scheme、資料夾（`BLEAudioRx`）和 bundle id（`lab.esp32bleaudio.rx`）。改 bundle id 等於新 App：錄音資料和 AccessorySetupKit 的配對都會不見。程式和文件裡的 `BLEAudioRx` 也都不用跟著改。

## Icon 選項
1. 耳＋聲波（深靛底、白色耳朵線條）。
2. 「語」字＋紅色「耳」印章：很有個性，但印章在 60pt 太小。
3. 低語氣泡（綠底、對話框裡小波形）。
4. **電子紙波形**：灰色外殼、暖白電子紙、黑色波形，波形左高右低像聲音變小。呼應板子的 1.54 吋電子紙。

選 4。

## 做法
- `tools/make-app-icon.swift`：用 CoreGraphics 畫 128×128 設計稿、放大 8 倍輸出 1024×1024 PNG（無透明、方形滿版，圓角由 iOS 裁）。改設計就改這支再重跑：
  `swift tools/make-app-icon.swift ios/BLEAudioRx/Assets.xcassets/AppIcon.appiconset/AppIcon.png`
- 新增 `ios/BLEAudioRx/Assets.xcassets`（單一 1024 尺寸 `AppIcon`），build setting `ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon`。
- 暫不做深色 / 染色（tinted）版本；要做的話在同一個 appiconset 加 `appearances`。
