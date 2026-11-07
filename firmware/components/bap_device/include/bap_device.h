// 裝置邏輯（協定 v0.2）的 C 實作：錄音狀態機、Control 指令、即時串流與背壓、補傳、檔案列表 / 讀取 / 刪除、
// 按鍵與觸控、畫面模型。對應 Swift 的 VirtualDevice（shared/BLEAudioKit/Sources/BLEAudioKit/VirtualDevice.swift），
// 差別：不支援故障注入（setFault 回 unsupported、capabilities = 0）；錄音存成真的檔案（POSIX stdio）。
//
// 與硬體無關：BLE、音訊擷取 / Opus、RTC、電量都透過 bap_device_ops_t 回呼。韌體（NimBLE + SD）與
// host 模擬器（firmware/host_sim，Swift 自我測試用）共用同一份。
//
// 執行緒：所有 bap_device_* 函式必須在同一個 task / 執行緒呼叫（韌體用一個 device task + 事件佇列）。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "bap_proto.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BAP_SCREEN_OFF,
    BAP_SCREEN_IDLE,
    BAP_SCREEN_RECORDING,
    BAP_SCREEN_SYNCING,
    BAP_SCREEN_INFO,
} bap_screen_t;

typedef enum { BAP_LED_OFF, BAP_LED_ON, BAP_LED_SLOW_BLINK, BAP_LED_SYNC_PULSE } bap_led_t;

/// 畫面模型（docs/research/device-ux.md）。內容有變才呼叫 ui_changed；怎麼畫、全刷或局刷由韌體決定。
typedef struct {
    bap_screen_t screen;
    bap_led_t led;
    bool connected;
    bool offline;           // 錄音中但沒有連線
    uint32_t minutes;       // 錄音時長（分鐘）
    uint16_t markers;
    uint16_t unsynced;
    uint8_t sync_percent;   // 以 10% 為單位
    uint8_t battery;
    uint16_t free_minutes;
    uint32_t clock_minute;  // unix / 60；未對時為 0
} bap_ui_t;

typedef struct {
    void *ctx;
    /// Audio / File notify。回傳 false = 傳送佇列滿（背壓），之後要呼叫 bap_device_transport_ready()。
    bool (*send_audio)(void *ctx, const uint8_t *data, size_t len);
    bool (*send_file)(void *ctx, const uint8_t *data, size_t len);
    /// Status notify（狀態、回應、事件）；必須可靠送達（韌體佇列滿時自行重試）。
    void (*send_status)(void *ctx, const uint8_t *data, size_t len);
    /// 一個 notify 最多幾 bytes（MTU − 3）。
    int (*max_notify)(void *ctx);
    /// 單調遞增的毫秒（esp_timer / clock_gettime）。
    uint32_t (*now_ms)(void *ctx);
    /// 目前 unix 秒；未對時回 0。
    uint32_t (*unix_now)(void *ctx);
    void (*set_unix)(void *ctx, uint32_t unix_time, int16_t tz_offset_min);
    /// 下一個 session 編號（NVS）。load 回 0 代表沒有存過。
    uint32_t (*load_next_session)(void *ctx);
    void (*save_next_session)(void *ctx, uint32_t next);
    /// 儲存空間剩餘 bytes；NULL 時視為 600 分鐘。
    uint64_t (*free_bytes)(void *ctx);
    void (*power_info)(void *ctx, uint8_t *battery_percent, bool *charging);
    /// 開始 / 停止音訊擷取（開始時重設 Opus 編碼器）。之後每 20 ms 呼叫 bap_device_push_frame()。
    void (*recording_changed)(void *ctx, bool recording);
    void (*ui_changed)(void *ctx, const bap_ui_t *ui);
    /// 長按關機（韌體進 deep sleep、停止廣播）。
    void (*power_off)(void *ctx);
    void (*log)(void *ctx, const char *msg);
} bap_device_ops_t;

typedef struct {
    const char *firmware;       // getInfo 的韌體字串（≤ 32 bytes）
    const char *storage_dir;    // 錄音資料夾（例如 "/sdcard/rec"），必須已存在
    uint32_t first_session;     // 沒有存過編號時從這裡開始
    int pending_limit;          // 即時串流背壓佇列上限（封包數），超過丟最舊的
    int bulk_per_pump;          // 每次 bap_device_poll 最多送幾個補傳 / 檔案 notify
    uint32_t marker_min_interval_ms;
    uint32_t info_page_ms;
    uint32_t bytes_per_minute;  // 估算剩餘分鐘數用
    int max_files;              // 最多記幾段未同步的錄音
} bap_device_config_t;

typedef struct bap_device bap_device_t;

void bap_device_config_default(bap_device_config_t *cfg);
/// 建立並掃描 storage_dir（含斷電恢復：沒有 .inf 的 .baf 會重新計算）。失敗回 NULL。
bap_device_t *bap_device_create(const bap_device_config_t *cfg, const bap_device_ops_t *ops);
void bap_device_destroy(bap_device_t *dev);

// 傳輸層事件
void bap_device_set_subscribed(bap_device_t *dev, bool subscribed);
void bap_device_handle_control(bap_device_t *dev, const uint8_t *data, size_t len);
void bap_device_transport_ready(bap_device_t *dev);

/// 錄音中每 20 ms 一個 Opus frame（≤ 255 bytes）。寫檔並即時送出。
void bap_device_push_frame(bap_device_t *dev, const uint8_t *frame, size_t len);
/// 週期呼叫（建議 10 ms）：送補傳 / 檔案分塊、資訊頁逾時、時鐘分鐘變化。
void bap_device_poll(bap_device_t *dev);

// 實體輸入（按住時間的判斷由韌體的按鍵驅動完成）
void bap_device_short_press(bap_device_t *dev);
void bap_device_long_press(bap_device_t *dev);
void bap_device_touch(bap_device_t *dev);
/// 低電量 / 儲存錯誤等自動停止。
void bap_device_auto_stop(bap_device_t *dev, bap_stop_reason_t reason);

// 唯讀狀態
bool bap_device_recording(const bap_device_t *dev);
uint32_t bap_device_current_session(const bap_device_t *dev);
int bap_device_unsynced(const bap_device_t *dev);
void bap_device_snapshot(const bap_device_t *dev, bap_status_t *out);

#ifdef __cplusplus
}
#endif
