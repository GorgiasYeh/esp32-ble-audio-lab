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
- 後續追蹤（2026-11-13 整理）：
  - [x] 觸控 X/Y 方向：x 小 = 左、y 0–199（E1.5 實測）
  - [x] `i2c.master` 警告：`init_codec` 建立匯流排前先檢查而印出，無害（ADR 0011）
  - [x] 局刷 576 ms：SPI 只佔約 2 ms，其餘是面板波形時間，軟體端沒得省（ADR 0010 補充）
  - [x] LED 極性：**低電位 = 亮**（2026-11-15 使用者實測：舊韌體錄音時滅、待機時亮，與假設相反；`board.h` 改 `LED_ON_LEVEL 0`）
  - [x] 電量 ADC：2026-11-15 接上（GPIO4 / ADC1 CH3、12 dB、×2，照官方 `V1/01_ADC_Test`；粗略鋰電池曲線換算百分比，每 10 s 量一次）。接 USB + 電池時讀到 4.07–4.10 V，合理。**沒有電表，未校正**；放電曲線校正留到 E6
  - [ ] RTC 斷電保持（PCF85063）：2026-11-15 讀寫已接上（存 UTC；對時寫入、開機讀回，2024–2035 以外或 OS 旗標當作未設定；出廠時讀到 2056 年）。重開機、deep sleep 後時間都正確。**完全斷電保持待測**：使用者決定與電池測試一起延後

## E1.5 裝置端試聽（E2 前插入）
- [x] 同步後保留錄音，空間不夠才從最舊的已同步段刪（ADR 0010；協定線路格式不變）
- [x] 不用 App 觸發：資訊頁觸控播放最近一段；播放中觸控 / PWR 只停止
- [x] host 測試 `CPlaybackTests` 3 項（保留、播放中按鍵、回收順序）
- [x] 完整播放器：觸控三區（上一段 / 暫停 / 下一段）、PWR 退出、播完自動接下一段（`testPlayerNavigatesNewestFirst`）
- [x] 實機：喇叭播放正常、換段、暫停、播完接下一段、退出（2026-11-13）
- [x] Swift `VirtualDevice` 跟上保留與播放器，App 模擬器面板可試聽（2026-12-08，`VirtualPlaybackTests`）

**驗收**：錄完不開 App，在板子上就聽得到剛錄的內容。
**結果**：2026-11-13 通過。不開 App 就能在板子上逐段試聽（4 段已同步保留的錄音實測換段、暫停、自動接續、退出都正常）。留給後續：自動增益（大聲處破音）。
- 2026-11-13：韌體編譯並燒錄（999 KB），開機掃描正常（「0 段未同步、0 段已同步保留」）。
- 2026-11-13：音量 60 太小聲 → 音量 80 + 數位增益 ×8。log 顯示原始峰值常到滿刻度，短段截斷 12%（大聲處會破音；自動增益暫不做）。
- 2026-11-13：觸控座標實測：左緣 x≈0、右緣 x≈190，y 0–199，三區判斷正確。局刷 576 ms；原本每 10 次局刷插入一次 2.1 s 全刷，播放器內改為延後。
- 同日修 App：同一段出現兩筆。原因是即時串流存檔時裝置名稱還是空字串（App 啟動時就抄下來），同步時比對不到同一段；改成每段開始時才讀名稱，並自動清掉內容相同的舊重複檔。

## E1.6 待機省電（E2 前插入）
- [x] 待機狀態與自動關機（待機、沒連線、沒操作 10 分鐘），host 測試 `CStandbyTests`
- [x] 降頻 + 輕睡眠（esp_pm、BLE modem sleep），按鍵與觸控改成中斷 + GPIO 喚醒（ADR 0011）
- [x] 待機連線參數 125 ms / latency 4（iPhone 實測接受）、廣播 60 秒後放慢到約 1 s
- [x] 待機畫面提示「長按 PWR 關機省電」
- [x] 實機：按鍵、觸控、錄音、同步在省電模式下都正常（2026-11-13 log）
- [ ] 電池供電驗證輕睡眠（目前沒有電流表）— 2026-11-15 加了串口 `power` 指令（待機每 60 s 記一筆輕睡眠比例與電池電壓在 RAM，插回 USB 不重開機即可讀出），不需要電流表；使用者決定**延後**

**驗收**：待機時功能不受影響；有電流表後量到待機電流明顯下降。
**結果**：
- 2026-11-13（USB 供電，只有降頻、沒有輕睡眠）：觸控換段 / 暫停、PWR 退出、錄音含標記、App 同步、長按關機都正常。每次離開待機都馬上換回 30 ms 連線，回到待機後約 0.3–1.6 s 換成 125 ms / latency 4。log 裡的 `i2s_channel_disable … not been enabled` 在這次修改前就有（全雙工 I2S 關閉另一個方向時印出），無害。
- 2026-11-13：USB 供電時長按關機後又自己開機。原因是 1.5 s 就觸發關機、手還按著，deep sleep 被同一個 PWR 低電位立刻喚醒。改成等 PWR 放開才睡；開機 log 印開機原因。修正後實測關機 13 分鐘都沒有自己醒來。

## E1.7 配對與加密（ADR 0012）
### P1 配對 + 綁定 + 加密 characteristic + 配對畫面
- [x] `bap_device` 配對畫面：數字比對、PWR 短按確認 / 長按取消、25 s 逾時、錄音 / 播放中拒絕；host 測試 `CPairingTests`（6 項）
- [x] NimBLE：SC only、DisplayYesNo、bonding（NVS，最多 3 支，滿了刪最舊）；Control / Status 要求加密 + 認證；未加密不送任何 notify；連上後主動 Security Request
- [x] 電子紙配對畫面（進入時全刷）；`menuconfig` 的 `BAP_BLE_SECURITY`（預設開，關閉時狀態列顯示「不安全」）
- [x] 序列埠 `bonds` / `bonds clear`（合併 testcmd.c 後接上；實機待試）
- [x] 實機：iPhone 第一次連線兩邊顯示同一組數字，確認後連線正常（2026-11-16）
- [x] 實機：重開機、走遠再回來自動重連，不再比對（2026-11-16：supervision timeout 斷線、燒錄後重開機都自動重連並加密）
- [ ] 實機：未配對的工具（LightBlue）讀 Status / 寫 Control 失敗、收不到 notify
- [ ] 實機：裝置上長按取消、逾時 → 手機顯示配對失敗；錄音中的配對要求被拒絕
- [x] 整檔讀回速度與加密前比較（E1 約 47 KB/s）— 2026-12-17 iPhone 14 Pro、加密連線：328 KB 花 13.0 秒（**25 KB/s**，其中前 1.9 秒還在慢速間隔）；快速間隔下約 28 KB/s。iPhone 給的間隔是 30 ms（E1 量 47 KB/s 時較短），差距主要在這裡，不是加密。
  - 修正前是 **7 KB/s**：停止錄音的瞬間進入待機、送出慢速連線參數，0.1 秒後傳檔要快速時被拒絕（`EALREADY`）且被忽略，整段傳檔都在 125 ms 間隔（30 分鐘錄音同步要 7 分鐘）。改成記住被拒絕的要求，前一次更新完成就補送（`ble.c` `s_params_pending`）。

**驗收**：陌生裝置讀寫不到資料；iPhone 數字比對一次後自動重連。
**結果**：
- 2026-11-16（iPhone 14 Pro，App 未修改）：連上後裝置主動 Security Request，iPhone 立刻跳出配對；兩邊都是 602336，PWR 確認後加密完成：認證、綁定、金鑰 16 bytes，NVS 存下 1 / 3。MTU 527、2M PHY 與加密前相同。
- 發現：配對時連線已被待機省電切到 125 ms / latency 4，確認後約 3 s 才完成加密 → 改成未加密前維持快速連線參數。log 的畫面名稱少了「配對」→ 已補。
- 2026-11-16 續（同一份 log，`recordings/pair-p1.log`）：斷線（0x208 supervision timeout）後 iPhone 自動重連，連上約 1 ms 就用舊金鑰加密完成，**不再數字比對**（重開機後重連尚未測）。
- 發現：連上就送的 Security Request 跟 iPhone 自己發起的加密撞在一起，30 s 後 SMP 逾時（ENC_CHANGE status=13），連線本身沒斷 → 改成連上 1.5 s 後還沒加密才送（`SECREQ_MS`）。待下次燒錄確認不再出現。
- 2026-11-16 P2 第一次燒錄**開機就當機**（LoadProhibited 迴圈）：`bap_device_create` 在 `ble_start` 之前就問綁定數，NimBLE 的 store 鎖還沒建立 → `ble_bond_count` 在 NimBLE 就緒前回 1（不可配對），就緒時 `on_sync` 通知 `bonds_changed` 重新讀。host 測試抓不到（devsim 的綁定數是普通變數）。log：`recordings/pair-p2.log`。

### P2 配對模式、只認已綁定、廣播旗標、重置
- [x] `bap_device`：出廠 / 已綁定・一般 / 配對模式（3 分鐘）；資訊頁下方「連線設定」→ 配對新手機、重置（確認頁，只清配對、錄音保留）；可配對時 LED 雙閃；host 測試 `CPairingModeTests`（6 項）
- [x] NimBLE：連線名額 2（先到先用，第二條加密完成就斷開）；10 s 內沒加密就踢除（配對中延長）；不可配對時拒絕新配對、REPEAT_PAIRING 忽略
- [x] 廣播：service UUID + 名稱 `BLEAudio-XXXX`；**拿掉了 manufacturer data**（見 P3 結果）；變成可配對時重新快速廣播
- [x] 電子紙：等待配對、連線設定、重置確認（Mac 預覽確認版面）
- [x] 編譯：安全開 / 關兩種設定都過（2026-11-16）
- [ ] 實機：一般模式下第二支手機 / LightBlue 讀寫不到、也卡不住名額（10 s 被踢）
- [ ] 實機：配對模式加第二支手機；第一支在用時第二支被斷開、第一支斷線後第二支自動連上
- [x] 實機：重置 → 回到出廠（等待配對畫面）、錄音還在；觸控「連線設定」條的位置（`TOUCH_Y_FLIP = 0` 正確，下緣 y ≈ 190）

### P3 App 首次設定（AccessorySetupKit）、解除配對、異常恢復
- [x] 協定 v0.3：Control `0x06 unpair`（golden vector 兩邊共用、C / Swift 測試全過）；裝置回 ok 後 300 ms 刪掉這支手機的綁定
- [x] mac-sim：characteristic 要求加密（`--no-security` 可關）；收到 `unpair` 時斷線
- [x] App：部署目標 iOS 18；Info.plist `NSAccessorySetupKitSupports` / `NSAccessorySetupBluetoothServices`；`AccessorySetup`（選擇器、移除配件）；BLELink 設定後只連那一台（`retrievePeripherals(withIdentifiers:)`，不掃描）
- [x] App：裝置頁「新增裝置 / 解除配對」、配對失敗與「裝置已重置」提示（`CBError.peerRemovedPairingInformation` → 停止自動重連）；診斷頁「移除裝置並重新設定」
- [x] 編譯：iOS 模擬器與實機目標都過（未簽章）；模擬器沒有配件選擇器，只能看到開發模式
- [x] 實機：App 從零設定（選擇器 → 數字比對 → 自動連上）（2026-11-16，測試版與正式 App 都過）
- [x] 實機：App 解除配對 → 兩邊都清掉 → 重新設定（2026-11-16）
- [x] 實機：裝置重置 → App 顯示「裝置已重置」（`peerRemovedPairingInformation`，停止自動重連）→ 重新設定成功
- [ ] 實機：iPhone 設定裡移除配件 → 裝置配對模式重新加
- [ ] 實機：`ProtocolSelfTest` 22 項在加密連線下全過
- [x] 正式 App 只用 AccessorySetupKit（拿掉一般藍牙權限；沒選過裝置就不掃描）

**結果**（2026-11-16，iPhone 14 Pro，log `recordings/pair-p2b.log`、`pair-p2c.log`、`pair-p3.log`）：
- 重置：板子清除綁定、錄音保留、回到等待配對；App 立刻收到 `Peer removed pairing information`，顯示「裝置已重置」並停止重連。
- 選擇器第一次打不開：App 有一般藍牙權限又有 CBCentralManager 在運作 → "CBManagers active with global permissions" → 打開選擇器前先暫停 BLELink。
- 選擇器打開後**找不到板子**（忘記裝置、測試版只用 AccessorySetupKit 都一樣）；同時間 mac-sim 找得到 → 差別在廣播 → 拿掉 company `0xFFFF` 的 manufacturer data 後立刻找到。
- 選擇器配對：板子顯示數字、PWR 確認 → 綁定 1 / 3 → 選擇器斷線 → App 用 `bluetoothIdentifier` 連上並直接加密，getInfo / setTime / getStatus 正常。
- 解除配對（測試版 App）：板子刪綁定、回到出廠；App 移除配件成功，但逾時又呼叫一次 `removeAccessory` → 顯示 "Unable to remove accessory"（已修：只處理一次）。同時發現正式 App 靠舊的一般藍牙權限在背景掃描並連上板子（已修：`scanWithoutTarget = false`）。
- 正式 App（只用 AccessorySetupKit、原地更新保留錄音）：新增裝置 → 數字比對 → 綁定 1 / 3 → 用 identifier 連上、直接加密，指令正常。

## E2 收音
- [x] ES8311 設定 16kHz / 16-bit / 單聲道，錄 WAV 到 SD（2026-11-15，串口 `wav on`，ADR 0013）
- [x] 三種情境各錄 3 分鐘：近距離講話、桌上 1.5m 外講話、房間播 Podcast（真人兩項由使用者 2026-11-14 實測、未留數據；Podcast 2026-11-15 自動錄）
- [x] ~~同時用 iPhone 錄同一段比較~~ **省略**（2026-11-15）：原本是因為「可用」沒有標準才拿 iPhone 當基準；使用者已實測近距離與 1.5 m 皆可接受，以此為驗收
- [x] 丟給語音辨識比較錯字率（真人：使用者看辨識結果，主觀判定可接受；Podcast：本機 whisper，見結果）

**驗收**：1.5m 情境的辨識結果可用（標準待定，先與 iPhone 對比）。
**結果**：
- 2026-11-14 使用者實測（開發板、真人講話）：近距離與 1.5 m 的辨識結果都可以接受（主觀判定、沒有數據）。**驗收以此通過**。
- 2026-11-15 WAV 模式（ADR 0013）：`wav on` 後每段另寫 `/sdcard/wav/S<session>.wav`，與 Opus 用同一份 PCM。3 分鐘約 5.9 MB，寫檔溢出 0 bytes；同時寫 WAV 時 Opus 編碼平均 7.8 ms、最大 10.6 ms，不掉 frame。
  - 實測抓到並修正兩個 bug：(1) 停止剛好落在編碼期間時跳過關檔（S34、S35 的 WAV 壞掉），改成在音訊迴圈開頭統一收尾；(2) `serial-log.py` 開埠先放 DTR 會讓板子重開機（`USB_UART_CHIP_RESET`），改成不動 DTR / RTS。
  - SD 卡只在開機時掛載：開機後才插卡，開始錄音會回 `storage_error`（已修：執行中補掛載，ADR 0014）。
- 2026-11-15 **房間播 Podcast**：Mac 喇叭（音量 31）播股癌 EP714 第 5:00 起 3 分鐘，板子在約 0.5 m 外，16 / 24 / 32 kbps 各錄一次（session 33 / 38 / 37），BLE 皆 0 缺口。板子錄到的音量偏小（每 20 ms 中位數約 -43 dBFS、峰值 -3 dBFS）。
  - 本機辨識（whisper.cpp large-v3-turbo，`tools/asr-cer.py`；參考答案 = 同一模型辨識原始音檔）：WAV 16 k 那次 33.2%、32 k 那次 22.7%；Opus 16 k 37.7%、24 k 54.9%、32 k 31.7%。錯誤大多是**刪除**（小聲的段落整段被跳過），而且兩次未壓縮 WAV 就差 10 個百分點，**這組 CER 受播放音量 / whisper 跳段主導，分不出位元率**，只當參考。
  - 注意：whisper 加 `--prompt`「繁體中文逐字稿」時，板子錄音會整段幻覺（輸出歌詞作者名之類）；不加 prompt、先 `dynaudnorm` 才正常。
  - log：`recordings/e-stage/`（`serial-bitrate*.log`、`serial-e2.log`、`run-*.txt`、`sd-wav/`、`mac-rx/`、`*.asr.txt`，不進版控）。
- 2026-11-13 初步（Opus 路徑，`ble_audio` 錄音 → App 匯出 m4a → 語音辨識）：安靜房間內近距離、1.5 m 皆清楚，辨識正常。尚未做：有背景聲的情境、WAV 對照、與 iPhone 的字錯率比較。

## E3 Opus 壓縮
- [x] 在 ESP32-S3 上用 Opus 編碼（16kHz、20ms frame、目前 24 kbps、complexity 5；E0.7 寫好、E1 上板）
- [x] 量測 CPU 佔用、每 frame 大小、記憶體使用（數字見結果；長時間錄音的數字待補）
- [x] 編碼後存 SD，電腦解碼回放確認音質（App 讀檔 → 匯出 m4a 播放；E2 初步辨識正常）
- [x] 位元率比較：16 / 24 / 32 kbps 各錄同一段，聽感 + 辨識結果（配合 E2 的 WAV 對照）（2026-11-15，見結果；維持 24 kbps）
- [x] 長時間（≥ 30 分）錄音的 CPU / 記憶體穩定性（2026-11-15，與 E4 30 分鐘串流同一次，見結果）

**驗收**：即時編碼不掉 frame；24 kbps 音質可辨識。
**結果**：
- 2026-11-15 **位元率比較**（E2 的 Podcast 錄音，串口 `bitrate` 指令切換）：

  | 位元率 | 實際 | 對數頻譜距離 LSD（全頻 / 0–4 kHz / 4–7.8 kHz） | 本機辨識 CER（Opus） |
  |---|---|---|---|
  | 16 kbps | 39.5 B/frame ≈ 15.8 kbps | 6.91 / 5.97 / 7.75 dB | 37.7% |
  | 24 kbps | 59.5 B/frame ≈ 23.8 kbps | （WAV 留在 SD 卡，待補） | 54.9% |
  | 32 kbps | 79.0 B/frame ≈ 31.6 kbps | 5.30 / 3.89 / 6.42 dB | 31.7% |

  LSD 是板子 SD 上的原始 PCM 對 Opus 解碼（`tools/spectral-compare.py`，對齊延遲 4 ms），越小越接近原音；16 → 32 kbps 主要改善 0–4 kHz。波形 SNR 只有 3–4 dB、沒有參考價值（16 kHz 的 Opus 走 SILK，不保留波形）。CER 分不出位元率（原因見 E2）。決定：**維持 24 kbps**（真人講話已可接受；32 kbps 每小時多約 3.6 MB、BLE 多 33% 流量）。
- 2026-11-15 **30 分鐘穩定性**（與 E4 同一次、24 kbps、每 10 s 一筆，共 181 筆）：編碼平均 7.51 → 7.59 ms（全程）、最大 9.27 ms（< 20 ms），讀取逾時 0；內部 heap 93.8–94.0 KB 持平（開機以來最低 44.3 KB，是開機階段），沒有洩漏。PSRAM 從 8.10 MB 階梯下降到 7.73 MB，停止後回到 8.11 MB：這是 `bap_device` 補傳用的每 frame offset 索引（4 B/frame，`realloc` 倍增），不是洩漏。**副作用**：倍增時要同時放得下新舊兩塊，容量從 3000 起倍增，到 768,000 frame（3 MB）要再長成 6 MB 時共需約 9 MB，超過 PSRAM，所以單段錄音約 **4.3 小時**就可能配置失敗而自動停止（推算，未實測）；已改成固定大小分塊（ADR 0014，見下一筆）。log：`recordings/e-stage/serial-30min.log`。
- 2026-11-13（240 MHz、complexity 5、24 kbps）：編碼每 frame 平均 7.5–7.6 ms、最大 8.7 ms（20 ms 的 frame，約佔一顆核心 37%），讀取逾時 0（不掉 frame）。每 frame 約 52 bytes（6.3 s 共 313 frames、16321 bytes，含 1 byte 長度）。錄音中內部 heap 剩約 108 KB、PSRAM 剩約 8.2 MB。24 kbps 安靜環境辨識正常（E2 初步）。
- 2026-11-15（host 測試，ADR 0014）：錄音中的 frame 位置索引改成分塊（每塊 65,536 格 / 256 KB，不再用 `realloc` 加倍）。以前推估錄到約 4.3 小時（768,000 frames，加倍時要同時有 3 MB + 6 MB）就會自動停止；改了以後記憶體線性成長，PSRAM 夠錄約 11 小時。host 測試推 1.1M frames，補傳全部正確。板子上還沒測長時間錄音。
- 2026-11-15 **實機驗證合併版韌體**（`main` d6a7e71）：開機、串口指令、錄 1 分鐘（session 40，2994 frames）+ WAV（59.9 s、0 丟失）、App 自動同步皆正常；錄音中 PSRAM 固定在 7.85 MB（第一塊索引 256 KB 先配好，不再倍增）。熱插拔：執行中拔卡 → 下一個指令偵測到「SD 卡沒有回應，卸載」、`rec start` 不會開始；插回 → 下一個指令「SD 卡插入，已掛載」、重新掃描（保留 32 段），`rec start` / `rec stop` 正常（session 41）。卡槽空著時每次嘗試回 `ESP_ERR_TIMEOUT`（每 2 s 最多一次，屬預期）。跨過 65,536 frame（約 22 分）的分塊邊界只在 host 測試驗過。log：`recordings/e-stage/serial-merged.log`。
- 2026-11-15（ADR 0014）：SD 卡改成執行中也會補掛載：開機後才插卡，App 的下一個指令或下一次按鍵、觸控就會掛上，可以直接開始錄音。拔卡會偵測到並卸載。韌體已編譯，板子上待驗證。

## E4 BLE 串流
- [x] NimBLE 自訂 GATT（Audio Notify / Control Write / Status Notify / File Notify），規格見 `docs/research/ble-gatt.md`；實機自我測試 22 / 22（E1）
- [x] 協商 MTU、2M PHY、連線間隔，記錄實際值（見結果）
- [x] iPhone 接收後解碼、存檔回放（錄音分頁播放、匯出 m4a）
- [x] 前景連續串流 30 分鐘，序號無缺口（驗收條件）（2026-11-15，Mac 當接收端，見結果）
- [x] 重測 E0.5 的背景、鎖屏情境（換成真實板子）（2026-11-15，見結果）
- [ ] 通話中（接聽 / 撥出各 5 分鐘）不中斷 — E0.5 延後至今；2026-11-15 使用者決定**再延後**（仍是最關鍵的情境，E4 驗收的一半）

**驗收**：30 分鐘串流無缺口；通話中不中斷。
**結果**：
- 2026-11-13 實測參數（iPhone 14 Pro）：MTU 527（App 顯示 515 = 可用 payload）、2M PHY、連線間隔 30 ms / latency 0 / timeout 4 s；待機改為 125 ms / latency 4 / timeout 5 s（ADR 0011）。整檔讀回約 47 KB/s（E1 自我測試）。
- 2026-11-15 **實機背景 / 鎖屏**（iPhone 14 Pro、App 直接連板子、距離約 0.5 m、USB 供電；一段錄音 session 39，13:43:05–14:00:00，由串口 `rec start` / `rec stop` 觸發，來源記為 device）：

  | # | 情境 | 時段 | 時長 | 收到封包 | lost | 缺口次數 | 斷線 | stat 列最大間隔 |
  |---|---|---|---|---|---|---|---|---|
  | T1 | 前景 | 13:43:05–13:48:34 | 約 5.5 分 | 16471（含開始前） | 0 | 0 | 0 | 1.2 s |
  | T2 | 背景（Safari 在前景） | 13:48:35–13:53:07 | 4.5 分 | 13551 | 0 | 0 | 0 | 2.9 s（切到背景那一刻） |
  | T3 | 鎖屏（protected_data=0） | 13:53:07–13:59:48 | 6.7 分 | 20021 | 0 | 0 | 0 | 2.2 s |

  全段 50768 / 50768 frames、0 缺口、0 斷線，沒有用到補傳（`.baf` lost=0、complete=true）；停止後 App 自動同步這一段。stat 列有 3 次間隔超過 2 s（2.9 / 2.2 / 2.0 s），都在切換狀態附近，是 App 的 1 秒計時器被延後，seq 沒有缺口，所以**判定通過**。錄音中連線間隔維持 30 ms，停止後回到 125 ms / latency 4。log：`recordings/e-stage/iphone-logs/rx-20261115-134251.csv`、`recordings/e-stage/serial-e2.log`（不進版控）。
- 2026-11-15 **30 分鐘連續串流：90031 / 90031 frames、0 缺口**、0 重複、0 亂序、1 段（session 32，11:56:05–12:26:08，30.0 分，約 3.3–3.5 KB/s）。接收端是 Mac（`tools/mac-rx`，ADR 0013，`--start` 由 BLE 指令開始 / 停止），板子 USB 供電、距離約 0.5 m。log：`recordings/e-stage/mac-rx/rx-mac-20261115-115605.csv`、`recordings/e-stage/serial-30min.log`、`mac-S32.baf`（不進版控）。iPhone 端的背景 / 鎖屏 / 通話仍待測。
- 2026-11-15 試跑 1 分鐘（session 31）：3044 / 3044 frames、0 缺口；`.baf` 解碼成 WAV 60.9 s，平均 51.7 B/frame。

## E5 斷線補傳
> 2026-12-14 盤點：下面三項的程式在 E0.5 的 F3（斷線照錄）、F4（補傳）、F5（傳檔）就做好了，韌體、iOS、Android 都有，虛擬裝置與板子的協定自我測試通過。還沒勾是因為沒有用板子做「走遠再回來」的驗收。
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

## E7 App：轉文字與摘要（ADR 0016）
### P1 轉文字（先 Mac）
- [x] `NotesKit` target（iOS 26 / macOS 26）：`Transcript` 格式、`.baf` → PCM → `SpeechTranscriber`
- [ ] 確認 zh-TW 在 `supportedLocales`、模型下載成功（Mac 與 iPhone 各一次）— Mac 已確認（2026-11-17），iPhone 待 P3
- [x] `tools/notes-cli transcribe <檔案.baf>` 輸出逐字稿；跟 E2 的本機 whisper 用 `tools/asr-cer.py` 比字錯率
- [x] `swift test`：逐字稿 JSON 讀寫、標記換算時間（`NotesKitTests` 6 項）

**P1 結果**（2026-11-17，Mac，macOS 27.2）：
- `SpeechTranscriber` 支援 zh-TW、zh-CN、zh-HK、yue-CN、en-US 等；zh-TW 模型已安裝，不用另外下載。
- 速度：3 分鐘錄音約 2.4 秒轉完（約 75 倍速）。
- 字錯率（E2 的 Podcast 素材；參考答案 = whisper 辨識原始音檔，所以 Apple 辨識原始音檔也有 14.7%，這是兩個辨識器本身的差異，不全是錯）：

  | 錄音 | Apple（無前處理） | whisper（dynaudnorm） |
  |---|---|---|
  | 原始音檔 | 14.7% | （參考答案） |
  | Opus 16 kbps（S33） | 29.4% | 37.7% |
  | Opus 24 kbps（S38） | 26.4% | 54.9% |
  | Opus 32 kbps（S37） | 18.3% | 31.7% |

  - Apple 主要是**替換**（同音字、外文酒名），幾乎不會整段跳過；whisper 的錯誤大多是**刪除**（小聲段落跳過）。Apple 不需要先拉音量。
  - 句子之間沒有逗號句號（只有少數），摘要前不影響；App 顯示時可能要再斷句。
- `tools/asr-cer.py` 加了 `.txt` 模式：傳辨識結果文字檔就只算 CER，不跑 whisper。
- 另外發現：`firmware/host_sim/build/bap_devsim` 是 11/13 編的舊版，`swift test` 跑 C 版測試會失敗 32 項；重新 `cmake --build` 後 91 項全過。改了韌體後要先跑 `firmware/host_sim/run-tests.sh`。

### P2 摘要（先 Mac）
- [x] `Summarizer`：URLSession 打 Claude Messages API（`claude-sonnet-5-5`、structured outputs、`fallbacks: "default"`）
- [x] `tools/notes-cli summarize <逐字稿.json>`，金鑰讀環境變數
- [x] `swift test`：送出的 request 內容（假的 URLProtocol，不花錢）、回應解析、`stop_reason` 是 refusal / max_tokens 時的錯誤（`SummarizerTests` 8 項）

**P2 結果**（2026-11-17，Mac）：
- S37 的 Apple 逐字稿（3 分鐘、1139 字），標記放在 frame 4500（01:30）：`claude-sonnet-5-5`，effort medium，8.2 秒，輸入 2264 / 輸出 636 tokens，約 US$0.011。
- 品質：
  - 依標記分成兩段（「酒款介紹」、「標記 1：洽談過程與結果」），標題與總結正確。
  - 同音錯字有修正：白馬寶 → 白馬堡、梅落 → 梅洛、Cavinetfrank → 卡本內弗朗、歐頌寶 → 歐頌堡。
  - 抽查 2016、厚皮葡萄、1998、奶香等細節都在逐字稿裡，沒有編造；辨識爛掉的酒名（Centleveson、Oneoontachin）直接略過，沒有亂猜（照提示詞）。
  - 這段是 Podcast 閒聊，decisions、todos 都是空陣列，符合「沒有就空陣列」。
- 金鑰：存在 macOS 鑰匙圈（`security add-generic-password -s anthropic-api-key`），`~/.zshrc` 匯出成 `ANTHROPIC_API_KEY`。Claude Code 的指令不會讀 `~/.zshrc`，所以跑 notes-cli 時在指令裡直接從鑰匙圈讀。
  - 第一次貼上的金鑰少一個字元（107 字，正常是 108），API 回 401 `authentication_error: invalid x-api-key`；錯誤訊息直接指出是金鑰問題。

### P3 App
- [x] 最低版本 iOS 18 → 26（Xcode 專案連 `NotesKit`；Info.plist 加語音辨識用途說明）
- [x] `RecordingStore`：只讀錄音中繼資料（`RecordingMeta.isMetaFile`）、刪除 / 合併時一起刪逐字稿與摘要
- [x] 錄音詳細頁：播放、摘要、逐字稿（點一句從那裡播放）、標記、分享（m4a / 逐字稿 / 摘要 Markdown）
- [x] 錄完自動轉文字、同步回完整檔後重轉（轉到一半又被換檔就做完再轉一次）；「產生摘要」按鈕
- [x] 設定頁（錄音清單右上齒輪）：API key（Keychain，本機限定、不同步 iCloud）、測試連線（`GET /v1/models`，不花錢）
- [x] 編譯通過（iOS 26 模擬器 SDK）
- [x] 模擬器跑一次 UI（2026-11-17，iPhone 18 Pro 模擬器）
  - 虛擬裝置錄音（S1，0:29，標記 0:05）→ 自動同步 → 自動轉文字：跳出「轉文字失敗：這台裝置不能使用 SpeechTranscriber」。**模擬器沒有 SpeechTranscriber**（`isAvailable` 是 false），錯誤路徑正常；轉文字只能在 iPhone 上測。
  - 把 Mac 上 S37 的錄音、逐字稿、摘要放進模擬器 App 資料夾測畫面：清單顯示摘要標題與圖示；詳細頁摘要依標記分段；逐字稿每句有時間、標記列在 01:30；點一句會從那裡播放；分享 m4a（1.2 MB）、摘要 Markdown 都能開分享面板。
  - 修正：List 會把逐字稿按鈕的字染成藍色，改 `.buttonStyle(.plain)`。
  - 設定頁畫面正常（沒金鑰時「儲存」不能按）。存金鑰、測試連線、從 App 產生摘要要使用者自己貼金鑰測。
- [x] 錄音清單大字級與摺疊機版面（2026-11-19，ADR 0017）：標籤自動換行、輔助字級改上下排、`NavigationSplitView`（摺疊機展開時左右分欄）。模擬器 iPhone 18 Pro、iPhone Duo 與 iPhone 14 Pro 實機確認。
- [ ] iPhone：zh-TW 模型下載、錄完自動轉文字、從 App 產生摘要

**驗收**：用自己的聲音錄 5 分鐘（含 2 個標記），iPhone 上 1 分鐘內出逐字稿，摘要依標記分段、內容正確。
**結果**：

### P4 研究：辨識與摘要的替代方案（2026-11-18，Mac）
細節：`docs/research/stt-summary-apis.md` §1.1、§2.1。結論寫進 ADR 0016「後續驗證」。
- [x] Apple 裝置上模型摘要：`AppleSummarizer`（分段 → 每段整理 → 合併標題總結），`notes-cli summarize --engine apple [--budget 4096] [--permissive] [--chunk 800] [--points 8]`
  - 51 分鐘 podcast：4K 預算分 6 段、46 秒；Claude 13.9 秒、約 US$0.06，涵蓋整集結構，Apple 漏掉整段話題。
  - 預設安全過濾擋下 TED 演講（情緒勒索話題）；寬鬆過濾只在純文字輸出有效 → 加 `--permissive` 純文字＋解析模式。
- [x] OpenAI `gpt-transcribe` 字錯率：TED中文 人工文字稿當參考，Apple 4.2%、OpenAI 3.3%、本機 whisper 失敗（簡體＋重複幻覺）。
- [x] 摘要評分（12 點清單，先寫清單再看摘要）：Claude 10 / 9.6；Apple 最好 7.1（人工稿、切 800 tokens、8 點），實際流程（Apple 辨識稿）4.2。
- 結論：流程不變（Apple 辨識 → Claude 摘要）。
- OpenAI 金鑰：鑰匙圈 `openai-api-key`，`~/.zshrc` 匯出 `OPENAI_API_KEY`。**`security add-generic-password … -w` 互動輸入最多只收 128 字元**，OpenAI project key 有 164 字元會被截斷（API 回 401 invalid_api_key）；改用 `-w "$(pbpaste)"` 從剪貼簿存。
- [ ] 板子錄同一段 TED 演講（喇叭播放，在家做），看麥克風＋Opus 讓字錯率增加多少

### P5 App 裝置上摘要草稿（2026-11-19，ADR 0018）
Apple 裝置上模型產生免費、離線的草稿，跟 Claude 摘要分開存（`<名稱>.summary-apple.json`），只整理重點、不產生決議／待辦。
- [x] NotesKit：`AppleSummarizer.draft()`（寬鬆、切 800、8 點、`includeActionItems: false`）、`Summary.draftURL(forRecording:)`；CLI `summarize --engine apple --draft`
- [x] 純文字格式改寫：格式說明不用「（…）」佔位（模型會照抄成每點前綴、還會把整段逐字稿當成一點），每點限 40 字；解析容忍照抄的「- 第一個重點」、編號、沒有項目符號的行。單元測試 5 個。
  - TED 演講（Apple 辨識稿，10.4 分鐘）連跑 3 次：4 段、每段 3–8 點、每點最長 29 字、沒有決議／待辦，Mac 上 16–18 秒。
- [x] App：轉完文字自動產生草稿（一次一段、排隊）；詳細頁「摘要（Claude）」＋「草稿（手機上・免費）」兩區，草稿顯示第幾步；清單標題沒有 Claude 摘要時用草稿標題、紫色「草稿」標籤；設定頁開關＋不能用的原因；分享選單加草稿 Markdown。
- [x] 修正：`RecordingMeta.isMetaFile` 排除 `.summary-apple.json`（不然會被當成錄音的 meta 讀）。
- [x] 模擬器 iPhone Duo（iOS 27）：**模擬器可以跑 Foundation Models**（用 Mac 的 Apple Intelligence）。3 分鐘錄音按「產生草稿」→ 3 步完成、清單與標題更新；設定頁、展開分欄正常。外文酒名照抄辨識錯字（Centlevon、Cavinetfrank），跟研究結果一致。
- [x] iPhone Duo 實機安裝（2026-11-19，免費帳號、要在「VPN 與裝置管理」信任開發者）：使用者實測錄音、摘要功能都正常
- [ ] iPhone Duo 實機：自動草稿（轉完文字後）、51 分鐘 podcast 要多久、會不會發燙、進背景會不會中斷；TED 片段照 `rubric.md` 重新評分

### P6 App 裝置上翻譯（2026-11-19，ADR 0019）
Apple Translation framework 在手機上翻逐字稿、Claude 摘要、草稿：免費、離線、不需要 Apple Intelligence。使用者按按鈕才翻，一次一種目標語言，存 `<名稱>.translation.json`。
- [x] NotesKit：`TranslatedNotes`（攤平要翻的文字 `items`、組回去 `assemble`、過期判斷、檔案），純 Foundation，單元測試 5 個；`NotesTranslator`（每批 20 句、回報進度）
- [x] CLI `notes-cli translate 逐字稿.json [--to en] [--summary …] [--draft …]`
- [x] App：詳細頁「翻譯（手機上・免費）」區塊（按鈕、進度、錯誤、過期提示）；翻好後上方「原文／譯文」切換，標題、摘要、草稿、逐字稿一起換；清單「譯」標籤；設定頁目標語言（自動＝中文→英文、其他→繁中）；分享譯文 Markdown
- [x] `RecordingMeta.isMetaFile` 改成「只有一個副檔名才是 meta」（`.transcript.json`、`.summary-apple.json`、`.translation.json` 都排除，以後加檔案不用再改）
- [x] 模擬器 iPhone Duo：按「翻成英文」→ 系統面板「模擬裝置上不支援翻譯」→ 關掉後區塊顯示「翻譯失敗：無法翻譯」，按鈕仍可按。放一份**假的測試譯文**（`[TEST EN] …`，測完已刪）看畫面：清單「譯」標籤、原文／譯文切換、標題／草稿／逐字稿每句（時間與標記不變）都正確。
- [x] Mac CLI 實際翻譯（2026-11-19，下載中文（繁體）與英文後，zh-TW ↔ en 變成 `installed`；zh→en（簡體）、zh-Hant→ja 仍是 `supported`）：
  | 錄音 | 長度 | 送出 | 時間 |
  |---|---|---|---|
  | mac-S37（逐字稿＋Claude 摘要＋草稿） | 3 分鐘 | 36 段 | 2.1 秒 |
  | TED 演講（逐字稿＋草稿） | 10.4 分鐘 | 84 段 | 3.2 秒 |
  | podcast-ep714（逐字稿＋Claude 摘要） | 51 分鐘、20,743 字 | 135 段 | 17.8 秒 |
  - 完整性：167 句全部有譯文、沒有漏翻；英文長度約中文的 2–3.3 倍，最長 444 字的句子也完整。
  - **Claude 摘要翻得好**：原文已經是通順、錯字修正過的中文，英文可直接讀（標題、總結、各段重點都對）。
  - **逐字稿翻得很字面，辨識錯字會照翻**：「魚韻」（應為餘韻）→ fish rhyme、「歐s」→ Europe、「騎士店」→ knight shop、「M肉葡萄」→ M meat and grapes。Claude 會依上下文修正，翻譯器不會。
  - 專有名詞變拼音或直譯：輝達 → Huida（應為 NVIDIA）、黃仁勳 → Huang Renxun、歐頌堡 → Ou Songbao／Fort Ausson、白馬堡 → white horse treasure、酸民 → online acid people。
  - 同一份裡用詞不一致：情緒勒索有時 emotional blackmail、有時 emotional extortion（逐句翻、沒有上下文）。
  - 結論：要給人看的譯文**以翻譯後的 Claude 摘要為主**，逐字稿譯文只適合對照大意。要更好的英文摘要，下一步可以讓 Claude 直接產生英文摘要（ADR 0016 研究結論），不經過翻譯器。
- [x] 語言選擇改到詳細頁（2026-11-19，ADR 0019 修訂）：翻譯區塊直接有「翻成 ⌃」選單（✓ 已下載、↓ 需下載），選了就記住，下次預設用它；預設改成「手機語言，錄音同語言時改英文（英文錄音改繁中）」；選單列常用語言（英、日、韓、繁中）＋手機語言，拿掉跟錄音同語言的。目前譯文跟選的不一樣時顯示「目前的譯文是X」，按鈕變「重新翻譯」。設定頁保留「預設目標語言」。
- [x] 長按逐字稿任一句：「翻譯這句」（系統翻譯面板 `.translationPresentation`，不存檔）、「從這裡播放」、「拷貝」。Duo 模擬器測過選單與面板會出現（模擬器面板只到隱私說明；選單只列目前語言，因為模擬器全部語言都是 unsupported）。
- [ ] iPhone 實機：下載提示流程、3 分鐘與 51 分鐘錄音的翻譯時間、中翻英口語品質、語言選單的 ✓／↓ 是否正確

### App 名稱與 icon（2026-11-20，ADR 0020）
- [x] 顯示名稱改「耳語」（主畫面、首頁標題、配對選單）；target / bundle id 不變，資料與配對保留。
- [x] Icon：電子紙波形（`tools/make-app-icon.swift` 產生 1024 PNG，新增 `Assets.xcassets`）。Duo 模擬器主畫面確認。
- [ ] iPhone 實機看主畫面與配對選單名稱

## E8 Android 版「耳語」（ADR 0021）
開發環境（2026-12-10，brew）：JDK 17、Gradle 9.9.3、Android SDK（`/opt/homebrew/share/android-commandlinetools`）、模擬器 `erh-yu-api36`（Pixel 8、Android 16、arm64）。

### A1 專案骨架、`:core` 協定
- [x] `android/`：Gradle（wrapper 9.9.3、AGP 9.5.3、Kotlin 2.5.0）、`:core`（純 JVM）＋ `:app`（Compose），四個分頁骨架。模擬器跑起來、可切換分頁（2026-12-10）。
- [x] `:core` 讀得到 `vectors.txt`（`GoldenVectorsTest` 2 項過）。
- [x] 協定 v0.2 編解碼移植到 Kotlin（`Command`、`DeviceMessage`、`StreamPacket`、`FileChunk`、`.baf` header、CRC32），`GoldenVectorsTest` 用跟 Swift 相同的輸入產生整份 vectors.txt 逐字比對，80 行全部相同；`ProtocolV2Test` 9 項（來回編解碼、截斷、範圍檢查）。故意改壞 listFiles 的 recording 旗標會在第 29 行失敗，確認測試有效（2026-12-10）。
- [x] `.baf` 讀寫（`Baf`、`BafWriter`）、補傳（`FrameAssembler`、`ResendClient`）、收包統計（`StatsTracker`），測試對應 Swift 逐項移植：BafTest 2、FrameAssemblerTest 2、ResendClientTest 2、StatsTrackerTest 6，`:core` 共 23 項通過。故意改壞補傳上限與補傳扣回 lost 都會失敗（2026-12-10）。

**驗收**：`./gradlew :core:test` 全部 golden vectors 通過。
**結果**：2026-12-10 通過。`:core` 23 項測試全過，vectors.txt 80 行跟 Swift 逐字相同。

### A2 虛擬裝置、Opus
- [x] `VirtualDevice` + `LoopbackLink`、虛擬裝置面板（電子紙、PWR、觸控、LED）。Swift 的 `DispatchQueue` 換成 `Scheduler`：正式用單一執行緒，測試用虛擬時間（`ManualScheduler`），按住 / 逾時 / 20 ms 計時器的測試不用 sleep。Swift 測試逐項移植（VirtualDevice 15、補傳與故障注入 7、本機試聽 10、LoopbackLink 7，含 4 項 Swift 沒有的），`:core` 共 62 項。故意改壞換段方向、播放器延後全刷、MTU 截斷、補傳打包都會失敗（2026-12-10）。
- [x] MediaCodec Opus 編碼（虛擬裝置）與解碼（播放）：模擬器有 `c2.android.opus.encoder` / `decoder`。解碼器輸出 48 kHz，每 3 個樣本平均降回 16 kHz。儀器測試 3 項（來回編解碼後合成訊號每秒的頻率誤差 < 5 Hz、空 frame = 靜音、經過 `.baf`）。

**驗收**：模擬器上從 App 與虛擬按鍵錄音。
**結果**：2026-12-10 通過。模擬器上：App 開始 / 標記 / 停止、PWR 短按開始與長按 1.5 秒停止、觸控電子紙加標記、超出範圍時離線照錄（LED 慢閃、畫面「離線・存在本機」）、回到範圍自動重連（缺口 149 frame ≈ 3 秒，補傳在 App 端還沒接上）。語音範例直接用 iOS 的 `demo-zh.wav`（Gradle assets 指過去，不複製）。

### A3 錄音清單、播放、診斷
- [x] 接收邏輯放在 `:core` 的 `RxEngine`（交握、即時存檔、補傳、檔案同步、統計、log），App 的 `RxController` 只接 Android。移植 `FileSyncClient`、`LiveRecorder`、`RecordingMerge`、`StatsLogger`；`:core` 共 86 項測試。端到端測試跑在虛擬時間：10% 掉包 + 約每 10 秒斷線錄 60 秒，3,001 個 frame 一個不缺。故意拿掉補傳、續傳、停止後的過濾、2001 起算的日期都會失敗（2026-12-12）。
- [x] 中繼資料 `.json` 跟 iOS 互通：Kotlin 讀得到 Swift 輸出的 JSON，Swift 也解得開 App 在模擬器上寫的檔。
- [x] 清單、播放（暫停、拖進度）、匯出 m4a、刪除（先確認）；診斷頁收包統計、螢幕常亮、log 檔（開新檔、分享）。解碼、播放、匯出都是串流，不把整段 PCM 放進記憶體。儀器測試 5 項（時間對齊、從中間開始、提早中止、匯出的 m4a 用系統解碼器讀回頻率正確）。
- [x] 停止後才晚到的即時音訊不再多開一段（降速 80% 時會發生）。iOS 的 `LiveRecorder.swift` 有同樣問題：把原始檔編進 Mac 測試程式、用 Swift 虛擬裝置降速 80% 錄兩段，清單出現四筆；加上同樣的檢查後每段只有一筆（2026-12-13）。iOS App 沒有測試 target，所以沒有留下自動測試。

**驗收**：模擬器上錄音、播放、匯出、看診斷。
**結果**：2026-12-12 通過。模擬器（關閉音訊輸出）：錄 16 秒 → 自動同步 → 播放 / 暫停 / 拖進度 / 播完自動停；匯出的 m4a 在 macOS 讀得到（AAC 16 kHz、16.19 秒）；10% 掉包 + 約 10 秒斷線錄 48 秒，斷線 7 次、補傳補回 398 frame、最後缺 0。刪除一段後另一段還在；裝置本機播放進得去播放畫面；分享面板開得起來。
**未做**：還沒用耳朵聽過播放音質（實機再聽）；播放中來電、拔耳機的暫停沒有測。

### A4 BLE 實機
- [x] 連線流程 `GattLink` 放 `:core`（連線 → 配對 → MTU → 探索 → 讀 Status → 訂閱 → 就緒；請求排隊、重連、配對失敗 / 遺失），`AndroidGatt` 只包 `BluetoothGatt`。`GattLinkTest` 12 項跑在虛擬時間；故意改壞訂閱順序、請求佇列、配對被拒後重連、換連線後的過濾都會失敗（2026-12-13）。
- [x] 首次設定（CompanionDeviceManager，不用掃描或位置權限）、解除配對、前景服務與通知、切換虛擬裝置 / BLE。
- [x] 診斷頁的協定自我測試（F8）移植，22 項編號與名稱跟 iOS 相同；`:core` 測試與模擬器上的虛擬裝置（真的 MediaCodec Opus）都全過。`:core` 共 103 項。
- [x] 模擬器（有模擬的藍牙，但連不到真的裝置）：權限提示、系統選擇器、取消、藍牙開關、離線解除配對；用 adb 登記一台不存在的裝置，確認 30 秒逾時後改成背景連線、前景服務在跑（2026-12-13）。
- [ ] 實機要確認：數字比對、板子 10 秒踢除內能完成加密、裝置重置後的提示、背景 / 鎖定 30 分鐘收包、斷線重連要多久、整檔讀回速度、手機的 Opus 編解碼器
- [ ] App 被系統終止後由裝置喚醒（iOS 的狀態還原；Android 可用 `CompanionDeviceService`）：先看實機上前景服務夠不夠
- [ ] 手機 + mac-sim，再手機 + 板子
  - 2026-12-17 手機（Galaxy A36）+ 板子：第一次**配對失敗**。板子 log 有控制器 assert（`llc_con_upd.c 299`），手機 log 是加密失敗（`SMP_ENC_FAIL`）。原因是板子一連上就要求更新連線參數，跟 Samsung 配對時自己改的連線間隔撞在一起（手機回報 status 36 = 程序衝突）。韌體改成**加密完成才調整連線**（Data Length、PHY、連線間隔）後，配對成功、加密 16 bytes、已綁定，同步舊段與錄 7 秒自動傳檔都正常。
  - [x] iPhone 用新韌體重測（2026-12-17，第二塊板子、iPhone 14 Pro）：已綁定的 iPhone 連上即加密、自動重連，連線調整在加密後正常（2M PHY、MTU 527），錄 7 秒自動同步；沒有控制器 assert。
  - [x] **Samsung 不顯示數字**：App 經 CompanionDeviceManager 登記過，系統直接接受數字比對（`canBondWithoutDialog = true`），使用者只能在板子上按確認、沒得比對。改成 App 收 `ACTION_PAIRING_REQUEST` 自己大字顯示數字（`PairingCode`，`:core` 138 項）。2026-12-17 實機：手機顯示的數字跟板子相同，配對成功。

### A5 轉文字、Claude 摘要
- [x] ML Kit GenAI 語音支援台灣華語（2026-12-14，模擬器查詢）：語言代碼要寫 `cmn-Hant-TW`，寫 `zh-TW` 會回「不支援」。模型 56.54 MB，系統會跳視窗問。
- [x] 轉文字程式（2026-12-14）：錄完自動跑、同步回完整檔時重轉、排隊、背景被擋時等 App 回前景、權限與下載提示。`:core` 共 135 項、Android 測試共 10 項（中文範例那項因為沒有模型而略過）。
- [x] 模擬器用**英文**模型測準確度（合成語音）：87 秒錯字率 1.1%、加噪音 1.4%；9.5 分鐘（含 90 秒安靜、40 秒全靜音）1,390 字收到 1,386 字，花 154 秒。
  - 原本照 Google 文件用整檔模式，錯字率 55%（漏掉一半以上），改用串流模式才正常（ADR 0021 A5 補充）。
- [x] **中文**準確度（2026-12-15，模擬器下載台灣華語模型後，`tools/asr-cer.py`）：
  | 素材 | Android（ML Kit Basic） | iOS（Apple） | OpenAI |
  |---|---|---|---|
  | TED 演講 10.4 分鐘（人工參考稿） | 7.6% | 4.2% | 3.3% |
  | podcast 3 分鐘（參考 = whisper） | 32.3% | 14.7% | 10.0% |
  - 錄音室音質可以用；聊天、夾英文的 podcast 錯很多（Merlot → 沒落）。摘要交給 Claude 還能讀懂，逐字稿給人直接看就勉強。
  - 10.4 分鐘花 79 秒（8 倍速送音，速度上限就是送音速度）。
  - 中文引擎給的「字」是兩個停頓之間的整串話（常常 100–500 字），改成在中文標點切開、按字數分時間，句子才不會太長。
- [ ] 手機：速度、發熱、錄完在背景能不能轉
- [x] 逐字稿與摘要的檔案格式、`Summarizer`（官方 Java SDK）放 `:core`，prompt 有測試跟 Swift 版逐行比對；用本機假伺服器測請求與錯誤，`:core` 共 113 項（2026-12-13）。
- [x] 設定分頁（金鑰用 Android Keystore 加密、測試連線）、詳細頁（播放、摘要、逐字稿點一句播放、分享）、清單顯示摘要標題。
- [x] 模擬器：假伺服器的摘要解析、金鑰加解密（Android 測試共 7 項）；手寫逐字稿與摘要檔看畫面；假金鑰連真的 API 回 401，訊息正常。
- [ ] 用真的金鑰從 App 產生一次摘要（使用者自己貼金鑰）

### A6 草稿、翻譯
- [x] ML Kit `zh` 譯文是**簡體**：用 Android 內建 ICU 轉繁體，再用小對照表換成台灣用語（2026-12-13）。
- [x] 裝置上翻譯：`TranslatedNotes` 放 `:core`（共 120 項測試）、`NotesTranslator`（ML Kit）、詳細頁翻譯區塊、原文／譯文切換、長按翻譯一句、設定頁預設語言。
- [x] 模擬器實測（ML Kit 在模擬器能跑）：沒有網路時的錯誤、下載模型、翻譯、切換；51 分鐘逐字稿（107 段、20,743 字）12 秒內翻完、沒有漏翻；Swift 讀得懂 Android 存的翻譯檔。Android 測試共 9 項。
  - 譯文品質比 Apple 翻譯字面，專有名詞會錯（磁吸環貼片 → magic absorbing loop patch），只適合對照大意。
- [ ] 確認手機支援 Gemini Nano Prompt API（2026-12-17：Galaxy A36 **沒有**；要找有 AICore 的手機）
- [x] 裝置上草稿程式（2026-12-14）：`DraftSummarizer` 放 `:core`（prompt 有測試跟 Swift 比對）、`GeminiNano`、詳細頁草稿區、設定開關。模擬器沒有 Gemini Nano，畫面流程是用假模型測的；真的模型沒跑過。
- [ ] 手機：Gemini Nano 的草稿品質

### 介面補齊
- [x] 自適應圖示（含主題圖示）、寬螢幕左右兩欄（清單＋詳細頁），模擬器看過（2026-12-14）。
