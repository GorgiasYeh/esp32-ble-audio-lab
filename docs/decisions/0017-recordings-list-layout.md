# 0017 錄音清單版面：大字級與摺疊機

- 日期：2026-11-19
- 狀態：採用（模擬器 iPhone 18 Pro、iPhone Duo 三種轉軸狀態測過；iPhone 14 Pro 實機確認放大顯示＋大字級不破版）

## 背景
實機開「放大顯示」加大字級時，錄音清單（`RecordingsView`）破版：

- 每一列是一條 `HStack`：播放鍵、文字、分享鍵，標籤列（已從裝置同步、標記數、摘要…）也是 `HStack`。
- 字放大後寬度不夠，`HStack` 會壓縮每個子 view，「已從裝置同步」被擠成一字一行。
- 最大輔助字級時，播放鍵被擠出螢幕左邊。

另外要支援摺疊機（iPhone Duo）：展開後螢幕變寬（約 951×669 pt），只有一欄的清單會留一大片空白。

## 選項
大字級：
1. 縮小字或 `minimumScaleFactor`：違反使用者自己選的字級。
2. **標籤改成會換行的版面（`FlowLayout`）＋輔助字級時改上下排**。
3. 用 `ViewThatFits` 在幾種版面間挑：要寫好幾份版面，標籤數量會變，不好列舉。

摺疊機：
1. 判斷螢幕寬度或方向自己切版面：要處理轉軸開合時的變化，容易漏。
2. **`NavigationSplitView`**：窄螢幕自動收成堆疊導覽，寬螢幕左右分欄，由系統依視窗寬度決定。

## 決定
大字級用 **2**，摺疊機用 **2**。

- `FlowLayout`（自訂 `Layout`）：每個標籤用自己的理想寬度，放不下就整顆換到下一行。標籤用 `CompactLabelStyle`（`lineLimit(1)`、`fixedSize`），不會被壓縮。
- `dynamicTypeSize.isAccessibilitySize` 時，文字占滿寬度，播放／分享鍵放到下面一列。
- 「已從裝置同步」縮成「已同步」；日期改數字格式（2026/11/17 上午9:20）；標題最多兩行；檔案大小用不換行空白，「747 KB」不會斷開。
- `NavigationStack` 換成 `NavigationSplitView`：`List(selection:)` 綁目前選的錄音，詳細頁放在 `detail` 欄（自己包一層 `NavigationStack`）；沒選時顯示 `ContentUnavailableView`。清單欄寬 320–480 pt。

## 驗證
- 模擬器 iPhone 18 Pro：字級 XXXL、AX5 都不破版。
- 模擬器 iPhone Duo：合起來（外螢幕 466×678）是一般清單；展開、半開（130°）左右分欄，點清單右邊顯示摘要。
- 版面相容檢查（app-resizability）：有啟動畫面、沒有 `UIRequiresFullScreen`、程式沒用 `UIScreen.main`、介面方向、`userInterfaceIdiom` 等舊 API。iPad 只允許直向（`UISupportedInterfaceOrientations` 只有 Portrait），iPhone 不受影響。
- iPhone 14 Pro（iOS 27.2.1）實機：放大顯示＋大字級，清單正常。

## 影響
- 摺疊機展開時，從清單點錄音不再推入新頁，而是在右欄顯示；合起來時系統自動收回堆疊導覽。
- 其他分頁（裝置、診斷）還沒針對摺疊機調整。
