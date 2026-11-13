# 實驗計畫

每個實驗都有驗收條件，過了才往下一個。結果記在各實驗的「結果」欄。

## E0 工具鏈準備（不需要板子）
- [x] 安裝 ESP-IDF，記錄版本到 `docs/decisions/0001-esp-idf-version.md`（v5.5.6，`~/esp/esp-idf`）
- [x] `idf.py set-target esp32s3 && idf.py build` 編譯 hello_world 成功（`firmware/hello_world`）
- [x] 執行 `scripts/fetch-reference.sh` 抓官方範例，找出觸控版對應的範例（`02_Example/ESP-IDF/V2/`）
- [x] 從範例整理腳位到 `docs/hardware/board.md`（ES8311 I2S/I2C、FT6336、電子紙 SPI、按鈕、SD）

**驗收**：hello_world 編譯通過；board.md 腳位表填完。
**結果**：2026-11-06 通過。ESP-IDF v5.5.6；hello_world.bin 163 KB；腳位已與電路圖交叉確認，剩 ES8311 I2C scan、BAT_ADC 分壓待 E1 實測。

## E0.5 BLE 接收端原型（不需要板子）
- [x] `mac-sim/`：Mac 用 CBPeripheralManager 假裝成裝置，每 20ms 推一個假 Opus 封包（含序號）（`./run.sh`）
- [x] `ios/`：iPhone 掃描、連線、訂閱 Notify，統計收到的封包數、遺失數、吞吐量（模擬器編譯通過，待實機）
- [x] 測 App 進背景、鎖螢幕時是否持續接收（2026-11-06，T1–T3 皆 0 遺失）
- [ ] 測**通話中**是否持續接收（打 / 接電話 5 分鐘）— **延後**，之後再測

測試步驟與記錄欄位見 `docs/research/e05-test-checklist.md`。

**驗收**：前景 / 背景 / 通話中 10 分鐘，序號無缺口。
**結果**：

2026-11-06｜iPhone 14 Pro / iOS 27.0.1｜Mac：macOS 27.2（mac-sim）｜MTU 515｜距離約 1 m（RSSI -36 dBm）｜log：`recordings/e05-logs/rx-20261106-095145.csv`（不進版控）

| # | 情境 | 時長 | 預期 | received | lost | max_gap | gap 次數 | 斷線 | 平均 KB/s | 跳空 >2s | log 檔 | 判定 / 備註 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| T1 | 前景 | 10 分 | 30000 | 30018 | 0 | 0 | 0 | 0 | 3.50 | 無 | rx-20261106-095145 | 通過（09:52:30–10:02:30） |
| T2 | 背景 | 10 分 | 30000 | 29994 | 0 | 0 | 0 | 0 | 3.50 | 無 | rx-20261106-095145 | 通過（10:03:03–10:13:03，Safari 在前景；中途短暫鎖屏 17 秒亦無缺口） |
| T3 | 鎖定螢幕 | 10 分 | 30000 | 30014 | 0 | 0 | 0 | 0 | 3.51 | 無 | rx-20261106-095145 | 通過（10:16:30–10:26:30，全程 protected_data=0） |
| T4 | 通話：接聽 | 5 分 | 15000 | | | | | | | | | 延後 |
| T5 | 通話：撥出 | 5 分 | 15000 | | | | | | | | | 延後 |

說明：received 與預期差幾十包來自 1 秒取樣邊界，seq 缺口統計為 0。附帶觀察：重裝 App 時 iOS 以狀態還原接手既有連線，資料未中斷（T7 雛形）。
小結：自訂 GATT Notify（無 AVAudioSession）在前景、背景、鎖屏各 10 分鐘皆無缺口；通話情境（最關鍵）待測。

## E0.6 虛擬裝置與完整使用流程（不需要板子）
目標：板子到貨前，在 iOS 模擬器 / mac-sim 上把「開始錄音 → 即時串流 → 停止 → 檔案傳回 App」整條流程做完，實機只需讓韌體照同一份協定實作。
架構見 `docs/decisions/0002-virtual-device-architecture.md`；裝置端操作見 `docs/decisions/0003-device-interaction.md`、`docs/research/device-ux.md`。

功能清單：
| # | 功能 | 階段 |
|---|---|---|
| F1 | 錄音控制（開始 / 停止、session id，裝置與 App 皆可觸發，狀態以裝置為準） | P2 |
| F2 | 即時串流（Opus frame + session / seq / 時間戳） | P2 |
| F3 | 裝置端存檔（每 session 一檔，模擬 SD；斷線照錄） | P3 |
| F4 | 斷線補傳（seq 範圍補送、App 去重排序） | P4 |
| F5 | 檔案傳輸（列檔、分塊 offset + CRC、續傳、確認後刪除） | P3 |
| F6 | 裝置狀態（電量、剩餘空間、錄音狀態、對時） | P2 |
| F7 | 故障注入（掉包率、隨機斷線、降速） | P4 |
| F8 | 協定自我測試（App 內腳本化驗收，板子到貨先跑） | P5 |
| F9 | 裝置端 UI（實體按鍵、觸控標記、電子紙畫面模型、模擬器內虛擬電子紙） | P2 |

階段：
- [x] **P0 地基**：Protocol / 統計抽成共用 Swift 套件；定義 `DeviceLink`；`VirtualDevice` + `LoopbackLink`；現有 App 改用新架構
  驗收：iOS 模擬器內連上虛擬裝置收到假封包；`swift test` 通過
  結果：2026-11-06 通過。`shared/BLEAudioKit` 15 個測試通過；iPhone 17 模擬器連虛擬裝置 MTU 247、356 包 0 遺失、3.50 KB/s；mac-sim 改用 VirtualDevice 後 iPhone 可連（MTU 515）。BLE 路徑實機回歸待 iPhone 連上時補測。
- [x] **畫面討論**：定案 `docs/research/device-ux.md` 的畫面、按鍵對應、刷新策略（P2 前完成）
  - 2026-11-06 定案：PWR 短按開始 / 長按停止、時長只到分鐘、離線 LED 慢閃、BOOT 保留給下載模式；ADR 0003 改為採用
- [x] **P1 協定 v0.2**：指令 / 回應 / 錯誤碼 / session 與檔案模型 / 裝置主動事件 / 標記事件，寫進 `ble-gatt.md`
  驗收：規格可作為韌體合約，涵蓋 F1–F9 所需訊息
  結果：2026-11-06 完成。`ble-gatt.md` v0.2（含功能對照表與位元組範例）、ADR 0004；`BLEAudioKit` 新增 `ProtocolV2`（編解碼、CRC32、`.baf` header），12 個測試全過（共 27 個）。App / 虛擬裝置仍用 v0.1，P2 遷移。
- [x] **P2 錄音與即時串流**：F1、F2、F6、F9；虛擬裝置用真實音訊（合成訊號或固定 WAV → Opus）
  驗收：模擬器內用虛擬電子紙按鍵開始 / 標記 / 停止，App 存成可播放檔案，兩邊狀態一致
  結果：2026-11-06 通過（iPhone 17 模擬器）。PWR 短按開始 → 觸控 2 次標記 → 長按停止：App 存成 `S1-….baf`，1100 frames（22.0 s）、0 遺失、標記 0:14 / 0:16，與裝置的 sessionStopped frames 相同；平均 59.4 B/frame（66 KB）。播放解碼正常（來源 demo-zh.wav），匯出 m4a 22.0 s / 48 kbps / 160 KB。`swift test` 42 個通過。
  未測：BLE 路徑（iPhone 連 mac-sim）待 iPhone 連上時補測；mac-sim 麥克風來源（ADR 0005 選用）未做。
- [x] **P3 檔案傳輸**：F3、F5
  驗收：錄完後把裝置上的檔案完整拉回 App，CRC 一致；中途斷線可續傳
  結果：2026-11-06 通過（iPhone 17 模擬器）。錄音中兩次「模擬超出藍牙範圍」：即時串流存檔 5287 frames、缺 890 frame（兩個缺口 326 + 564）。長按停止後 App 自動同步：listFiles → readFile 319 KB（約 6.8 s，虛擬裝置每 10 ms 送 2 塊 ≈ 48 KB/s）→ CRC32 `C006166F` 相符 → getMarkers → 覆蓋原本的檔 → deleteFile；清單顯示「已從裝置同步」、缺 0 frame，裝置回到 0 段未同步。`swift test` 54 個通過，其中端到端測試（虛擬裝置 + LoopbackLink + `FileSyncClient`）在傳檔途中斷線、重連後從已收到的 offset 續傳，兩個檔案 byte 完全一致。
  未測：模擬器內「同步中」斷線續傳只在單元／端到端測試驗過（檔案太小，手動來不及切）；BLE 路徑同 P2。
- [x] **P4 補傳與容錯**：F4、F7
  驗收：10% 掉包 + 隨機斷線下，最終檔案完整無缺口
  結果：2026-11-06 通過（iPhone 17 模擬器）。決策見 ADR 0006。
  - 設定：「故障注入」選 10% 掉包、斷線約每 10 秒，以虛擬裝置 PWR 錄 86.6 秒（4331 frames）。
  - 故障：錄音期間約 12 次斷線，每次中斷約 0.5–0.8 秒；另有大量單一 frame 遺失。
  - 補傳：送出 297 個 resend，補回 788 frame；其中 19 次因補傳封包本身也被丟掉而逾時，下一輪再要回來。停止時，即時串流的檔已缺 0 frame。
  - 同步：讀回 254 KB，期間缺塊立刻重讀 114 次，約 5 秒完成；CRC 相符後取代 App 端的檔，裝置回到 0 段未同步。
  - 測試：`swift test` 65 個通過。端到端測試設定為 10% 掉包、約每 0.4 秒斷線、錄 3 秒；即時串流加補傳的 frame 與裝置完全相同，讀回的檔逐 byte 相同，連跑 3 次皆通過。
  - 協定修改：新的 `readFile` / `resend` 取代進行中的同類請求（不再回 `busy`）。
  - 未測：BLE 路徑（mac-sim 上斷線故障無效）；降速只在單元測試驗過。
- [ ] **P5 實機與自我測試**：F8；mac-sim 換新架構；iPhone 重跑背景 / 鎖屏 / 通話（含 E0.5 延後的 T4、T5）
  - [x] mac-sim 換新架構（2026-11-06）。P0 起已是 `VirtualDevice` + CBPeripheralManager 轉接，協定 v0.2、傳檔、補傳都跟著共用套件。這次補上：
    - 終端機按鍵操作：`p` / `l` / `t` 分別是 PWR 短按、PWR 長按、觸控。
    - 電子紙畫面與 LED 的文字輸出。
    - 關機時停止廣播並移除 service；故障注入「斷線」改用移除 service 0.5 秒來模擬。
    - `BLELink` 處理 Service Changed：失去 service 時回到探索並重新訂閱。
    - 已在 Mac 上驗證：按鍵、畫面輸出、關機／開機時的廣播與 service。iPhone 端的重新探索待實機驗證。麥克風來源（ADR 0005 選用）沒做。
  - [x] F8 協定自我測試（2026-11-06，ADR 0007）。`ProtocolSelfTest` 放在共用套件，App 診斷頁一鍵執行，報告存成 Markdown 可分享。
    - 22 項，依 `ble-gatt.md` 逐條驗：版本、狀態、對時、錯誤碼、錄音、標記、補傳、即時串流 seq 與速率、列檔、整檔與部分讀取（CRC、內容與即時串流逐 frame 相同）、刪除、notify 格式。
    - 只動自己錄的約 3 秒測試段；裝置不在待機就不錄，相關項目標為略過。測試期間 App 的即時存檔、自動同步、補傳暫停。
    - 結果：iOS 模擬器（虛擬裝置）22 / 22 通過，約 3.5 秒；`swift test` 68 個通過（含 `SelfTestTests`：全過、不動其他檔案、錄音中拒絕開始、MTU 不足會報錯）。
    - 未測：透過 BLE 對 mac-sim、ESP32 執行。
  - [ ] iPhone 實機：mac-sim 跑自我測試、Service Changed 重新探索、背景 / 鎖屏 / 通話（T4、T5）
  驗收：自我測試全數通過

已定：
- 檔案傳輸 v0.2 只傳已結束的段（ADR 0004）。
- App 端存檔（ADR 0005）：**原始 Opus 當正本**（保留裝置傳回的 `.baf`，可用 CRC 對帳）；「分享／匯出」時才轉 `.m4a`（AAC）。
- AudioToolbox 可編解碼 Opus（2026-11-06 macOS 實測：16 kHz、20 ms frame、24 kbps → 每 frame 30–94 bytes、平均 62；解碼正常）。iOS 端 P2 再確認；不需 libopus。
- 虛擬裝置音訊來源：合成訊號（測試）+ `say` 產生的 WAV（模擬器展示）+ 麥克風（只在 mac-sim，選用）（ADR 0005）。

P2 前的待決事項已全部定案。

**驗收**：P0–P5 全部通過。
**結果**：

## E0.7 韌體先寫、先編譯（不需要板子）
目標：到貨當天只剩燒錄和硬體量測。架構與結果見 `docs/decisions/0008-firmware-before-board.md`。
- [x] C 版協定層 `firmware/components/bap_proto`：與 Swift 產生的 `vectors.txt` 逐 byte 比對（57 組 + 16 個解碼判定）
- [x] C 版裝置邏輯 `firmware/components/bap_device` + host 模擬器 `firmware/host_sim`：Swift 的協定自我測試 22 / 22 通過；斷電恢復、補傳測試通過
- [x] 正式韌體 `firmware/ble_audio`：NimBLE GATT、ES8311 + Opus（`esp_audio_codec`）、SD 卡、PWR 鍵 / 觸控 / LED，esp32s3 編譯成功
- [x] E1 用的官方出廠程式：`scripts/prepare-e1.sh` 準備，編譯成功

**驗收**：`firmware/host_sim/run-tests.sh` 全過；`ble_audio` 與 `e1_factory` 編譯成功。
**結果**：2026-11-07 通過。
- `swift test` 73 個通過（新增 `GoldenVectorTests` 2 個、`CFirmwareSelfTests` 3 個）。
- `ble_audio` 大小 859 KB（4 MB 分割區的 20%）、DIRAM 33%；其中 Opus 約 139 KB。
- 自我測試在燒錄前就抓到 C 版的兩個 bug：路徑截斷、斷電時緩衝區沒寫出。
- 等板子：電子紙繪圖、觸控座標、LED 極性、電量、RTC、麥克風聲道與增益、Opus CPU 佔用、BLE 實際參數。

## E1 板子上電
- [x] 確認板子型號與晶片（N8R8）（2026-11-13：ESP32-S3-PICO-1 rev v0.2、Flash 8MB XMC、PSRAM 8MB AP_3v3、USB-Serial/JTAG）
- [x] 燒官方範例：電子紙顯示、觸控座標、按鈕、SD 卡讀寫（`scripts/prepare-e1.sh` 準備 `firmware/e1_factory`）
  - 2026-11-13：先把原廠 Flash 整顆備份到 `backups/`（8 MB，不進版控），再燒 `e1_factory`。
  - 開機 log：PSRAM 8 MB 測試 OK、PCF85063 OK、SHTC3 ID 0x0887、ES8311 I2C 有回應且 codec 開啟成功（I2C scan 待辦結案）、電子紙 SPI 與 LVGL 啟動。CPU 160 MHz（出廠程式設定）。
  - 手動：電子紙顯示正常；PWR 單擊切頁、BOOT 長按全白頁、BOOT 單擊喇叭有聲；PWR 雙擊進觸控測試頁，點按有反應。
  - **SD 卡未測**（沒插卡，`sdmmc_init_ocr` 逾時 0x107 屬預期）。插卡後：卡片握手通過，但 `f_mount` 回 13（FR_NO_FILESYSTEM），卡不是 FAT 格式。在 Mac 重新格式化成 FAT32（MBR）後，`ble_audio` 掛載成功：SDHC、249,737,216 sectors（約 128 GB），`/sdcard/rec` 建立正常；觸控四角對應的 X/Y 方向留到 `ble_audio` 用 log 確認。
  - 附帶：出廠程式全雙工時 I2S RX 為 slave，log 警告 mclk/bclk 比 3 < 4；`ble_audio` 只錄音，E2 時確認自己的 MCLK 倍率。
- [x] 燒 `firmware/ble_audio`，App 執行協定自我測試 22 項全過
  - 2026-11-13 第 1 次（報告 `recordings/e1/selftest-20261113-163148.md`）：**21 / 22**，8.3 秒。#13「錄音中補傳」失敗。原因：ESP-IDF FATFS 只 `fflush` 不夠，另開的讀取端看到目錄項的舊檔案大小而 EOF。修法：`handle_resend` 補一個 `fsync`，host 測試全過。其他觀察：錄 6.3 s 共 313 frames（49.5 frames/s）、檔案 16321 bytes（約 52 B/frame）；128 GB 卡的剩餘分鐘超過 uint16，狀態回 65535。
  - 2026-11-13 第 2 次（`recordings/e1/selftest-20261113-163435.md`）：**22 / 22 通過**，5.1 秒。錄 3.3 s 共 165 frames（49.0 frames/s）、8579 bytes；序列埠 log 確認「補傳完成 session=2 到 seq 9」；整檔 8579 bytes 讀回約 0.18 s（約 47 KB/s）。錄音中的局刷不影響串流。
  - 2026-11-13：已燒錄並開機（esp32-0.1.0，CPU 240 MHz）。無 SD 卡時正確降級（開始錄音回 storage_error）；ES8311 slave 模式啟動；NimBLE 廣播「BLEAudio」。log 有一行 `i2c.master: this port has not been initialized`，隨後 codec 取得 master handle 成功，待查是否無害。自我測試待插 SD 卡後執行。
  - 2026-11-13：iPhone 14 Pro 以 BLE 連上，顯示韌體 esp32-0.1.0、協定 v0.2，**MTU 515**。電子紙繪圖尚未實作（開機關掉 EPD 電源，畫面停在出廠程式最後一頁）。
  - 2026-11-13：電子紙繪圖完成（ADR 0009）：自繪 1-bit framebuffer + 建置時由 PingFang 產生的點陣字，`preview/run.sh` 可在 Mac 預覽。實測全刷 2110 ms、局刷 576 ms。同次 log 的 BLE 參數：2M PHY、MTU 527、連線間隔 30 ms、latency 0、timeout 4 s（iPhone 14 Pro，App 自動重連）。

**驗收**：四項功能都正常。
**結果**：2026-11-13 通過（觸控座標方向除外）。
- 晶片：N8R8。
- 出廠程式：電子紙、按鍵、喇叭、觸控都正常。
- `ble_audio`：BLE（2M PHY、MTU 527、30 ms）、SD（128 GB FAT32）、ES8311 錄音 + Opus、電子紙繪圖（ADR 0009）都正常。
- 自我測試 22 / 22。實機抓到一個 host 測不到的 bug：FATFS 要 `fsync` 才讀得到。
- 留給後續：觸控 X/Y 方向、LED 極性、電量 ADC、RTC 斷電保持、`i2c.master` 初始化警告、局刷 576 ms 比規格慢。

## E2 收音
- [ ] ES8311 設定 16kHz / 16-bit / 單聲道，錄 WAV 到 SD
- [ ] 三種情境各錄 3 分鐘：近距離講話、桌上 1.5m 外講話、房間播 Podcast
- [ ] 同時用 iPhone 錄同一段比較
- [ ] 丟給語音辨識比較錯字率

**驗收**：1.5m 情境的辨識結果可用（標準待定，先與 iPhone 對比）。
**結果**：

## E3 Opus 壓縮
- [ ] 在 ESP32-S3 上用 Opus 編碼（16kHz、20ms frame、16–32 kbps）
- [ ] 量測 CPU 佔用、每 frame 大小、記憶體使用
- [ ] 編碼後存 SD，電腦解碼回放確認音質

**驗收**：即時編碼不掉 frame；24 kbps 音質可辨識。
**結果**：

## E4 BLE 串流
- [ ] NimBLE 自訂 GATT（Audio Notify / Control Write / Status Notify），規格見 `docs/research/ble-gatt.md`
- [ ] 協商 MTU、2M PHY、連線間隔，記錄實際值
- [ ] iPhone 接收後解碼、存檔回放
- [ ] 重測 E0.5 的背景與通話情境（換成真實板子）

**驗收**：30 分鐘串流無缺口；通話中不中斷。
**結果**：

## E5 斷線補傳
- [ ] 裝置端 SD 環形緩衝，每個封包帶序號與 RTC 時間戳
- [ ] 斷線期間持續寫 SD；重連後 App 用 Control 要求補傳缺口
- [ ] 即時串流與補傳同時進行，App 端去重、排序

**驗收**：走出範圍 2 分鐘再回來，最終音檔完整無缺口。
**結果**：

## E6 續航
- [ ] 量測錄音 + BLE 串流時的電流
- [ ] 實測滿電可連續錄多久

**驗收**：記錄實測數字。
**結果**：
