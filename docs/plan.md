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
  - [ ] LED 極性（目前假設高 = 亮，還沒看過實際亮滅）
  - [ ] 電量 ADC（目前電量是假值，畫面百分比不可信）
  - [ ] RTC 斷電保持（PCF85063）

## E1.5 裝置端試聽（E2 前插入）
- [x] 同步後保留錄音，空間不夠才從最舊的已同步段刪（ADR 0010；協定線路格式不變）
- [x] 不用 App 觸發：資訊頁觸控播放最近一段；播放中觸控 / PWR 只停止
- [x] host 測試 `CPlaybackTests` 3 項（保留、播放中按鍵、回收順序）
- [x] 完整播放器：觸控三區（上一段 / 暫停 / 下一段）、PWR 退出、播完自動接下一段（`testPlayerNavigatesNewestFirst`）
- [x] 實機：喇叭播放正常、換段、暫停、播完接下一段、退出（2026-11-13）

**驗收**：錄完不開 App，在板子上就聽得到剛錄的內容。
**結果**：2026-11-13 通過。不開 App 就能在板子上逐段試聽（4 段已同步保留的錄音實測換段、暫停、自動接續、退出都正常）。留給後續：自動增益（大聲處破音）、Swift `VirtualDevice` 跟上保留與播放器。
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
- [ ] 電池供電驗證輕睡眠（目前沒有電流表）

**驗收**：待機時功能不受影響；有電流表後量到待機電流明顯下降。
**結果**：
- 2026-11-13（USB 供電，只有降頻、沒有輕睡眠）：觸控換段 / 暫停、PWR 退出、錄音含標記、App 同步、長按關機都正常。每次離開待機都馬上換回 30 ms 連線，回到待機後約 0.3–1.6 s 換成 125 ms / latency 4。log 裡的 `i2s_channel_disable … not been enabled` 在這次修改前就有（全雙工 I2S 關閉另一個方向時印出），無害。
- 2026-11-13：USB 供電時長按關機後又自己開機。原因是 1.5 s 就觸發關機、手還按著，deep sleep 被同一個 PWR 低電位立刻喚醒。改成等 PWR 放開才睡；開機 log 印開機原因。修正後實測關機 13 分鐘都沒有自己醒來。

## E1.7 配對與加密（ADR 0012）
### P1 配對 + 綁定 + 加密 characteristic + 配對畫面
- [x] `bap_device` 配對畫面：數字比對、PWR 短按確認 / 長按取消、25 s 逾時、錄音 / 播放中拒絕；host 測試 `CPairingTests`（6 項）
- [x] NimBLE：SC only、DisplayYesNo、bonding（NVS，最多 3 支，滿了刪最舊）；Control / Status 要求加密 + 認證；未加密不送任何 notify；連上後主動 Security Request
- [x] 電子紙配對畫面（進入時全刷）；`menuconfig` 的 `BAP_BLE_SECURITY`（預設開，關閉時狀態列顯示「不安全」）
- [ ] 序列埠 `bonds` / `bonds clear`：等 e-stage-todo 分支的 `testcmd.c` 合併後接上（`ble_bonds_log()` / `ble_bonds_clear()` 已備好）
- [x] 實機：iPhone 第一次連線兩邊顯示同一組數字，確認後連線正常（2026-11-16）
- [x] 實機：重開機、走遠再回來自動重連，不再比對（2026-11-16：supervision timeout 斷線、燒錄後重開機都自動重連並加密）
- [ ] 實機：未配對的工具（LightBlue）讀 Status / 寫 Control 失敗、收不到 notify
- [ ] 實機：裝置上長按取消、逾時 → 手機顯示配對失敗；錄音中的配對要求被拒絕
- [ ] 整檔讀回速度與加密前比較（E1 約 47 KB/s）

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
- [ ] ES8311 設定 16kHz / 16-bit / 單聲道，錄 WAV 到 SD
- [ ] 三種情境各錄 3 分鐘：近距離講話、桌上 1.5m 外講話、房間播 Podcast
- [ ] 同時用 iPhone 錄同一段比較
- [ ] 丟給語音辨識比較錯字率

**驗收**：1.5m 情境的辨識結果可用（標準待定，先與 iPhone 對比）。
**結果**：
- 2026-11-13 初步（Opus 路徑，`ble_audio` 錄音 → App 匯出 m4a → 語音辨識）：安靜房間內近距離、1.5 m 皆清楚，辨識正常。尚未做：有背景聲的情境、WAV 對照、與 iPhone 的字錯率比較。

## E3 Opus 壓縮
- [x] 在 ESP32-S3 上用 Opus 編碼（16kHz、20ms frame、目前 24 kbps、complexity 5；E0.7 寫好、E1 上板）
- [x] 量測 CPU 佔用、每 frame 大小、記憶體使用（數字見結果；長時間錄音的數字待補）
- [x] 編碼後存 SD，電腦解碼回放確認音質（App 讀檔 → 匯出 m4a 播放；E2 初步辨識正常）
- [ ] 位元率比較：16 / 24 / 32 kbps 各錄同一段，聽感 + 辨識結果（配合 E2 的 WAV 對照）
- [ ] 長時間（≥ 30 分）錄音的 CPU / 記憶體穩定性

**驗收**：即時編碼不掉 frame；24 kbps 音質可辨識。
**結果**：
- 2026-11-13（240 MHz、complexity 5、24 kbps）：編碼每 frame 平均 7.5–7.6 ms、最大 8.7 ms（20 ms 的 frame，約佔一顆核心 37%），讀取逾時 0（不掉 frame）。每 frame 約 52 bytes（6.3 s 共 313 frames、16321 bytes，含 1 byte 長度）。錄音中內部 heap 剩約 108 KB、PSRAM 剩約 8.2 MB。24 kbps 安靜環境辨識正常（E2 初步）。

## E4 BLE 串流
- [x] NimBLE 自訂 GATT（Audio Notify / Control Write / Status Notify / File Notify），規格見 `docs/research/ble-gatt.md`；實機自我測試 22 / 22（E1）
- [x] 協商 MTU、2M PHY、連線間隔，記錄實際值（見結果）
- [x] iPhone 接收後解碼、存檔回放（錄音分頁播放、匯出 m4a）
- [ ] 前景連續串流 30 分鐘，序號無缺口（驗收條件）
- [ ] 重測 E0.5 的背景、鎖屏情境（換成真實板子）
- [ ] 通話中（接聽 / 撥出各 5 分鐘）不中斷 — E0.5 延後至今

**驗收**：30 分鐘串流無缺口；通話中不中斷。
**結果**：
- 2026-11-13 實測參數（iPhone 14 Pro）：MTU 527（App 顯示 515 = 可用 payload）、2M PHY、連線間隔 30 ms / latency 0 / timeout 4 s；待機改為 125 ms / latency 4 / timeout 5 s（ADR 0011）。整檔讀回約 47 KB/s（E1 自我測試）。
- 待測：30 分鐘串流、背景 / 鎖屏 / 通話。可用 App 的 rx log（`Documents/logs/rx-*.csv`）統計缺口，與 E0.5 同一套欄位。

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
