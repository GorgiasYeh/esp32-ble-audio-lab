# BLE GATT 協定 v0.3

v0.3 = v0.2 + 配對與加密（ADR 0012：Control `0x06 unpair`、所有 characteristic 需加密且認證、廣播不帶 manufacturer data）。v0.2 起是 App、mac-sim / 虛擬裝置、ESP32 韌體三方的合約（ADR 0002）。改協定先改這份文件，再同步：
- 程式碼：`shared/BLEAudioKit/Sources/BLEAudioKit/ProtocolV2.swift`
- 位元組範例測試：`shared/BLEAudioKit/Tests/BLEAudioKitTests/ProtocolV2Tests.swift`
- 韌體：`firmware/components/bap_proto`（編解碼）、`firmware/components/bap_device`（裝置行為）。Swift 產生 `firmware/components/bap_proto/test/vectors.txt`，C 測試逐 byte 比對（ADR 0008）；Android `android/core` 的 Kotlin 版也逐字比對（ADR 0021）

E0.5 用的 v0.1 已在 P2 移除（見 git 歷史 c0c3903 以前的版本）。

## 原則
- 音訊當作**資料**走自訂 GATT，不做成 HFP / 藍牙麥克風，避免通話時被系統接管。
- App 端只用 CoreBluetooth 收 bytes，不啟用錄音的 AVAudioSession。
- 所有多位元組欄位一律 **little-endian**（ESP32 與 Apple 平台原生位元組序）。
- **狀態以裝置為準**（ADR 0003）：App 只送請求，結果以裝置回應與 Status 為準；重連後 App 先讀 Status 再對帳。
- 每個訊息都能放進**一個** ATT 封包（≤ MTU − 3）；不做跨封包組裝。v0.2 要求 MTU ≥ 185（iPhone 實測 515）；MTU 較小時裝置減少每包 frame 數與分頁筆數。

## Service 與 Characteristics
| 名稱 | UUID | 屬性 | 方向 | 內容 |
|---|---|---|---|---|
| Audio Service | `1C4854DF-5173-4C5C-A90E-9CE03FB69429` | — | — | 放在廣播封包，App 以此過濾 |
| Audio | `E01BC75C-CFE0-4002-86A1-CB3443FE13AC` | Notify | 裝置 → App | 即時串流與補傳的 Opus frame |
| Control | `3ED2127A-8539-4300-94F5-2D99FCF1B173` | Write | App → 裝置 | 指令（一律 Write With Response） |
| Status | `9AAA06BA-BAC7-4399-B21A-FE46726B4825` | Read, Notify | 裝置 → App | 狀態快照、指令回應、裝置事件 |
| File | `4233C421-F3CC-4E34-951A-27B8C6A14B35` | Notify | 裝置 → App | 檔案分塊（v0.2 新增） |

UUID 以 `uuidgen` 產生（2026-11-06）。

## 核心模型
- **Session（錄音段）**：每按一次開始就是一段，`session` 為 u32、裝置自行遞增並存在 NVS，重開機不重複，0 表示「沒有」。一段 = 裝置上一個檔案。
- **Frame**：Opus 編碼，固定 20 ms（16 kHz 單聲道）。`seq` 是 frame 在該段內的序號（從 0 起），**時間 = seq × 20 ms**，所以不另送時間戳。缺口、補傳、標記都以 frame 序號表示。
- **時間**：App 連上後送 `setTime`；裝置用 RTC（PCF85063）記下每段的開始 unix 秒。未對時則記 0，Status 的 `time_valid` = 0。
- **串流與錄音分開**：錄音一定寫入裝置檔案；有訂閱 Audio 時**同時**即時送出。斷線不影響錄音；重連後從「目前的 frame」繼續送，中間的缺口由 App 用 `resend` 要回來（F4）。
- **檔案傳輸時機**：v0.2 只能讀**已結束**的段（正在錄的段回 `invalid_state`）。

## Control 指令（App → 裝置）
格式：`[opcode u8][req_id u8][參數]`。`req_id` 由 App 遞增（0–255 循環），裝置在回應中原樣帶回。
每個指令都會收到**剛好一則**回應（Status notify，kind 0x02），包括格式錯誤（見「錯誤處理」）。

| opcode | 名稱 | 參數 | 成功回應內容 | 常見錯誤 |
|---|---|---|---|---|
| 0x00 | getInfo | — | `proto_major u8, proto_minor u8, capabilities u16, fw_len u8, fw UTF-8（≤ 32）` | — |
| 0x01 | startRecording | — | `session u32`（新段） | `invalid_state`（已在錄）、`no_space`、`storage_error` |
| 0x02 | stopRecording | — | `session u32`（剛結束的段） | `invalid_state`（沒在錄） |
| 0x03 | getStatus | — | 狀態快照（同 Status 格式，不含 kind） | — |
| 0x04 | setTime | `unix u32, tz_offset_min i16` | — | `bad_param` |
| 0x05 | addMarker | — | — | `invalid_state`（沒在錄） |
| 0x06 | unpair | — | —；送出回應後裝置刪除**這支手機**的綁定並斷線（ADR 0012） | — |
| 0x10 | resend | `session u32, from_seq u32, to_seq u32`（含頭尾） | — ；frame 從 Audio 送出，flags bit0 = 1 | `not_found`、`bad_param`（from > to 或超出範圍） |
| 0x20 | listFiles | `start_index u16` | `total u16, start_index u16, n u8, n × FileEntry` | — |
| 0x21 | readFile | `session u32, offset u32, length u32` | `length u32`（實際會送的 bytes，可能比要求少） | `not_found`、`invalid_state`（還在錄）、`bad_param`（offset > size） |
| 0x22 | deleteFile | `session u32` | — | `not_found`、`invalid_state`（還在錄） |
| 0x23 | getMarkers | `session u32, start_index u16` | `total u16, start_index u16, n u8, n × frame u32` | `not_found` |
| 0x30 | setFault | `drop_permille u16（≤ 1000）, disconnect_after_ms u32（0 = 不斷）, throttle_percent u8（≤ 100）` | — | 韌體一律回 `unsupported`（語意見「故障注入」） |

說明：
- `startRecording` / `stopRecording` 與實體按鍵等效；成功時除了回應，裝置也會發出 `sessionStarted` / `sessionStopped` 事件（source = app）。
- `capabilities` bit0 = 支援 `setFault`（只有虛擬裝置）。
- 分頁：`n` 取能放進一個 notify 的最大值（MTU 185 時 FileEntry 7 筆、標記 43 筆）；App 以 `start_index + n < total` 判斷要不要再要下一頁。
- `readFile` 的 `length = 0` 表示「讀到檔尾」。
- **取代**（ADR 0006）：新的 `readFile` 取代進行中的傳檔；新的 `resend` 取代進行中的補傳。兩者可以同時進行（補傳給錄音中的段、讀檔給已結束的段）。
- `resend` 可補錄音中或已結束的段；`to_seq` 必須小於目前的 frame 數。

### FileEntry（23 bytes）
| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | session | u32 | |
| 4 | start_unix | u32 | 未對時為 0 |
| 8 | frames | u32 | 時長 = frames × 20 ms |
| 12 | size | u32 | 檔案 bytes（含 16 bytes header） |
| 16 | crc32 | u32 | 整個檔案的 CRC32；錄音中為 0 |
| 20 | markers | u16 | 標記數 |
| 22 | recording | u8 | 1 = 正在錄（不可讀、不可刪） |

## Status 訊息（裝置 → App）
格式：`[kind u8][內容]`。Read 回傳的是 kind 0x01 的狀態快照。

| kind | 名稱 | 內容 | 何時送 |
|---|---|---|---|
| 0x01 | status | 狀態快照（下表，18 bytes） | 狀態有變化、錄音中每 60 s、App 訂閱時 |
| 0x02 | response | `opcode u8, req_id u8, result u8, [成功時的內容]` | 每個 Control 指令一則 |
| 0x10 | sessionStarted | `session u32, start_unix u32, source u8` | 開始錄音 |
| 0x11 | sessionStopped | `session u32, frames u32, reason u8, source u8` | 停止錄音 |
| 0x12 | marker | `session u32, frame u32, index u16, source u8` | 每個標記（index 從 1 起） |
| 0x13 | warning | `code u8` | 電量低、空間快滿、儲存錯誤 |

### 狀態快照（18 bytes）
| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | state | u8 | 0 = 待機、1 = 錄音中 |
| 1 | flags | u8 | bit0 充電中、bit1 time_valid、bit2 傳檔中 |
| 2 | session | u32 | 目前的段；沒在錄為 0 |
| 6 | frames | u32 | 本段已錄 frame 數 |
| 10 | markers | u16 | 本段標記數 |
| 12 | battery | u8 | 電量 %（0–100） |
| 13 | free_minutes | u16 | SD 剩餘可錄分鐘數 |
| 15 | unsynced | u16 | 尚未被 App 刪除的檔案數 |
| 17 | source | u8 | 最近一次狀態變化的來源 |

### 代碼
| source | 意義 |
|---|---|
| 0 | device：實體按鍵 / 觸控 |
| 1 | app：Control 指令 |
| 2 | auto：裝置自動（低電量、空間滿） |

| reason（sessionStopped） | 意義 |
|---|---|
| 0 | user（按鍵或 App） |
| 1 | battery_low |
| 2 | storage_full |
| 3 | error |

| warning | 意義 |
|---|---|
| 0x01 | battery_low |
| 0x02 | storage_nearly_full（剩 < 30 分鐘） |
| 0x03 | storage_error（SD 讀寫失敗 / 沒插卡） |
| 0x04 | storage_full |

| result | 名稱 | 意義 |
|---|---|---|
| 0x00 | ok | |
| 0x01 | unknown_opcode | |
| 0x02 | bad_param | 參數不足或超出範圍 |
| 0x03 | invalid_state | 目前狀態不允許（例如錄音中讀檔） |
| 0x04 | not_found | session 不存在 |
| 0x05 | no_space | |
| 0x06 | storage_error | |
| 0x07 | unsupported | 此裝置不支援（例如韌體收到 setFault） |
| 0x08 | busy | 裝置暫時無法處理（保留；v0.2 的 readFile / resend 改為取代，不回 busy） |

## Audio 封包（裝置 → App）
| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | session | u32 | |
| 4 | seq | u32 | 本包**第一個** frame 的序號 |
| 8 | flags | u8 | bit0 補傳、bit1 本段第一包（seq = 0）、bit2 本段最後一包 |
| 9 | count | u8 | 本包 frame 數 |
| 10 | frames | count × `[len u8][Opus frame]` | frame ≤ 255 bytes（16 kHz、20 ms 時約 100 kbps 以下都夠） |

- 下一包預期 seq = seq + count。App 以 (session, seq) 去重、排序。
- 即時串流每 20 ms 一個 frame；裝置可視 MTU 把多個 frame 合成一包（v0.2 先一包一個 frame，E4 再量測合併的效益）。
- 24 kbps 時一個 frame 約 60 bytes，一包約 71 bytes、每秒 50 包 ≈ 3.6 KB/s。
- 補傳與即時串流共用這個 characteristic；裝置優先送即時 frame，補傳插在空檔。
- 補傳封包的 flags 只有 bit0，一包塞滿 MTU 能放的 frame（MTU 247、60 bytes 的 frame 時，一包 3 個）。
- App 端實作（`FrameAssembler` + `ResendClient`，P4）的規則：
  - frame 依 seq 放回原位；重複的丟掉。
  - 發現缺口就送 `resend`，一次只要一個範圍。相近的缺口（中間只隔 8 個以內已收到的 frame）合併成一個範圍，每個範圍最多 200 個 frame。
  - 收到範圍的最後一個 frame，或 1.5 s 沒有任何補傳 frame，就算這輪結束，再檢查還缺什麼。
  - 只補目前這一段；結束後以 `readFile` 取回的檔案為正本。回 `not_found` 的段不再補。

## File 分塊（裝置 → App）
`[session u32][offset u32][data]`，data 長度 = notify 長度 − 8（最多 MTU − 11）。
- 收到 `readFile` 的成功回應後，裝置依序送出 `[offset, offset + length)`；App 依 offset 寫入，收滿 length 即完成。
- **續傳**：斷線後 App 以已收到的 bytes 作為新的 offset 再送 `readFile`。
- **確認**：收完整個檔案後 App 算 CRC32，與 FileEntry 的 `crc32` 相同才送 `deleteFile`。不同就整檔重讀。
- `deleteFile` 的意義是「App 已收妥，裝置可以釋放」。裝置可以先保留這段供本機試聽，空間不夠時才真的刪（ADR 0010）。對 App 而言，送出後這段就等於不存在：之後的 `listFiles` 不會列出，其他指令都回 `not_found`。
- App 端實作（`FileSyncClient`，P3）的規則，韌體要配合：
  - 分塊必須連續（`offset` = 已收到的 bytes），不連續的直接丟掉，並**立刻**從已收到的 offset 重送 `readFile`（取代舊的傳輸）；送出重讀後、收到回應前，不重複要求。
  - 裝置傳完時送出狀態快照（flags bit2 = 0）；若 App 還沒收滿，代表最後幾塊遺失，立刻重讀。3 s 沒有進度也會重讀。
  - 收到一半的資料存在 App 的暫存檔（以 session + start_unix + crc32 命名），App 重開後也能續傳；同一段的內容變了就不會接錯。
  - CRC 不符：整檔重讀一次；再不符就略過，**留在裝置上**不刪。
  - 刪除前先 `getMarkers`，並等 App 存好檔；App 存檔失敗也不刪。
  - 裝置端：即時串流優先，File 分塊只在 Audio 沒有待送資料時送；訂閱取消（斷線）就停止這次傳檔。傳檔中 Status flags bit2 = 1，電子紙顯示「同步中」、LED 每 3 s 閃一下。

## 裝置端檔案格式（`.baf`）
每段一個檔：16 bytes header + 連續的 `[len u8][Opus frame]`（與 Audio 封包的 frame 編碼相同）。

| offset | 欄位 | 型別 | 說明 |
|---|---|---|---|
| 0 | magic | 4 bytes | `"BAF1"` |
| 4 | session | u32 | |
| 8 | start_unix | u32 | |
| 12 | sample_rate | u16 | 16000 |
| 14 | channels | u8 | 1 |
| 15 | frame_ms | u8 | 20 |

- 標記另存（韌體自訂，例如 `NNNNNNNN.mrk`），透過 `getMarkers` 讀取。
- CRC32：IEEE 802.3 多項式（與 zlib `crc32()` 相同），`"123456789"` → `0xCBF43926`。
- **len = 0 代表遺失的 frame**：裝置自己的檔案不會出現；App 用即時串流存檔時，以此佔住收不到的 frame，保持時間對齊（解碼時補 20 ms 靜音）。
- App 以 `.baf` 為正本，分享 / 匯出時才轉 `.m4a`（ADR 0005）。

## 流程

**App 連線後**
0. 設定與加密：App 先用 AccessorySetupKit 的選擇器新增裝置（選擇器負責數字比對配對），之後用 `bluetoothIdentifier` 連線、自動用綁定加密（ADR 0012）。
1. 訂閱 Audio、Status、File。
2. `getInfo`：確認 `proto_major` 相同（不同就提示更新並中斷）。
3. `setTime`。
4. 讀 Status：若錄音中，就從目前的 frame 開始收；`unsynced > 0` 時 `listFiles` 並排程傳檔。

**錄音（裝置按鍵開始）**：裝置發 `sessionStarted(source = device)` + `status` → 有訂閱就即時送 Audio → 標記時發 `marker` → 長按停止時送最後一包（flags bit2）、`sessionStopped`、`status`。

**斷線後重連**：App 比對本地已收到的最大 seq 與 Status 的 `frames`，用 `resend` 補缺口；若該段已結束，改用 `readFile` 拉整個檔案。

**傳檔**：`listFiles` → 每個 `recording = 0` 的檔案 `readFile` → 驗 CRC → `getMarkers` → App 存檔 → `deleteFile`。App 在連上後 Status 顯示 `unsynced > 0`、或收到 `sessionStopped` 時自動開始；錄音中也可以同步。

## 故障注入（只有虛擬裝置，ADR 0006）
`getInfo` 的 `capabilities` bit0 = 1 時才支援 `setFault`；韌體一律回 `unsupported`。設定存在裝置上，重連後仍然有效。
- `drop_permille`：Audio 與 File 的 notify，每千個丟幾個。裝置以為已送出，seq 照常往前。Status 不丟，指令與回應保持可靠。
- `disconnect_after_ms`：每次連上後，經過設定值的 0.5–1.5 倍時間就主動斷線，之後由傳輸層自動重連。mac-sim 無法主動中斷 central，改為移除 GATT service 0.5 秒（App 收到 Service Changed 後重新探索）。
- `throttle_percent`：每次送出有 N% 的機率遇到「傳送佇列滿」，走背壓流程，不跳號。
- 送出順序：即時音訊 > 補傳 > 檔案分塊。

## 錯誤處理
- 格式錯誤也要回應：opcode 未知回 `unknown_opcode`；參數不足 / 超出範圍回 `bad_param`。少於 2 bytes（拿不到 req_id）時回 `bad_param`，opcode 用收到的第一個 byte（沒有則 0x00）、`req_id = 0`。
- App 送出指令後 3 s 沒收到回應視為逾時，可重送（重送用新的 req_id）。
- `readFile` / `resend` 各自一次只處理一個，新的取代舊的（見 Control 說明）。

## 位元組範例
與 `ProtocolV2Tests` 相同；韌體實作後應產出完全相同的 bytes。

| 訊息 | bytes（hex） |
|---|---|
| startRecording, req_id 7 | `01 07` |
| setTime unix 0x01020304, +480 分, req 4 | `04 04 04 03 02 01 E0 01` |
| resend session 5, seq 100–149, req 9 | `10 09 05 00 00 00 64 00 00 00 95 00 00 00` |
| readFile session 3, offset 0x200, length 0x1000, req 1 | `21 01 03 00 00 00 00 02 00 00 00 10 00 00` |
| response startRecording ok, req 7, session 3 | `02 01 07 00 03 00 00 00` |
| response readFile invalid_state, req 8 | `02 21 08 03` |
| status：錄音中、session 3、3000 frames、2 標記、81%、time_valid、600 分、2 未同步、source app | `01 01 02 03 00 00 00 B8 0B 00 00 02 00 51 58 02 02 00 01` |
| Audio：session 3、seq 50、frames `AA BB` 與 `CC` | `03 00 00 00 32 00 00 00 00 02 02 AA BB 01 CC` |
| File：session 3、offset 0x1234、data `01 02 03` | `03 00 00 00 34 12 00 00 01 02 03` |
| .baf header：session 3、start 0x01020304 | `42 41 46 31 03 00 00 00 04 03 02 01 80 3E 01 14` |

## 功能對照（E0.6）
| 功能 | 用到的訊息 |
|---|---|
| F1 錄音控制 | startRecording、stopRecording、sessionStarted / Stopped、status.source |
| F2 即時串流 | Audio 封包 |
| F3 裝置端存檔 | `.baf` 格式、FileEntry |
| F4 斷線補傳 | resend、Audio flags bit0 |
| F5 檔案傳輸 | listFiles、readFile、File 分塊、CRC32、deleteFile |
| F6 裝置狀態 | status 快照、warning、setTime、getInfo |
| F7 故障注入 | setFault（只有虛擬裝置） |
| F8 協定自我測試 | 本文所有訊息 + 位元組範例；實作為 `ProtocolSelfTest`（22 項，ADR 0007）。改動本文時要一併更新 |
| F9 裝置端 UI | addMarker / marker 事件、status 的 source |

## 安全與配對（ADR 0012，提議中）
- **所有 characteristic 都要求加密且經過 MITM 認證的連線**（LE Secure Connections、Numeric Comparison、bonding）。未加密時 Status Read / Control Write 回 ATT Insufficient Authentication（iOS 會自動開始配對或加密），Audio / File / Status 的 notify 一律不送。
- 裝置連上 1.5 s 後還沒加密才送 Security Request（已綁定的 iPhone 會自己先加密）；一般模式下 10 秒內沒有用已綁定的金鑰加密就斷線，新的配對要求直接拒絕。只有出廠狀態或配對模式（3 分鐘）接受新配對。
- 協定版本：加入 `unpair` 後 `proto_minor` + 1，其他線路格式不變。
- 連線名額 2：一條使用中（已加密，先到先用），一條留給配對或被檢查的連線；第二條也完成加密時斷開它（reason 0x14）。有空位就繼續廣播。

### 廣播資料
| AD | 內容 |
|---|---|
| Flags | `0x06`（LE General Discoverable、BR/EDR 不支援） |
| 128-bit Service UUID | Audio Service（App / AccessorySetupKit 以此過濾） |
| Scan response：名稱 | `BLEAudio-XXXX`（XXXX = MAC 最後 2 bytes，十六進位） |

- **不帶 manufacturer data**：帶 company `0xFFFF`（SIG 測試用 ID）時 AccessorySetupKit 的選擇器找不到裝置（2026-11-16 實機，ADR 0012）。可配對 / 綁定狀態因此不在廣播裡。
- mac-sim 名稱為 `BLEAudioSim`，其餘相同。

## 待確認
- 一包合併幾個 frame 最划算（E4 量測連線間隔、2M PHY 後決定）
- `readFile` 的傳送速度：是否用 Write Without Response 的流量控制，或改 L2CAP CoC（E4 之後評估）
