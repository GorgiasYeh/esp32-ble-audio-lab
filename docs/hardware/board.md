# ESP32-S3-Touch-ePaper-1.54

## 規格
| 項目 | 內容 |
|---|---|
| SoC | ESP32-S3-PICO-1-N8R8，Xtensa LX7 雙核 240MHz |
| 記憶體 | 8MB Flash、8MB PSRAM、512KB SRAM |
| 無線 | 2.4GHz Wi-Fi (b/g/n)、Bluetooth 5 LE，板載天線 |
| 螢幕 | 1.54 吋黑白電子紙 200×200，SPI，全刷約 2s、局刷約 0.3s |
| 觸控 | FT6336，I2C |
| 音訊 | ES8311 codec，板載麥克風，MX1.25 喇叭接頭 |
| 其他 | PCF85063 RTC、SHTC3 溫濕度、TF 卡槽（FAT32） |
| 電源 | Type-C、MX1.25 3.7V 鋰電池接頭、充電管理 |
| 按鈕 | BOOT、PWR（可程式化） |
| 擴充 | 2×6 2.54mm 排母（USB、UART、I2C、GPIO） |

## 腳位
所有值都已對照**範例設定檔**與**觸控版電路圖**兩個來源，一致才填入。

簡寫：
- **SCH** = `reference/ESP32-S3-ePaper-1.54/04_Hardware/Schematics/ESP32-S3-Touch-ePaper-1.54-Schematic.pdf`（單頁；右下角有 GPIO 對照表）
- 以下範例路徑相對於 `reference/ESP32-S3-ePaper-1.54/02_Example/ESP-IDF/`（repo commit `aaf395c`，2026-09-20）
- **CFG** = `V2/13_FT6336_Test/main/user_config.h`（觸控專用範例）
- **FAC** = `V2/11_FactoryProgram/components/port_bsp/epaper_config.h`（出廠程式，含觸控）
- **AUD** = `V2/08_Audio_Test/components/codec_board/board_cfg.txt`（`Board: S3_ePaper_1_54` 段）
- **PWR** = `V2/08_Audio_Test/components/board_power_bsp/board_power_bsp.cpp`

| 功能 | 訊號 | GPIO / 值 | 出處 |
|---|---|---|---|
| ES8311 I2S | MCLK | 14 | AUD:83；SCH（I2S_MCLK） |
| | BCLK（SCLK） | 15 | AUD:83；SCH（I2S_SCLK） |
| | WS（LRCK） | 38 | AUD:83；SCH（I2S_LRCK） |
| | DOUT（ESP→codec DSDIN，喇叭） | 45 | AUD:83；SCH（I2S_DSDIN） |
| | DIN（codec ASDOUT→ESP，麥克風） | 16 | AUD:83；SCH（I2S_ASDOUT） |
| ES8311 控制 | I2C SDA / SCL | 47 / 48（與共用 I2C 匯流排相同） | AUD:82；CFG:33-34；SCH（ES8311_SDA→SDA） |
| | I2C 位址 | 7-bit **0x18**（esp_codec_dev 寫成 8-bit `0x30`） | SCH（U10 旁標 0x18）；`../Arduino/08_Audio_Test/src/esp_codec_dev/device/include/es8311_codec.h:18`；`V2/08_Audio_Test/components/codec_board/codec_init.c:418` |
| 音訊電源 | PA_EN（範例叫 `Audio_PWR_PIN`） | 42，**低電位 = 開**（驅動 P-MOS Q6 AO3401 開 PAVCC，供 codec PVDD/DVDD 與功放） | CFG:23；PWR:31-37；SCH（PA_EN→Q6→PAVCC） |
| 功放使能 | PA_CTRL | 46，NS4150B（U11）的 CTRL 腳；範例 `pa_gain: 6`、`use_mclk: 1` | AUD:84（`pa: 46`）；SCH（PA_CTRL） |
| 共用 I2C | SDA / SCL | 47 / 48，`I2C_NUM_0` | CFG:5, 33-34；SCH |
| | PCF85063 RTC 位址 | 0x51；RTC_INT 接 GPIO5 | CFG:42；SCH |
| | SHTC3 位址 | 0x70 | CFG:43 |
| FT6336 | I2C SDA / SCL | 47 / 48（共用匯流排） | CFG:33-34；SCH（EPD_TP_SDA/SCL→SDA/SCL） |
| | I2C 位址 | 0x38 | CFG:44；FAC:47 |
| | INT | 21（下降緣中斷、內部上拉） | CFG:17；`V2/13_FT6336_Test/main/main.cpp:24-28`；SCH |
| | RST | 7（拉高→拉低→拉高，各 100ms） | CFG:18；`V2/13_FT6336_Test/main/ft6336_bsp.cpp:43-48`；SCH |
| 電子紙 | SPI host | `SPI2_HOST` | CFG:4 |
| | SCK / MOSI | 12 / 13 | CFG:13-14；SCH |
| | CS / DC | 11 / 10 | CFG:11-12；SCH |
| | RST / BUSY | 9 / 8 | CFG:15-16；SCH |
| | EPD3V3_EN | 6，**低電位 = 開**（P-MOS Q2） | CFG:22；PWR:23-29；SCH |
| SD 卡 | 介面 | SDMMC **1-bit**、高速模式，掛載 `/sdcard` | `V2/04_SD_Card/components/sdcard_bsp/sdcard_bsp.c:27-35` |
| | CLK / CMD / D0 | 39 / 41 / 40（電路圖網名 SD_CLK / SD_MOSI / SD_MISO） | `sdcard_bsp.c:13-15`；FAC:38-40；SCH |
| 按鈕 | BOOT | 0，10K 上拉、**按下 = 低**；也是 deep sleep 喚醒腳 | CFG:26, 30；SCH（Key1、R1） |
| | PWR | 18（BAT_KEY），10K 上拉、**按下 = 低**；同時可在電池模式下觸發開機 | CFG:27；SCH（Key2、R58、D8/D9） |
| 電源控制 | BAT_Control（電池供電保持） | 17，**高電位 = 保持供電**（推 T2 8050） | CFG:24；PWR:39-45；SCH |
| 電池電壓 | BAT_ADC | 4（R21/R38 200K/200K 分壓，讀值 ×2） | SCH |
| LED | LED_G | 3 | FAC:28；SCH |
| 其他 | USB D- / D+ | 19 / 20 | SCH |
| | UART TXD / RXD | 43 / 44 | SCH |

仍待確認（板子到貨後 E1 實測）：
- ES8311 用 I2C scan 確認回應 0x18。
- BAT_ADC 分壓比 1/2 是從電路圖電阻值推算，需用萬用電表對照。

## 注意
- 觸控版只有一個版本；非觸控版有 V1/V2 之分，範例不通用。
- 官方範例 repo 1.2.0 版（2026/04/16）起支援觸控版（見 repo `README.md` Change log）。
- **觸控版用 `02_Example/ESP-IDF/V2/` 的範例。** 依據：
  - 只有 V2 有觸控專用範例 `V2/13_FT6336_Test`（V1 沒有）。
  - V1 與 V2 的程式碼完全相同，差別只在 `sdkconfig*`：V2 開了 `CONFIG_SPIRAM_MODE_OCT=y`（八線 PSRAM），對應本板的 ESP32-S3-PICO-1-**N8R8**。V1 沒設這項，等於預設的四線模式，不符合本板。
  - 觸控版沒有獨立的 Kconfig 選項或 `#define` 開關；觸控支援就是 FT6336 驅動 + `EPD_TP_INT_PIN`/`EPD_TP_RST_PIN` 兩個腳位，出現在 `V2/13_FT6336_Test` 與 `V2/11_FactoryProgram`（`components/app/user_app.cpp:59-89`）。
  - 上述「觸控版 = V2」是從範例內容推論，repo 沒有一句話明講，**待確認**（可查官方 wiki）。
- 音訊範例透過 `set_codec_board_type("S3_ePaper_1_54")`（`V2/08_Audio_Test/components/audio_bsp/audio_bsp.c:20`）從 `board_cfg.txt` 取腳位；用到音訊前要先把 GPIO42（PA_EN，開 PAVCC）拉低，否則 ES8311 沒電、I2C 也找不到它。
- 命名差異：範例的 `Audio_PWR_PIN`（42）＝電路圖的 `PA_EN`；範例 board_cfg 的 `pa: 46` ＝電路圖的 `PA_CTRL`。只錄音不放音時，GPIO46 可保持關閉省電。
- 官方範例的 `sdkconfig.defaults` 都設 `CONFIG_ESPTOOLPY_FLASHSIZE_4MB=y`，本板其實是 8MB，自己的專案要改成 8MB。
- 範例 `sdkconfig` 產生自 ESP-IDF 5.4.2～5.5.5 不等，詳見 `docs/decisions/0001-esp-idf-version.md`。
- `02_Example/XiaoZhi/` 是小智 AI 韌體，與本專案無關，不參考。
- TF 卡須格式化為 FAT32。

## 資料來源
- 產品頁：https://www.waveshare.com/esp32-s3-epaper-1.54.htm?sku=34211
- 文件：https://docs.waveshare.com/ESP32-S3-ePaper-1.54
- 範例：https://github.com/waveshareteam/ESP32-S3-ePaper-1.54（備援 gitee）
- 電路圖：`reference/ESP32-S3-ePaper-1.54/04_Hardware/Schematics/ESP32-S3-Touch-ePaper-1.54-Schematic.pdf`
  （本機看圖：`swift scripts/pdf-render.swift <pdf> <輸出資料夾> 6`，用內建 PDFKit 轉 PNG + 文字層）

## 機構尺寸（為 3D 列印外殼準備）
來源：官方 wiki 的 Product Dimensions 圖（單位 mm）。官方圖畫的是**原廠白色外殼**，不是裸板。

| 項目 | 數值 | 備註 |
|---|---|---|
| 原廠外殼外形 | 39.80 × 53.00 × **16.90** | 圓角 R4.50 |
| 螢幕可視區 | 27.80 × 27.80 | 下緣距外殼底 14.30 |
| 背面兩顆螺絲中心距 | 28.10 | 位於背面上方兩角 |
| 2×6 排母開孔 | 長 16.50；下緣距底 16.10；距右緣 4.00 | 2.54mm 間距 |
| 背面標籤區 | 22.00 × 34.00；下緣距底 9.50 | |
| 重量 | 35 g（含電池版） | 產品頁 |

元件位置（官方 HW 圖，從**背面**看，橫放）：天線在左上角；喇叭（盒式）佔左側一條；TF 卡槽左下；USB-C、麥克風、SHTC3 在右側；BOOT／PWR 按鈕在下緣；2×6 排母、喇叭與電池 MX1.25 座在上緣。

**待實測**（官網沒有數字，需用游標卡尺量）：
- 裸 PCB 長寬厚（從照片估約 48 × 36 mm，**不可直接用**）。
- 螢幕＋觸控層＋PCB＋最高元件的總厚度；2×6 排母高度（一般約 8.5mm，是最厚的元件）。
- 喇叭盒、電池的長寬厚（電池容量官網未標）。
- PCB 固定孔位置與孔徑。
