# 0007 協定自我測試（F8）

- 日期：2026-11-06
- 狀態：採用

## 背景
韌體要照 `docs/research/ble-gatt.md` 實作協定 v0.2。板子到貨後，需要一個快速、可重複的方式回答一個問題：這台裝置的行為和 App 的預期一致嗎？
`swift test` 只能測虛擬裝置。韌體要在 iPhone 上透過 BLE 測，而且測試不能弄壞使用者裝置上的錄音。

## 選項
1. 測試放哪裡：(a) 只寫成 `swift test`；(b) 放在共用套件，App 診斷頁一鍵執行，`swift test` 對虛擬裝置跑同一份。
2. 執行方式：(a) 沿用 App 的 queue 加回呼的狀態機；(b) async/await 依序執行，notify 由外部餵入，內部加鎖。
3. 要不要碰裝置上的檔案：(a) 用既有的檔案測讀檔；(b) 自己錄一段測試錄音，只讀、只刪這一段。
4. 測試期間 App 平常的邏輯怎麼辦：(a) 照常執行；(b) 暫停。

## 決定
- **1(b)**：`ProtocolSelfTest`（`shared/BLEAudioKit/Sources/BLEAudioKit/SelfTest.swift`）不依賴傳輸層。App 透過 `DeviceLink`（虛擬裝置、mac-sim、ESP32 都可以）執行它；`SelfTestTests` 用 `LoopbackLink` 對虛擬裝置跑同一份，必須 22 項全過。
- **2(b)**：寫成依序執行的腳本，讀起來就是規格的條列，容易對照 `ble-gatt.md`。每一步等回應最多 3 s，與規格的逾時相同。
- **3(b)**：開始前裝置必須在待機；錄音中就不開始錄，相關項目標為略過。測試錄音約 3 秒，驗完只刪除這一段，最後確認未同步段數回到測試前的值。
- **4(b)**：測試期間所有 notify 都交給自我測試。App 的即時存檔、自動同步、補傳都暫停，以免把測試錄音存下來，或被同步流程讀走刪掉。結束後重讀一次狀態，恢復正常運作。
- 驗收項目共 22 項：
  - 版本與狀態：getInfo、MTU、getStatus、setTime。
  - 錯誤處理：未知 opcode、指令過短、參數不足、狀態不允許。
  - setFault：依 capabilities 判斷，支援就要能設定，不支援就要回 `unsupported`。
  - 錄音：開始、標記、錄音中讀檔要被拒、補傳、停止、即時串流的 seq 連續且約每秒 50 個 frame。
  - 檔案：列檔、整檔讀取（CRC、`.baf` 內容與即時串流逐 frame 相同）、部分讀取、讀檔錯誤、標記、刪除。
  - 所有 notify 都解得開。
- 報告存成 Markdown，放在 App 的 `Documents/selftest/`，可以分享。

## 影響
- 板子到貨後的第一個驗收步驟是：iPhone 連上 ESP32，執行自我測試，22 項全過。失敗項目的說明會指出哪一條規格不符。
- 協定改版時，`ble-gatt.md`、`VirtualDevice`、`ProtocolSelfTest` 三者要一起改；`SelfTestTests` 會擋住不一致的情況。
- 自我測試不涵蓋：長時間穩定性、背景與通話情境（P5 實機測試）、故障注入下的容錯（P4 的端到端測試）。
