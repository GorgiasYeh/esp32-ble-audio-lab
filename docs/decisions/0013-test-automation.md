# 0013 測試自動化：串口測試指令、Mac 接收工具、WAV 模式

- 日期：2026-11-15
- 狀態：採用

## 背景
E2–E4 剩下的項目大多是「錄一段很長的音、統計缺口與 CPU」或「同一段聲音用不同設定錄好幾次」。
每次都要人按 PWR、拿 iPhone 看數字、再把 log 拉回 Mac，很花時間，也不容易重現。

## 選項
1. 全部用 iPhone App：要人在場操作；拉 log 要 devicectl。
2. 加一條 BLE 測試指令：要改協定（v0.2 是韌體合約），而且 App 也要跟上。
3. **串口文字指令 + Mac 當 central**：不動協定；Claude 可以從終端機控制整個流程。

## 決定
採用 3。
- **串口測試指令**（`firmware/ble_audio/main/testcmd.c`）：從 USB Serial/JTAG 讀一行一行的文字。
  指令：`rec start`、`rec stop`、`press`、`long`、`touch [l|c|r]`、`bitrate <bps>`、`wav on|off`、`status`、`power`、`bonds [clear]`（ADR 0012：列出 / 清除綁定，清除 = 裝置上的「重置」）。
  - 走跟實體按鍵相同的入口（`bap_device_short_press` / `long_press` / `touch_at`），在 device task 上執行；協定與 `bap_device` 都不用改。
  - `rec stop` 只在錄音中才送長按（沒在錄時長按 = 關機）。
  - 不安裝 `usb_serial_jtag` 驅動：log 走 secondary console 直接寫 TX FIFO，驅動會搶 FIFO 和中斷。直接輪詢 RX FIFO（64 bytes）就夠打短指令。
  - 接著 USB 時每 20 ms 輪詢；沒接 USB 時每 1 s，不妨礙電池供電的輕睡眠。
  - 回應以 `CMD:` 開頭，方便腳本比對。
- **`tools/serial-log.py`**：把 log 加上時間寫檔，並把 FIFO 收到的每一行轉送給板子。開埠不動 DTR / RTS（否則會重開機），埠消失（deep sleep、重開）會自動重連。
- **`tools/mac-rx`**：重用 `BLEAudioKit` 的 `BLELink` + `StatsTracker`，Mac 當 central。`--start` 會連上後開始錄音、時間到停止。CSV 欄位與 App 的 rx log 相同（`app_state` 寫 `mac`），每段另存 `.baf`；`decode` 子指令把 `.baf` 轉成 WAV。板子同時只服務一個 central，iPhone 要先斷開。ADR 0012 之後連線要加密：Mac 第一次要在板子可配對時配對（出廠或「配對新手機」，Mac 與板子都確認數字），或用 `BAP_BLE_SECURITY=n` 編譯的韌體。
- **WAV 模式**（E2）：`wav on` 之後，每段錄音另外寫 `/sdcard/wav/S<session>.wav`（16 kHz / 16-bit / 單聲道，和 Opus 用同一份 PCM）。音訊 task 只把 PCM 丟進 PSRAM 的 128 KB stream buffer（約 4 s），由另一個 task 寫 SD，SD 偶爾卡住也不會讓 I2S 溢位。
- **`bitrate`**：改 Opus 位元率（6–64 kbps），下一段錄音生效（開始擷取時才開編碼器）。

## 影響
- 長時間測試可以無人值守：`serial-log.py` 在背景記錄，`mac-rx` 收串流，兩邊都有時間戳可對。
- 串口指令只有接著電腦才有人會送；不影響正式使用。
- WAV 檔不在協定的檔案清單內，要拔 SD 卡到電腦讀。
