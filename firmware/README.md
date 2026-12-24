# firmware

ESP-IDF 專案，版本見 `docs/decisions/0001-esp-idf-version.md`（v5.5.6）。架構見 `docs/decisions/0008-firmware-before-board.md`。

## 環境
```sh
. ~/esp/esp-idf/export.sh   # 每個新 shell 執行一次
```

## 內容
| 資料夾 | 內容 |
|---|---|
| `components/bap_proto/` | 協定 v0.2 的 C 編解碼、CRC32、`.baf` header（純 C99）；`test/vectors.txt` 由 Swift 產生 |
| `components/bap_device/` | 裝置邏輯（`VirtualDevice` 的 C 版）：錄音、Control、串流與背壓、補傳、讀檔、斷電恢復（C99 + POSIX stdio） |
| `host_sim/` | `bap_devsim`：在 Mac 上執行 `bap_device`，以 stdin / stdout 代替 BLE，給 Swift 自我測試用 |
| `ble_audio/` | 正式韌體：NimBLE GATT + ES8311 收音 + Opus（`esp_audio_codec`）+ SD 卡 + PWR 鍵 / 觸控 / LED + 電子紙（ADR 0009） |
| `hello_world/` | E0 工具鏈驗證 |
| `e1_factory/` | E1 用的官方出廠程式（`scripts/prepare-e1.sh` 產生，不進版控） |

## 不需要板子的測試
```sh
firmware/host_sim/run-tests.sh
```
1. `bap_proto` 與 Swift 的位元組範例逐 byte 比對。
2. 編譯 `bap_devsim`，跑 `CFirmwareSelfTests`：
   - 22 項協定自我測試
   - 斷電恢復
   - 已結束段的補傳

協定改版後，用下面的指令重產位元組範例（產生器在 `shared/BLEAudioKit/Tests/BLEAudioKitTests/GoldenVectorTests.swift`）：
重產後也要跑 Android 的 `cd android && ./gradlew :core:test`（Kotlin 逐字比對同一份檔案，ADR 0021）。
```sh
cd shared/BLEAudioKit && UPDATE_VECTORS=1 swift test --filter GoldenVectorTests
```

## 編譯韌體
```sh
scripts/fetch-reference.sh   # 只要一次：電子紙波形表在建置時從官方範例抽出
cd firmware/ble_audio
idf.py set-target esp32s3   # sdkconfig 已記錄，只有第一次需要
idf.py build
idf.py -p /dev/cu.usbmodem* flash monitor   # 板子到貨後；按住 BOOT 再上電進下載模式
```

`ble_audio` 執行時的結構：
- **device task**（core 0）：擁有 `bap_device`。其他 task 只丟事件到佇列，包括 Control 寫入、訂閱、Opus frame、按鍵、觸控。每 10 ms 處理一次補傳和檔案分塊，並更新 LED。
- **NimBLE host**（core 0）：GATT 的四個 characteristic。Status 的 Read 值是 device task 更新的快照。
- **audio task**（core 1，stack 32 KB）：讀 ES8311，16 kHz 雙聲道取左聲道，Opus 編碼成 20 ms frame。不錄音時可播放：讀 `.BAF`、Opus 解碼、複製成雙聲道寫到 ES8311（ADR 0010）。
- **keys / touch task**：PWR 短按 < 1 s、長按 1.5 s；FT6336 INT 下降緣。
- **display task**（core 0）：把 `bap_ui_t` 畫成 1-bit 畫面（`ui_draw.c`）後刷到電子紙（`epd.c`）。開機與關機全刷，平常局刷，每 10 次局刷全刷一次。

電子紙字型在建置時由 `scripts/make-epd-font.swift` 產生（macOS CoreText、PingFang TC），只抽 `ui_draw.c` 字串常值裡用到的字。在 Mac 上預覽所有畫面：
```sh
firmware/ble_audio/preview/run.sh   # 輸出 firmware/ble_audio/build/preview/screens.png
```

錄音存在 SD 卡的 `/sdcard/rec/`，每段三個檔：`NNNNNNNN.BAF` 錄音、`.MRK` 標記、`.INF` 結束摘要。App 同步完送 `deleteFile` 後，檔案不會立刻刪除，只在 `.INF` 標為已同步；剩餘空間低於 60 分鐘時，才從最舊的已同步段開始刪（ADR 0010）。

裝置上試聽：待機時觸控 → 資訊頁 → 再觸控，就會播放最近一段。播放中觸控或按 PWR 會停止。

## E1：官方出廠程式
```sh
scripts/prepare-e1.sh        # 從 reference/ 複製 V2/11_FactoryProgram，Flash 改 8MB
cd firmware/e1_factory && idf.py set-target esp32s3 && idf.py build
```

## hello_world
```sh
cd firmware/hello_world
idf.py build
```
