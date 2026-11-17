# 研究筆記索引

每個主題查完寫一段結論與來源連結。

## 收音：ES8311 + I2S
- [ ] 官方範例怎麼初始化 ES8311（esp_codec_dev？）
- [ ] 支援的取樣率、增益、AGC / 降噪選項
- 結論：

## Opus on ESP32-S3
- [x] Espressif `esp_audio_codec` 的 Opus encoder 用法與授權
- [ ] 16kHz / 20ms / 24kbps 的 CPU 與記憶體成本
- 結論（2026-11-07，ADR 0008）：
  - 用 `espressif/esp_audio_codec` 2.6.2。API：`esp_opus_enc_open` / `esp_opus_enc_process` / `esp_opus_enc_close`，設定 `esp_opus_enc_config_t`（`include/encoder/impl/esp_opus_enc.h`）。
  - 授權是 Espressif Modified MIT，限用於 Espressif 晶片。編碼在 ESP32 上執行，沒有問題。
  - Flash 約 139 KB。CPU 待 E3：韌體每 10 秒 log 平均與最大編碼時間。

## NimBLE GATT server
- [x] ESP-IDF 的 `bleprph` 範例
- [x] MTU、Data Length Extension、2M PHY 設定方式
- 結論（2026-11-07，`firmware/ble_audio/main/ble.c`）：
  - MTU：`CONFIG_BT_NIMBLE_ATT_PREFERRED_MTU=517` 加上 `ble_att_set_preferred_mtu`。
  - 連線後：`ble_hs_hci_util_set_data_len(conn, 251, 2120)`、`ble_gap_set_prefered_le_phy(… 2M …)`、`ble_gap_update_params`（15–30 ms）。
  - notify 用 `ble_gatts_notify_custom`，mbuf 不夠時回錯誤，當作背壓。
  - 實際協商結果待 E4 從 log 記錄。

## iOS CoreBluetooth
- [ ] `bluetooth-central` 背景模式的限制
- [ ] State Restoration（CBCentralManagerOptionRestoreIdentifierKey）
- [ ] 通話中 BLE 行為
- 結論：

## SD 卡
- [ ] FATFS 寫入效能、斷電保護
- [ ] 環形緩衝設計
- 結論：

## 語音辨識服務比較（通用研究）
| 服務 | 中文 / 台語混用 | 串流 | 講者分離 | 價格 | 資料是否用於訓練 |
|---|---|---|---|---|---|
| Apple `SpeechTranscriber`（iOS/macOS 26） | 有中文；zh-TW 待確認；台語未測 | 有 | 無 | 免費（裝置上） | 不離開裝置 |
| OpenAI `gpt-transcribe` | 未測 | 無 | 無 | US$0.0045/分 | API 預設不用（待確認條款） |
| OpenAI `gpt-4o-transcribe-diarize` | 未測 | 無 | 有 | US$0.006/分 | 同上 |
| OpenAI `gpt-live-transcribe` | 未測 | 有 | 無 | US$0.017/分 | 同上 |
| Claude API | 不支援音訊，只能做摘要 | — | — | — | — |

- 結論（2026-11-17）：先用 Apple 辨識 + Claude 摘要；詳見 `stt-summary-apis.md`。
