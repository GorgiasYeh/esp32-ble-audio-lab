# 0011 待機省電與自動關機

- 日期：2026-11-13
- 狀態：採用（輕睡眠的實際電流待量測）

## 背景
E1.5 之前韌體完全沒有電源管理：
- CPU 一直跑 240 MHz。
- BLE 不論在做什麼，都用最快的連線間隔（15–30 ms），廣播固定 100–200 ms。
- PWR 鍵每 10 ms 輪詢一次，device task 也每 10 ms 醒一次。

裝置大部分時間是待機（等著錄音），用電池時這段時間的耗電決定續航。手邊沒有電流表，只能先依規格與 log 判斷，之後再補量測。

## 選項
1. 自動降頻 + 輕睡眠（esp_pm、tickless idle、BLE modem sleep）。
2. 待機放慢 BLE 連線間隔，加 slave latency。
3. 待機切斷音訊 codec 電源（PA_EN，GPIO42）。
4. 久未連線就放慢廣播。
5. 待機且沒連線一段時間後自動關機。

## 決定
做 1、2、4、5。3 先不做（見下）。

### 待機的定義
`bap_device` 決定什麼是待機：開機中，而且沒有在錄音、播放、傳檔或補傳。資訊頁也算待機。狀態改變時呼叫 `ops.standby_changed`，韌體據此切換以下設定。host 測試：`CStandbyTests`。

### 1. 降頻與輕睡眠（`power.c`）
- `esp_pm_configure`：最高 240 MHz、最低 80 MHz，允許自動輕睡眠。
- 工作中拿著 `ESP_PM_CPU_FREQ_MAX` 與 `ESP_PM_NO_LIGHT_SLEEP` 兩把鎖（Opus 編碼、I2S、SD 都維持原樣），只在待機時放開。
- BLE 控制器：modem sleep mode 1。板上 ESP32 沒有 32 kHz 晶振，低功耗時脈用主晶振，睡眠時主晶振保持供電（省得比較少，但不需要改硬體）。
- 喚醒源：PWR 鍵與觸控 INT 都改成低電位中斷，同時是輕睡眠的 GPIO 喚醒源。PWR 鍵改成「等中斷、按下後才 10 ms 輪詢」。待機時 device task 最多每秒醒一次（`STANDBY_POLL_MS`）。
- **GPIO 隔離**：S3 的硬體勘誤 workaround（`ESP_SLEEP_GPIO_RESET_WORKAROUND`）會強制開啟 `PM_SLP_DISABLE_GPIO`，睡眠時停用所有 GPIO。BAT_Control（GPIO17）一浮接，用電池時就會斷電。所以這些腳都用 `gpio_sleep_sel_dis` 排除：
  - 所有 `out_pin`（BAT_Control、PA_EN、功放、EPD 電源、LED、觸控 RST）
  - 電子紙 RST / DC / CS
  - 按鍵與觸控 INT
- **USB**：USB Serial/JTAG 在輕睡眠中不能用。開 `USJ_NO_AUTO_LS_ON_CONNECTION`：接著電腦時不睡（燒錄、看 log 照常，但仍會降頻），只有用電池時才真的睡。
- 驗證：待機中每 60 秒 log「過去 N 秒輕睡眠 X%」（`esp_pm_light_sleep_register_cbs` 累計實際睡眠時間）。接 USB 時應為 0%。

### 2. 待機連線參數（`ble.c`）
- 快速：15–30 ms、latency 0、timeout 4 s（錄音串流、傳檔）。
- 待機：100–125 ms、latency 4（裝置每 5 個事件才醒一次，約 0.6 s）、timeout 5 s。
- 兩組都符合 Apple Accessory Design Guidelines：
  - 最小間隔 ≥ 15 ms
  - 最小間隔 + 15 ms ≤ 最大間隔
  - 最大間隔 ×（latency + 1）≤ 2 s
  - 3 倍以上小於 supervision timeout
- 剛連上的 10 秒維持快速（服務探索、MTU、訂閱、清單同步），之後如果是待機才放慢。
- 代價：待機時 App 下的指令最多慢約 0.6 s。開始錄音或同步時，立刻換回快速。
- 實測：iPhone 14 Pro 接受，log 為「連線間隔 125.00 ms、latency 4、timeout 5000 ms」。

### 4. 廣播
- 開機或斷線後 100–200 ms，持續 60 秒；之後改成 1022.5 ms（Apple 建議的間隔之一），一直廣播。
- 代價：手機離開超過一分鐘後再回來，重連可能要多等約 1 秒。

### 5. 自動關機
- `bap_device_config_t.auto_off_ms`，預設 10 分鐘。
- 條件：待機、沒有連線、這段期間沒有按鍵或觸控。錄音中、播放中、連著手機時都不關。
- 關機流程和長按相同：先畫「已關機」，電池供電時斷電，USB 供電時 deep sleep。

### 畫面
待機提示列改成「長按 PWR 關機省電」，中間改成「短按 PWR 錄音」。

### 為什麼 3 不做
- 停止錄音或播放時，`esp_codec_dev_close` 已經讓 ES8311 進入 power-down（`es8311_suspend`），功放也關了。待機時 codec 只剩幾十 µA。
- 切斷 PA_EN 電源後，ES8311 的暫存器全部會消失，要整個重新 `init_codec`。但 `deinit_codec()` 會連 I2C 匯流排一起刪掉，觸控（FT6336）和 ES8311 共用這條匯流排。
- 結論：可能只省不到 0.1 mA，卻要冒觸控失效、開始錄音變慢、開頭被切掉的風險。等有電流表量到 codec 待機電流確實可觀時再做。

## 影響
- 接著 USB 時看不到輕睡眠的效果，只會降頻。要驗證輕睡眠，得用電池供電；或者暫時關掉 `USJ_NO_AUTO_LS_ON_CONNECTION`，此時 USB log 會中斷，燒錄要按住 BOOT 再上電。
- 輕睡眠相關的風險主要在 GPIO。新增輸出腳時，要記得 `gpio_sleep_sel_dis`（用 `out_pin` 就會自動做）。
- 開機 log 長期存在的 `i2c.master: this port has not been initialized`，是 `init_codec` 建立匯流排前先檢查它存不存在而印出的，無害。
- 待量測：待機電流（USB 接著 / 電池、連線 / 未連線）、輕睡眠比例、續航。
