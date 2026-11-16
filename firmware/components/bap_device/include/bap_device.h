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
    BAP_SCREEN_PLAYING,  // 本機試聽（ADR 0010）
    BAP_SCREEN_PAIRING,  // 數字比對配對（ADR 0012）
    BAP_SCREEN_SETTINGS, // 連線設定：配對新手機 / 重置（從資訊頁下方進入）
    BAP_SCREEN_RESET,    // 重置確認（清除所有配對，錄音保留）
} bap_screen_t;

/// 配對畫面的階段（ADR 0012）：比對數字 → 已確認、等手機 → 成功 / 失敗（顯示 2 s 後回原畫面）。
typedef enum { BAP_PAIR_NONE, BAP_PAIR_CONFIRM, BAP_PAIR_WAITING, BAP_PAIR_OK, BAP_PAIR_FAILED } bap_pair_phase_t;

/// 觸控位置：畫面左右三等分（播放器：上一段 / 暫停 / 下一段）。需要更細的位置用 bap_device_touch_point()。
typedef enum { BAP_TOUCH_CENTER, BAP_TOUCH_LEFT, BAP_TOUCH_RIGHT } bap_touch_zone_t;

typedef enum { BAP_LED_OFF, BAP_LED_ON, BAP_LED_SLOW_BLINK, BAP_LED_SYNC_PULSE, BAP_LED_PAIR_BLINK } bap_led_t;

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
    bool can_play;          // 資訊頁：有錄音可以試聽（觸控會播放）
    uint32_t play_session;  // 播放中：段號
    uint32_t play_seconds;  // 播放中：這段的長度
    bool play_paused;
    uint16_t play_index;    // 播放中：第幾段（1 = 最新）
    uint16_t play_count;    // 播放中：裝置上共幾段（未同步 + 已同步保留）
    uint8_t pair_phase;     // bap_pair_phase_t（配對畫面）
    uint32_t pair_code;     // 6 位數配對碼（0–999999）
    uint8_t pair_seconds;   // 比對剩餘秒數，以 10 s 為單位（倒數每 10 s 局刷一次）
    bool pairable;          // 接受新手機配對（出廠或配對模式）：待機畫面改成「等待配對」
    uint8_t pair_mode_minutes; // 配對模式剩餘分鐘（無條件進位）；出廠狀態為 0（不逾時）
    uint8_t bonds;          // 已綁定的手機數（資訊頁、連線設定）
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
    /// 本機試聽（ADR 0010）：從 path（.baf）解碼播放 frames 個 frame。回 false = 無法播放。
    /// 播完（不是被 play_stop 停掉）要呼叫 bap_device_play_finished()。
    bool (*play_start)(void *ctx, const char *path, uint32_t frames);
    void (*play_stop)(void *ctx);
    /// 暫停 / 繼續目前這段（停在原位，不關檔）。
    void (*play_pause)(void *ctx, bool paused);
    /// 進入 / 離開待機（開機中、沒在錄音 / 播放 / 傳檔 / 補傳）。韌體據此切換省電設定（ADR 0011）。
    void (*standby_changed)(void *ctx, bool standby);
    /// 長按關機（韌體進 deep sleep、停止廣播）。
    void (*power_off)(void *ctx);
    void (*log)(void *ctx, const char *msg);
    /// 數字比對的回覆（ADR 0012）：使用者按 PWR 確認 = true；長按取消、逾時、忙碌中 = false。
    /// 每個 bap_device_pairing_request 剛好回覆一次。
    void (*pairing_reply)(void *ctx, bool accept);
    /// 已綁定的手機數（NVS）。NULL 時視為 0（出廠）。
    int (*bond_count)(void *ctx);
    /// 是否接受新的配對（出廠或配對模式）；has_bonds 給廣播旗標用。狀態改變才呼叫。
    void (*set_pairable)(void *ctx, bool pairable, bool has_bonds);
    /// 重置：清除所有綁定（錄音保留）。
    void (*clear_bonds)(void *ctx);
    /// unpair 指令的回應送出後：刪除目前這支手機的綁定並斷線。完成後呼叫 bap_device_bonds_changed()。
    void (*unpair_current)(void *ctx);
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
    int max_files;              // 最多記幾段未同步的錄音；已同步保留的段也最多這麼多
    uint64_t min_free_bytes;    // 剩餘空間低於此值時，從最舊的已同步段開始刪（ADR 0010）
    uint32_t auto_off_ms;       // 待機且沒有連線滿這麼久就自動關機；0 = 不自動關機（ADR 0011）
    uint32_t pair_confirm_ms;   // 配對碼等使用者確認的時間（SMP 本身 30 s 逾時，要比它短）
    uint32_t pair_result_ms;    // 「已配對 / 配對失敗」顯示多久
    uint32_t pair_mode_ms;      // 配對模式多久後自動結束（ADR 0012：3 分鐘）
    uint32_t settings_page_ms;  // 連線設定 / 重置確認沒有操作多久後返回
} bap_device_config_t;

/// 錄音中的 frame 位置索引（補傳用）分塊存放（ADR 0014）：每塊 2^SHIFT 個 u32，只配新塊、不搬舊塊，
/// 記憶體線性成長、不需要「舊 + 新」同時存在。host 測試用 -DBAP_OFFSET_CHUNK_SHIFT=4 測換塊邊界。
#ifndef BAP_OFFSET_CHUNK_SHIFT
#define BAP_OFFSET_CHUNK_SHIFT 16  // 65536 frames ≈ 21.8 分鐘、256 KB 一塊
#endif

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
/// 觸控（不分區，等於 BAP_TOUCH_CENTER）。
void bap_device_touch(bap_device_t *dev);
void bap_device_touch_at(bap_device_t *dev, bap_touch_zone_t zone);
/// 觸控座標（0–199，x 小 = 左、y 小 = 上）。資訊頁下方 40 px 進入連線設定；連線設定頁分左右兩半。
void bap_device_touch_point(bap_device_t *dev, int x, int y);
/// 試聽播完（韌體的播放 task 讀到檔尾）：自動接著播下一段（較舊），沒有了就回待機。
void bap_device_play_finished(bap_device_t *dev);
/// 配對（ADR 0012）：BLE 要求數字比對時呼叫，code = 6 位數。不接受配對、錄音 / 播放中直接回覆拒絕。
void bap_device_pairing_request(bap_device_t *dev, uint32_t code);
/// 配對結束（成功或失敗，含斷線）。沒有在配對時忽略（已綁定手機的重新加密不經過這裡）。
void bap_device_pairing_done(bap_device_t *dev, bool ok);
/// 綁定在裝置邏輯以外改變了（unpair 完成、序列埠清除）：重新讀 bond_count。
void bap_device_bonds_changed(bap_device_t *dev);
/// 低電量 / 儲存錯誤等自動停止。
void bap_device_auto_stop(bap_device_t *dev, bap_stop_reason_t reason);

// 唯讀狀態
/// 儲存空間換了（執行中插卡 / 拔卡，ADR 0014）：重新掃描 storage_dir、更新狀態與畫面。
/// 錄音、播放、傳檔、補傳中不掃（回 false，稍後再呼叫）。
bool bap_device_rescan_storage(bap_device_t *dev);
bool bap_device_recording(const bap_device_t *dev);
bool bap_device_playing(const bap_device_t *dev);
bool bap_device_standby(const bap_device_t *dev);
/// 已同步、保留在裝置上供試聽的段數。
int bap_device_kept(const bap_device_t *dev);
uint32_t bap_device_current_session(const bap_device_t *dev);
int bap_device_unsynced(const bap_device_t *dev);
void bap_device_snapshot(const bap_device_t *dev, bap_status_t *out);

#ifdef __cplusplus
}
#endif
