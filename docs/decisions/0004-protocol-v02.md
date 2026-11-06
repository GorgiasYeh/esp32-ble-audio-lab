# 0004 協定 v0.2 的設計取捨

- 日期：2026-11-06
- 狀態：採用（規格：`docs/research/ble-gatt.md`；編解碼與位元組範例測試：`shared/BLEAudioKit` 的 `ProtocolV2`）

## 背景
v0.1 只為 E0.5 驗證 Notify 能否持續收而設計：seq 以封包計、Control 沒有回應、沒有 session 與檔案。
E0.6 要在板子到貨前做完錄音控制、即時串流、檔案傳輸、補傳（F1–F9），需要一份可當韌體合約的協定。

## 選項與決定
1. **seq 以封包計 vs 以 Opus frame 計** → 以 **frame** 計（每 frame 固定 20 ms）。
   即時串流與補傳的封包可以合併不同數量的 frame，缺口、補傳範圍、標記位置都用同一個座標；時間 = seq × 20 ms，不必另送時間戳。
2. **Opus frame 長度不固定** → 每個 frame 前加 `len u8`，封包與裝置檔案用同一種 frame 編碼，裝置存檔可以直接轉送。
3. **回應放哪裡**：Control 用 Write With Response 只能確認「寫到了」，不能帶結果 → 回應走 **Status Notify**（kind 0x02，帶 req_id），與裝置主動事件共用一條通道，App 只要處理一個訊息串。
4. **檔案資料走 Audio 還是獨立 characteristic** → 新增 **File** characteristic，避免檔案分塊與即時音訊互相阻塞、也不用在 Audio 封包加型別欄位。
5. **跨封包組裝** → 不做。每則訊息都要放進一個 notify（要求 MTU ≥ 185，iPhone 實測 515），清單類回應改用分頁。韌體不必寫重組邏輯。
6. **檔案傳輸時機** → v0.2 只傳**已結束**的段；錄音中的資料靠即時串流與 resend。
7. **檔案完整性** → 整檔 CRC32（zlib 相同演算法），App 驗證相同後才能刪除裝置上的檔案。
8. **故障注入** → 放在協定裡（`setFault`），只有虛擬裝置實作，韌體回 `unsupported`；App 的自我測試（F8）可用同一套指令跑。

## 影響
- App、虛擬裝置（P2 起）、韌體（E4 起）都改用 v0.2；v0.1 型別（`AudioPacket`、`DeviceStatus`）在 P2 遷移後移除。
- E0.5 的 70 bytes 假封包改為 71 bytes（多一個 `len`）；吞吐量約 3.6 KB/s，影響可忽略。
- 位元組範例列在規格與單元測試，韌體單元測試必須產出相同的 bytes。
- 未決：一包合併幾個 frame、加密配對、大檔傳輸速度（是否改 L2CAP CoC），在 E4 量測後另寫 ADR。
