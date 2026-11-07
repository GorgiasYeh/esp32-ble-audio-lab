# 0008 板子到貨前的韌體架構

- 日期：2026-11-07
- 狀態：採用

## 背景
E0.6 已在 App 和虛擬裝置上走完整條流程，接下來要讓 ESP32 韌體照協定 v0.2 實作同樣的行為。板子還沒到，但 ESP-IDF 編譯不需要板子。要回答的問題：

- 怎麼在沒有板子的情況下，盡量確認韌體的行為正確？
- 到貨當天，怎麼只剩下硬體才能回答的問題（增益、天線、電流）？

## 選項
1. 裝置邏輯放哪：
   - (a) 直接寫在 ESP-IDF 的 `main/`，和 NimBLE、FreeRTOS 混在一起。
   - (b) 抽成純 C 元件（`bap_proto`、`bap_device`），硬體透過回呼接上；同一份程式碼也能在 Mac 上編譯執行。
2. 怎麼確認 C 和 Swift 對協定的理解一致：
   - (a) C 測試自己寫期望的 bytes。
   - (b) 由 Swift 實作產生位元組範例檔，C 測試逐 byte 比對。
3. 怎麼驗證 C 的裝置行為：
   - (a) 另寫一套 C 單元測試。
   - (b) 做一個 host 模擬器，用 stdin / stdout 代替 BLE，直接跑 Swift 的 `ProtocolSelfTest`（F8）。
4. Opus 編碼器：
   - (a) Espressif `esp_audio_codec`（預先編好的函式庫）。
   - (b) 自己編 libopus（BSD）。
5. E1 用的官方範例：(a) 複製進版控；(b) 用腳本從 `reference/` 複製後再改。

## 決定
- **1(b)**：`firmware/components/` 下放兩個元件：
  - `bap_proto`：編解碼、CRC32、`.baf` header。
  - `bap_device`：`VirtualDevice` 的 C 版，包含錄音狀態機、Control、即時串流與背壓、補傳、讀檔、刪除、按鍵與觸控、畫面模型。

  兩個元件都只用 C99 和 POSIX stdio。SD 卡掛上 FAT 後，`fopen` / `readdir` 在 ESP32 和 Mac 上是同一套 API。
- 執行緒規則：所有 `bap_device_*` 都在同一個 device task 上執行。NimBLE、音訊、按鍵各自的 task 只把事件丟進佇列。
- **2(b)**：`GoldenVectorTests.swift` 產生 `firmware/components/bap_proto/test/vectors.txt`（進版控）：
  - 57 組訊息位元組，加上 16 個解碼判定。
  - C 的 `test_bap_proto` 逐行比對。
  - 兩邊各自寫同一組輸入，以名稱對應；任何一邊多一個或少一個向量都會失敗。
  - 協定改版時，執行 `UPDATE_VECTORS=1 swift test --filter GoldenVectorTests` 重產。
- **3(b)**：`firmware/host_sim/bap_devsim` 由 `CFirmwareSelfTests` 驅動。
  - 22 項自我測試必須全過。
  - 另外測斷電恢復（`SIGKILL` 錄音中的程序後重開）和已結束段的補傳。
  - `firmware/host_sim/run-tests.sh` 一鍵執行。
- **4(a)**：`espressif/esp_audio_codec` 2.6.2。
  - API 是 `esp_opus_enc_*`。設定為 16 kHz、單聲道、20 ms、24 kbps VBR、VOIP 模式、complexity 5。
  - 不開 DTX，因為協定要求每 20 ms 一個 frame。
  - 授權是 Espressif Modified MIT，限用於 Espressif 晶片。編碼本來就在 ESP32 上做，App 端用 AudioToolbox 解碼（ADR 0005），所以沒有衝突。
  - 函式庫約占 139 KB flash。
- **裝置端檔案**：每段三個檔，都用 8.3 檔名。
  - `NNNNNNNN.BAF`：錄音（ble-gatt.md）。
  - `NNNNNNNN.MRK`：u32 標記陣列，每加一個就寫入。
  - `NNNNNNNN.INF`：結束時寫入 28 bytes 的摘要（frames、size、CRC、標記數）。
- **斷電恢復**：
  - 開機時，沒有 `.INF` 的 `.BAF` 視為上次中斷，從頭掃描完整的 frame，重新計算 CRC，再補寫 `.INF`。
  - 錄音中每 1 秒 `fflush`、每 10 秒 `fsync`，斷電最多損失約 1 秒。
  - session 編號存在 NVS，而且一定大於 SD 卡上現有的編號。
- **5(b)**：`scripts/prepare-e1.sh` 從 `reference/` 複製 `V2/11_FactoryProgram`，只把 Flash 從 4MB 改成 8MB。複製出來的 `firmware/e1_factory/` 不進版控（裡面有 4.5 MB 的字型、圖片和音樂 PCM）。

## 結果（2026-11-07）
- `bap_proto`：57 組位元組範例、16 個解碼判定全部與 Swift 相同。
- `bap_device`：透過 host 模擬器跑自我測試 22 / 22 通過；斷電恢復與補傳測試通過。`swift test` 共 73 個測試通過。
- 自我測試在板子到貨前就抓到兩個 C 的 bug：
  - 路徑緩衝區只有 96 bytes，`snprintf` 截斷後，`.BAF`、`.INF`、`.MRK` 變成同一個檔名。現在改為 256 bytes，截斷時當成錯誤處理。
  - 錄音的 stdio 緩衝區沒有定期寫出，`SIGKILL` 之後連 header 都沒有落地。現在改成上面的 flush 策略。
- `firmware/ble_audio` 以 ESP-IDF v5.5.6、esp32s3 編譯成功：
  - app 859 KB（4 MB 分割區的 20%）。
  - DIRAM 33%。
  - 藍牙約 190 KB、Opus 約 139 KB、`bap_device` 7 KB、`bap_proto` 3 KB。
- `firmware/e1_factory` 編譯成功（1.1 MB）。相依元件：lvgl 9.6.0、esp_codec_dev 1.5.4、button 4.2.3、shtc3 1.4.2、pcf85063a 1.1.1。

## 影響
- 板子到貨後的順序：
  1. E1：用 `prepare-e1.sh` 準備並燒錄出廠程式，確認四項硬體功能。
  2. 燒錄 `ble_audio`。
  3. 用 App 執行自我測試，22 項要全過。
  4. 進入 E2 / E3 / E4 量測。
- 協定或裝置行為要改時，`ble-gatt.md`、`VirtualDevice`、`bap_device`、`vectors.txt` 要一起改。`GoldenVectorTests` 和 `CFirmwareSelfTests` 會擋住不一致。
- 還沒做、等板子的項目：
  - 電子紙繪圖：`ui_changed` 目前只輸出到 log。
  - FT6336 座標讀取：目前只用 INT 判斷「有觸控」。
  - LED 極性。
  - BAT_ADC 電量。
  - PCF85063 RTC：`setTime` 目前寫進系統時間，重開機就失效。
  - ES8311 哪一個聲道有麥克風訊號、增益多少：依官方範例用雙聲道開啟並取左聲道，E2 確認。
  - Opus 的 CPU 佔用：韌體每 10 秒在 log 印出平均與最大編碼時間，E3 用。
  - BLE 實際的 MTU、PHY、連線間隔：連線時已要求 Data Length 251、2M PHY、15–30 ms，E4 從 log 記錄。
- `FATFS_FS_LOCK = 0`：錄音中補傳時，要另外開一個唯讀 `FILE` 讀正在寫的檔，FATFS 預設就允許。
