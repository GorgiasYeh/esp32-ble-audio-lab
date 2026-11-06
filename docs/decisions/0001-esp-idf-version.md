# 0001 ESP-IDF 版本選擇

- 日期：2026-11-06
- 狀態：採用（2026-11-06 安裝 v5.5.6 於 macOS 27.2 / Apple Silicon，`firmware/hello_world` 以 esp32s3 編譯成功）

## 背景
韌體以 Waveshare 官方範例（`reference/ESP32-S3-ePaper-1.54/02_Example/ESP-IDF/V2/`，觸控版使用 V2，見 `docs/hardware/board.md`）為起點，之後要複製 ES8311、FT6336、電子紙、SD 卡等 BSP 程式碼到 `firmware/`。版本差太多會遇到 API 不相容（例如 I2C 新舊 driver、`esp_codec_dev` 元件版本）。

官方範例 V2 各專案 `sdkconfig` 第一行記錄的產生版本：

| 範例 | 版本 |
|---|---|
| 01_ADC、02_PCF85063、03_SHTC3、04_SD_Card、07_BATT_PWR、10_LVGL_V9、12_RTC_Sleep | 5.5.1 |
| 05_WIFI_AP、06_WIFI_STA | 5.5.5 |
| 08_Audio_Test、09_LVGL_V8 | 5.4.3（但 `sdkconfig.defaults` 與 `CONFIG_IDF_INIT_VERSION` 為 5.5.1） |
| 11_FactoryProgram、13_FT6336_Test | 只有 `sdkconfig.defaults`，未記錄版本 |

`idf_component.yml` 只寫 `idf: '>=4.1.0'`，沒有實質限制。

ESP-IDF 目前（2026-11）的 release tag：v5.4.4、v5.5.6、v6.0.3、v6.1。

## 選項
1. **v5.5.6**：與官方範例同 minor（5.5），且是該系列最新的 bugfix 版。
2. v5.4.4：與 08_Audio_Test 最初產生的 5.4.x 相同，但其他範例都已升到 5.5。
3. v6.0.x / v6.1：最新，但官方範例沒有在 6.x 上驗證過，major 版本可能有破壞性變更（舊 driver 移除、元件相依性變動），出問題時難以分辨是板子還是 IDF 的問題。

## 決定
採用 **ESP-IDF v5.5.6**，以 `git clone -b v5.5.6 --recursive` 安裝到 `~/esp/esp-idf`，只安裝 `esp32s3` 工具鏈。

## 影響
- 官方範例可直接在同一 minor 版本上編譯，複製 BSP 時不必改 API。
- NimBLE、I2S std driver、`esp_codec_dev` 在 5.5 都可用，足以支撐 E2～E5。
- 之後若要升到 6.x，另開一份決策紀錄並重跑 E1 的板子測試。
- 自己的專案 `sdkconfig.defaults` 要把 Flash 設為 8MB、PSRAM 設為八線（`CONFIG_SPIRAM_MODE_OCT=y`），不要照抄範例的 4MB。
