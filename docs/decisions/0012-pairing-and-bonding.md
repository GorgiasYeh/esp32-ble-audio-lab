# 0012 配對、綁定與連線權限

- 日期：2026-11-15
- 狀態：採用（2026-11-16 實作並在板子與 iPhone 14 Pro 實測；廣播與 App 權限依實測修正，見下方；實測紀錄在 `docs/plan.md` E1.7）

## 背景
到 E4 為止，韌體完全沒有配對與加密（ADR 0004 把它列為未決）：
- 任何手機都能連上、`listFiles` / `readFile` 讀走錄音、`startRecording` 遠端開錄並即時收聽、`deleteFile` 刪檔。
- `CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1`，連上後就停止廣播：別人先連上，自己的 iPhone 就連不回來。
- 空中封包是明文，旁邊有人用 sniffer 就能聽到即時音訊。

目標是「像正式產品」：陌生裝置讀寫不到任何資料；iPhone 第一次設定時在兩邊比對 6 位數字，之後自動重連；可以解除配對、換手機、重置。

## 選項
### A. 安全機制
1. **自訂應用層驗證**（App 先寫一組密碼 / token）：要自己做金鑰交換與加密，空中仍是明文，不採用。
2. **LE Secure Connections + bonding**（藍牙規格內建）：ECDH 交換金鑰、AES-CCM 加密連線；長期金鑰（LTK）與身分解析金鑰（IRK）存在兩邊，之後重連直接加密，不用再比對。iOS 原生支援。
   - 配對方式：裝置有螢幕與按鍵 → IO capability 設 **DisplayYesNo**，與 iPhone（同樣 DisplayYesNo）組合後是 **Numeric Comparison**，有 MITM 保護。
   - Just Works（沒有比對）擋不住中間人，不採用。

### B. 一般模式如何擋陌生手機
1. **連線後檢查**：任何人都能連上 link layer，但連線 10 秒內沒有用已綁定的金鑰完成加密就斷開；一般模式收到新的配對要求一律拒絕。
2. **Accept list + 控制器位址解析**（IRK 放進 resolving list，控制器只接受已綁定手機的 RPA）：陌生手機連 link layer 都連不上，但要開 NimBLE privacy、每次綁定變動都要重建清單，iPhone 換位址時的行為也要另外驗證。

### C. 連線名額
1. 維持 1 條：配對模式時已綁定的 iPhone 會立刻自動重連、佔住名額，新手機連不上；陌生手機也能卡位 10 秒一次、反覆卡。
2. **2 條**：一條給「已加密的使用中連線」，另一條留給配對中的新手機或正在被檢查的陌生連線；只要還有空位就繼續廣播。

### D. iOS 首次設定
1. 自己掃描 + 列表（現況）：需要藍牙權限提示，App 看得到附近所有同型裝置。
2. **AccessorySetupKit**（iOS 18+）：系統配件選擇器；App 不需要藍牙權限提示、只拿得到使用者選的那一台；可以程式移除配件（解除配對時連 iOS 的綁定一起清掉）。

## 決定
A2 + B1（P2 量測後再考慮 B2）+ C2 + D2。

### 裝置狀態
| 狀態 | 進入方式 | 接受的連線 | 可配對 |
|---|---|---|---|
| **出廠**（沒有任何綁定） | 第一次開機、重置後 | 任何手機都可以來配對（不逾時，直到綁定成功） | 是 |
| **已綁定・一般** | 配對成功；配對模式逾時 / 取消 | 只接受已綁定的手機；新的配對要求一律拒絕 | 否 |
| **已綁定・配對模式** | 資訊頁 → 連線設定 →「配對新手機」 | 已綁定的照常；另外接受一次新的配對，**3 分鐘**逾時 | 是 |

- 錄音不受影響：出廠狀態也能用 PWR 錄音，存在本機，綁定後再同步。
- 綁定上限：**最多 3 支**（2026-11-15 確認；NimBLE `CONFIG_BT_NIMBLE_MAX_BONDS` 預設 3；滿了再配對就移除最久沒連的那支）。同一時間只有一支手機在使用中。

### 韌體（NimBLE）
- `ble_hs_cfg`：`sm_sc = 1`、`sm_mitm = 1`、`sm_bonding = 1`、`sm_io_cap = BLE_HS_IO_DISPLAY_YESNO`、金鑰分配 ENC + ID（雙向，才拿得到 iPhone 的 IRK）。`CONFIG_BT_NIMBLE_SM_SC_ONLY=y` 拒絕舊式配對；`CONFIG_BT_NIMBLE_NVS_PERSIST=y` 綁定存 NVS（`ble_store_config_init()`）。
- Characteristic 權限：Control `WRITE_ENC | WRITE_AUTHEN`、Status `READ_ENC | READ_AUTHEN`。iOS 收到 Insufficient Authentication 會自動開始配對 / 加密，所以 App 現有流程（訂閱 → `getInfo`）就會觸發配對。
- Notify-only 的 Audio / File（以及 Status 的 notify）NimBLE 沒有加密旗標 → `ble.c` 只在連線**已加密且已認證**時才送 notify，訂閱事件也在加密完成後才轉給 `bap_device`。
- 連上後裝置主動送 Security Request（`ble_gap_security_initiate`）：已綁定的 iPhone 立刻加密，不必等第一次讀寫。
- 一般模式：連線 10 秒內沒有加密 → `ble_gap_terminate`（實作 `KICK_MS`；iPhone 收到 Security Request 到加密完成要 1–3 秒，5 秒太緊；配對中再延 5 秒）；`BLE_GAP_EVENT_PASSKEY_ACTION` 直接回拒絕，不顯示配對畫面。
- 配對模式：`PASSKEY_ACTION`（NUMCMP）→ 交給 `bap_device` 顯示配對畫面；PWR 短按 → `ble_sm_inject_io(numcmp_accept = 1)`，長按 → 0。SMP 本身 30 秒逾時，配對畫面同步倒數。
- `BLE_GAP_EVENT_REPEAT_PAIRING`（iPhone 忘了裝置、裝置還留著舊綁定）：只在配對模式中刪掉舊綁定並重試；一般模式忽略（配對失敗）。
- 連線名額 2（C2）：**先到先用**——第一條完成加密的連線成為「使用中」；第二條若也完成加密就斷開（reason 0x14），避免兩支手機互搶。配對模式下第二支手機的綁定照樣存下，等第一支斷線後就能自動連上。未加密的連線讀寫一律回 Insufficient Authentication。
- 解除配對（Control `unpair`）：回應 ok 後刪除**這支**手機的綁定並斷線；剩下沒有綁定就回到出廠狀態。

### 廣播
廣播封包 21 / 31 bytes：flags 3 + 128-bit service UUID 18；名稱 `BLEAudio-XXXX`（XXXX = MAC 最後 2 bytes，資訊頁也顯示同一個 ID）放在 scan response。

- **不帶 manufacturer data**。原本設計帶 `[company 0xFFFF][flags u8][short_id u16]`（bit0 可配對、bit1 有綁定），但 2026-11-16 實機發現：帶著 company `0xFFFF`（藍牙 SIG 保留給內部測試）時，**AccessorySetupKit 的選擇器完全找不到板子**；同時間 mac-sim（只有名稱 + service UUID）找得到；拿掉 manufacturer data 後立刻找到。原因 Apple 沒有文件，推測是系統過濾保留的 company ID。
- 因此「可配對 / 有綁定」不放進廣播。選擇器本來也無法依這些旗標過濾；「裝置被重置」改由連線時的 `peerRemovedPairingInformation` 判斷（下方）。
- 之後若申請到正式 company ID，可以再加回 manufacturer data，並用 `bluetoothCompanyIdentifier` + `bluetoothManufacturerDataBlob/Mask` 讓選擇器只列出可配對的裝置。
- mac-sim（`CBPeripheralManager`）廣播名稱 `BLEAudioSim` 與 service UUID，與板子一樣能被選擇器找到。

### iOS（AccessorySetupKit）
- 部署目標由 iOS 17 提高到 **18**（AccessorySetupKit 最低版本）。
- `ASDiscoveryDescriptor` 只用 **service UUID** 比對（mac-sim 也能被選到），`supportedOptions` 含 `.bluetoothPairingLE`；Info.plist 宣告 `NSAccessorySetupKitSupports`（Bluetooth）與 `NSAccessorySetupBluetoothServices`。
- 選好配件後，用 `ASAccessory.bluetoothIdentifier` 交給 `BLELink`（`retrievePeripherals(withIdentifiers:)` 連線），取代現在的掃描；狀態還原沿用。
- 解除配對：App 送 `unpair` → 收到回應後 `ASAccessorySession.removeAccessory`（連 iOS 的綁定一起清掉）。
- 綁定不一致：
  - **裝置被重置**（iPhone 還有綁定）：連線加密失敗，CoreBluetooth 回 `CBError.peerRemovedPairingInformation`→ App 提示「裝置已重置」，一鍵移除配件後重新設定。
  - **iPhone 移除了配件**（裝置還有綁定）：App 收到 `accessoryRemoved` 或啟動時找不到配件 → 回到首次設定；提示使用者在裝置上進入配對模式（裝置會在配對模式中處理 REPEAT_PAIRING）。
- 實測（2026-11-16，iPhone 14 Pro）：
  - App 同時有一般藍牙權限（`NSBluetoothAlwaysUsageDescription`，開發模式掃描 / mac-sim 用）時，只要有 `CBCentralManager` 在運作，`showPicker` 就失敗（"CBManagers active with global permissions"）→ App 打開選擇器前先 `BLELink.suspend()`（釋放 CBCentralManager），選擇器關掉後 `resume()`。
  - `.bluetoothPairingLE`：選擇器自己連線、跳數字比對、完成配對後斷線，接著才發 `accessoryAdded`；App 再用 `bluetoothIdentifier` 連上，直接用綁定加密，不再比對。
  - **決定（2026-11-16）：App 只用 AccessorySetupKit**，Info.plist 拿掉 `NSBluetoothAlwaysUsageDescription`（Apple 建議的用法）。`BLELink.scanWithoutTarget = false`：沒有在選擇器選過裝置就不掃描、不連線（iOS 會保留舊版給過的一般藍牙權限，所以要在程式裡擋）。mac-sim 也從「新增裝置」加入；虛擬裝置不受影響。
  - 解除配對：板子回 ok 後刪綁定、回到出廠；App 移除配件（iOS 綁定一起清掉）。回應與 2 秒逾時只能處理一次，第二次 `removeAccessory` 會失敗（"Unable to remove accessory"，實機遇到後已修）。

### 協定（`ble-gatt.md`）
- 新增 Control `0x06 unpair`（無參數，成功回應無內容），其他線路格式不變；`proto_minor` 加 1（主版本不變，舊 App 仍可用，只是沒有解除配對）。
- 所有 characteristic 要求加密連線：未加密時 Read / Write 回 ATT Insufficient Authentication，notify 不送。
- 廣播只有 service UUID 與名稱（上節；不帶 manufacturer data）。

### mac-sim / Swift `VirtualDevice`
- `CBMutableCharacteristic` 權限改為 `.readEncryptionRequired` / `.writeEncryptionRequired`，notify 屬性改為 `.notifyEncryptionRequired`，行為與韌體一致（iPhone 第一次連會跳系統配對）。
- macOS 的配對確認是系統對話框，App 拿不到 6 位數字 → 虛擬電子紙的配對畫面只能顯示「請在 Mac 上確認」，不做數字比對模擬。
- in-process 的 `VirtualDevice`（host 測試、`ProtocolSelfTest`）沒有真的藍牙層，只加 `unpair` 指令與「配對模式 / 綁定數」狀態；`ProtocolSelfTest` 22 項照樣要過。**不**把 `unpair` 加進自我測試：對實體板子跑會真的刪掉這支手機的綁定；`unpair` 改由 golden vector 與 host 測試（`CPairingModeTests`）驗證。

### 裝置邏輯（`bap_device`，純 C）
配對模式、3 分鐘逾時、配對畫面的按鍵、連線設定頁、重置確認都放在 `bap_device`，新增 ops（`pairing_reply`、`set_pairable`、`clear_bonds`）與事件（`pairing_request(code)`、`pairing_done(ok)`），用 host 測試驗證狀態轉換；`ble.c` 只負責 NimBLE。

### 開發工具（2026-11-15 確認）
加密後測試會變麻煩：`erase-flash` 清掉綁定但 iPhone 還記得、LightBlue 等工具也要配對（佔綁定名額）、sniffer 看不到內容。採用 A + B + C，D 不做：
- **A. 建置開關**：`menuconfig` 的 `BAP_BLE_SECURITY`（預設 **開**）。關閉時所有 characteristic 不要求加密、不配對，電子紙狀態列顯示「不安全」、開機 log 警告。只用在跟配對無關的測試（例如 30 分鐘串流）。
- **B. 序列埠指令**（USB）：`bonds` 列出綁定（位址、是否有 IRK）、`bonds clear` 清除全部（等同重置）。
- **C. App 診斷頁**（P3）：「移除裝置並重新設定」，清掉 iPhone 這邊（AccessorySetupKit 移除配件）。
- D. SC 除錯金鑰（讓 sniffer 能解密）：不做，需要側錄時再另外評估。

### 階段
| 階段 | 內容 | 完成條件（板子 + iPhone 實測） |
|---|---|---|
| **P1** | SC + bonding + NVS、characteristic 加密、notify 閘門、配對畫面（PWR 確認 / 長按取消）；先沿用「出廠 = 永遠可配對」 | 第一次連線兩邊顯示同一組數字、確認後同步正常；重開機與走遠再回來自動重連不再比對；未加密時讀 Status / 寫 Control 失敗 |
| **P2** | 三種裝置狀態、一般模式 10 秒踢除、配對模式（3 分鐘）、連線名額 2、廣播（service UUID + 名稱）、連線設定頁、重置 | 第二支手機（或電腦的 BLE 工具）在一般模式讀寫不到、也卡不住名額；配對模式能加第二支；重置後回到出廠 |
| **P3** | AccessorySetupKit 首次設定、`unpair`、綁定不一致的提示、mac-sim 加密權限 | App 從零設定一台、解除配對後能重新設定；裝置重置 / iPhone 移除配件兩種情況都能照提示恢復；`ProtocolSelfTest` 全過 |

## 影響
- 配對前 App 什麼都讀不到；首次使用一定要經過配對（含 mac-sim）。
- 加密對吞吐量的影響很小（AES-CCM 由控制器硬體處理，每包多 4 bytes MIC）；P1 重量整檔讀回速度（目前約 47 KB/s）。
- 開發時重燒韌體不會清 NVS 的綁定；`idf.py erase-flash` 會清掉（iPhone 那邊要跟著移除配件）。
- 與另一個 session 共用板子：P1 燒錄後，舊版 App 第一次連線會跳配對，要提醒使用者。
- 重置：只清除所有綁定（回到出廠狀態），**錄音保留**，重新配對後照常同步（2026-11-15 確認）。
- 連線設定頁從資訊頁下方的「連線設定 ›」進入（2026-11-15 確認，見 `device-ux.md`）。
