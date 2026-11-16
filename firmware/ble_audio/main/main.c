// ble_audio 韌體：ESP32-S3 收音 → Opus → BLE（協定 v0.2）。
// 裝置邏輯在 components/bap_device（與 host 模擬器、Swift 自我測試共用）；這裡只把硬體接上去：
//   NimBLE（ble.c）、ES8311 + Opus（audio.c）、PWR 鍵 / 觸控 / SD / 電源（board.c）、NVS、系統時間。
// 所有 bap_device 呼叫都在 device task 上，其他 task 只把事件丟進佇列（bap_device.h 的執行緒規則）。
#include <stdio.h>
#include <string.h>
#include <sys/time.h>

#include "audio.h"
#include "driver/gpio.h"
#include "bap_device.h"
#include "ble.h"
#include "board.h"
#include "display.h"
#include "power.h"
#include "testcmd.h"
#include "driver/usb_serial_jtag.h"
#include <stdlib.h>
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_sleep.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"

static const char *TAG = "main";

#define FIRMWARE "esp32-0.1.0"
#define DEVICE_NAME "BLEAudio"
#define POLL_MS 10
#define STANDBY_POLL_MS 1000  // 待機時 device task 最多每秒醒一次（資訊頁逾時、時鐘分鐘、自動關機都夠用）

typedef enum {
    EV_CONTROL, EV_SUBSCRIBED, EV_FRAME, EV_KEY_SHORT, EV_KEY_LONG, EV_TOUCH, EV_PLAY_DONE, EV_CMD, EV_PAIR_REQ,
    EV_PAIR_DONE, EV_BONDS_CHANGED
} ev_type_t;

typedef struct {
    uint8_t type;
    uint16_t len;
    uint8_t data[256];
} event_t;

static QueueHandle_t s_queue;
static bap_device_t *s_dev;
static bool s_time_valid;
static bap_led_t s_led = BAP_LED_OFF;
static char s_name[24];
static uint16_t s_short_id;

static void post(ev_type_t type, const uint8_t *data, size_t len, TickType_t wait) {
    event_t e = {.type = (uint8_t)type, .len = (uint16_t)(len > sizeof e.data ? sizeof e.data : len)};
    if (data && e.len) memcpy(e.data, data, e.len);
    if (xQueueSend(s_queue, &e, wait) != pdTRUE) ESP_LOGW(TAG, "事件佇列滿，丟掉 type=%d", type);
}

// ---------------------------------------------------------------- 其他 task 的回呼（只丟事件）

static void on_control(const uint8_t *d, size_t n) { post(EV_CONTROL, d, n, 0); }
static void on_subscribed(bool on) {
    uint8_t b = on;
    post(EV_SUBSCRIBED, &b, 1, portMAX_DELAY);
}
static void on_mtu(uint16_t mtu) { (void)mtu; }  // bap_device 每次送之前都會問 max_notify
static void on_frame(const uint8_t *f, size_t n) { post(EV_FRAME, f, n, pdMS_TO_TICKS(20)); }
static void on_key(key_event_t k) { post(k == KEY_SHORT ? EV_KEY_SHORT : EV_KEY_LONG, NULL, 0, portMAX_DELAY); }
static void on_touch(int x, int y) {
    // 換成畫面座標（左上 = 0, 0）再交給 bap_device：左右分區與資訊頁下方的「連線設定」都由它判斷
    uint8_t p[2] = {100, 100};  // 讀不到座標：當作正中央
    if (x >= 0) {
        int h = TOUCH_ZONE_AXIS_X ? x : y, v = TOUCH_ZONE_AXIS_X ? y : x;
        if (TOUCH_ZONE_FLIP) h = 199 - h;
        if (TOUCH_Y_FLIP) v = 199 - v;
        p[0] = (uint8_t)(h < 0 ? 0 : h > 199 ? 199 : h);
        p[1] = (uint8_t)(v < 0 ? 0 : v > 199 ? 199 : v);
    }
    ESP_LOGI(TAG, "觸控 (%d, %d) → 畫面 (%u, %u)", x, y, p[0], p[1]);
    post(EV_TOUCH, p, 2, 0);
}
static void on_cmd_line(const char *line) { post(EV_CMD, (const uint8_t *)line, strlen(line) + 1, pdMS_TO_TICKS(100)); }
static void on_pairing_request(uint32_t code) { post(EV_PAIR_REQ, (const uint8_t *)&code, sizeof code, portMAX_DELAY); }
static void on_pairing_done(bool ok) {
    uint8_t b = ok;
    post(EV_PAIR_DONE, &b, 1, portMAX_DELAY);
}
static void on_bonds_changed(void) { post(EV_BONDS_CHANGED, NULL, 0, portMAX_DELAY); }
static void on_play_done(uint32_t token) { post(EV_PLAY_DONE, (const uint8_t *)&token, sizeof token, portMAX_DELAY); }

// ---------------------------------------------------------------- bap_device ops

static bool op_send_audio(void *c, const uint8_t *d, size_t n) { (void)c; return ble_notify_audio(d, n); }
static bool op_send_file(void *c, const uint8_t *d, size_t n) { (void)c; return ble_notify_file(d, n); }
static void op_send_status(void *c, const uint8_t *d, size_t n) { (void)c; ble_notify_status(d, n); }
static int op_max_notify(void *c) { (void)c; return ble_mtu() - 3; }
static uint32_t op_now_ms(void *c) { (void)c; return (uint32_t)(esp_timer_get_time() / 1000); }

static uint32_t op_unix_now(void *c) {
    (void)c;
    if (!s_time_valid) return 0;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint32_t)tv.tv_sec;
}

static void op_set_unix(void *c, uint32_t t, int16_t tz) {
    (void)c;
    display_set_tz(tz);  // 時區只影響畫面時鐘
    struct timeval tv = {.tv_sec = t};
    settimeofday(&tv, NULL);
    s_time_valid = true;
    board_rtc_write(t);  // 斷電後由 RTC 接手（開機時讀回）
}

static uint32_t op_load_next(void *c) {
    (void)c;
    nvs_handle_t h;
    uint32_t v = 0;
    if (nvs_open("bap", NVS_READONLY, &h) == ESP_OK) {
        nvs_get_u32(h, "next", &v);
        nvs_close(h);
    }
    return v;
}

static void op_save_next(void *c, uint32_t v) {
    (void)c;
    nvs_handle_t h;
    if (nvs_open("bap", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u32(h, "next", v);
        nvs_commit(h);
        nvs_close(h);
    }
}

static int op_bond_count(void *c) { (void)c; return ble_bond_count(); }
static void op_set_pairable(void *c, bool pairable, bool has_bonds) { (void)c; ble_set_pairable(pairable, has_bonds); }
static void op_clear_bonds(void *c) {
    (void)c;
    ble_bonds_clear();
    ble_bonds_log();
}
static void op_unpair_current(void *c) { (void)c; ble_unpair_current(); }

static void op_pairing_reply(void *c, bool accept) {
    (void)c;
    ble_pairing_reply(accept);
    if (accept) ble_bonds_log();
}

static uint64_t op_free_bytes(void *c) { (void)c; return board_sd_free_bytes(); }

static void op_power_info(void *c, uint8_t *bat, bool *chg) {
    (void)c;
    static int mv = -1;
    static uint32_t last_ms;
    uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
    if (mv < 0 || now - last_ms >= 10000) {  // 每 10 s 量一次就夠
        mv = board_battery_mv();
        last_ms = now;
    }
    *bat = mv < 0 ? 100 : board_battery_percent(mv);
    *chg = false;  // 充電狀態：board.md 沒有對應的 GPIO，未確認電路圖
}

static void op_recording_changed(void *c, bool on) {
    (void)c;
    if (on) audio_set_next_session(bap_device_current_session(s_dev));  // WAV 檔名跟 .baf 同一個 session
    audio_set_capturing(on);
}
static uint32_t s_play_token;  // 只在 device task 上讀寫
static bool op_play_start(void *c, const char *path, uint32_t frames) {
    (void)c;
    return audio_play_start(path, frames, ++s_play_token);
}
static void op_play_stop(void *c) { (void)c; audio_play_stop(); }
static void op_play_pause(void *c, bool paused) { (void)c; audio_play_pause(paused); }
static volatile bool s_standby;
static void op_standby_changed(void *c, bool on) {  // 在 device task 上呼叫
    (void)c;
    s_standby = on;
    power_set_standby(on);
    ble_set_low_power(on);
}

static void op_ui_changed(void *c, const bap_ui_t *u) {
    (void)c;
    s_led = u->led;
    display_update(u);
    static const char *names[] = {"關機", "待機", "錄音中", "同步中", "資訊", "播放中", "配對", "連線設定", "重置"};
    ESP_LOGI(TAG, "畫面：%s・%u 分・標記 %u・未同步 %u・%s%s", names[u->screen], (unsigned)u->minutes, u->markers,
             u->unsynced, u->connected ? "已連線" : "未連線", u->offline ? "（離線錄音）" : "");
}

static void op_power_off(void *c) {
    (void)c;
    if (!display_wait_idle(5000)) ESP_LOGW(TAG, "關機畫面沒刷完");  // 斷電後電子紙停在「已關機」
    board_power_off();
}
static void op_log(void *c, const char *m) { (void)c; ESP_LOGI("bap", "%s", m); }

// ---------------------------------------------------------------- LED（device-ux.md）

static void update_led(uint32_t now_ms) {
    bool on = false;
    switch (s_led) {
    case BAP_LED_OFF: on = false; break;
    case BAP_LED_ON: on = true; break;
    case BAP_LED_SLOW_BLINK: on = now_ms % 2000 < 200; break;  // 離線錄音：慢閃
    case BAP_LED_SYNC_PULSE: on = now_ms % 3000 < 100; break;  // 同步中：每 3 s 閃一下
    case BAP_LED_PAIR_BLINK: {  // 等待配對：每秒短閃兩下（與錄音的慢閃區分）
        uint32_t t = now_ms % 1000;
        on = t < 80 || (t >= 200 && t < 280);
        break;
    }
    }
    board_led_set(on);
}

// ---------------------------------------------------------------- 待機省電紀錄（E1.6 電池驗證）
// 電池供電時 USB 不在，log 看不到；記在 RAM，插回 USB（不會重開機）後用 `power` 指令印出。
typedef struct { uint32_t uptime_s; uint8_t sleep_pct; int16_t bat_mv; bool usb; } power_rec_t;
#define POWER_HIST 32
static power_rec_t s_power_hist[POWER_HIST];
static int s_power_n;

static void power_hist_add(uint8_t pct, uint32_t ms) {
    power_rec_t r = {.uptime_s = ms / 1000, .sleep_pct = pct, .bat_mv = (int16_t)board_battery_mv(),
                     .usb = usb_serial_jtag_is_connected()};
    s_power_hist[s_power_n++ % POWER_HIST] = r;
}

static void print_power_hist(void) {
    int n = s_power_n < POWER_HIST ? s_power_n : POWER_HIST;
    ESP_LOGI("cmd", "CMD: power %d 筆（每筆 = 待機 60 s）", n);
    for (int i = s_power_n - n; i < s_power_n; i++) {
        power_rec_t *r = &s_power_hist[i % POWER_HIST];
        ESP_LOGI("cmd", "CMD: power t=%us sleep=%u%% bat=%dmV usb=%d", (unsigned)r->uptime_s, r->sleep_pct, r->bat_mv, r->usb);
    }
}

// ---------------------------------------------------------------- 串口測試指令（ADR 0013）
// 走跟實體按鍵相同的入口（bap_device_short_press / long_press / touch_at），結果以「CMD:」開頭印出，方便腳本比對。

static void print_state(void) {
    bap_status_t st;
    bap_device_snapshot(s_dev, &st);
    ESP_LOGI("cmd", "CMD: state rec=%d play=%d standby=%d session=%u unsynced=%d kept=%d bitrate=%d wav=%d "
             "heap=%u psram=%u min_heap=%u bat_mv=%d time=%u",
             bap_device_recording(s_dev), bap_device_playing(s_dev), bap_device_standby(s_dev),
             (unsigned)bap_device_current_session(s_dev), bap_device_unsynced(s_dev), bap_device_kept(s_dev),
             audio_bitrate(), audio_wav_enabled(), (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
             (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL), board_battery_mv(),
             (unsigned)op_unix_now(NULL));
}

static void handle_cmd(char *line) {
    char *arg = strchr(line, ' ');
    if (arg) *arg++ = 0;
    bool rec = bap_device_recording(s_dev);
    if (!strcmp(line, "rec") && arg && !strcmp(arg, "start")) {
        if (rec) { ESP_LOGW("cmd", "CMD: err already recording"); return; }
        if (bap_device_playing(s_dev)) bap_device_long_press(s_dev);  // 播放器：長按退出
        bap_device_short_press(s_dev);
    } else if (!strcmp(line, "rec") && arg && !strcmp(arg, "stop")) {
        if (!rec) { ESP_LOGW("cmd", "CMD: err not recording"); return; }  // 沒在錄時長按 = 關機，擋掉
        bap_device_long_press(s_dev);
    } else if (!strcmp(line, "press")) {
        bap_device_short_press(s_dev);
    } else if (!strcmp(line, "long")) {
        bap_device_long_press(s_dev);
    } else if (!strcmp(line, "touch")) {
        bap_touch_zone_t z = !arg ? BAP_TOUCH_CENTER : *arg == 'l' ? BAP_TOUCH_LEFT : *arg == 'r' ? BAP_TOUCH_RIGHT
                                                                                              : BAP_TOUCH_CENTER;
        bap_device_touch_at(s_dev, z);
    } else if (!strcmp(line, "bitrate") && arg) {
        int bps = atoi(arg);
        if (bps < 6000 || bps > 64000) { ESP_LOGW("cmd", "CMD: err bitrate 6000-64000"); return; }
        audio_set_bitrate(bps);
        ESP_LOGI("cmd", "CMD: ok bitrate=%d（下一段錄音生效）", bps);
    } else if (!strcmp(line, "wav") && arg) {
        audio_set_wav(!strcmp(arg, "on"));
        ESP_LOGI("cmd", "CMD: ok wav=%d（下一段錄音生效）", audio_wav_enabled());
    } else if (!strcmp(line, "power")) {
        print_power_hist();
        return;
    } else if (!strcmp(line, "bonds")) {
        // ADR 0012 開發工具 B：列出 / 清除綁定（清除 = 裝置上的「重置」，錄音保留）
        if (arg && !strcmp(arg, "clear")) {
            ble_bonds_clear();
            bap_device_bonds_changed(s_dev);  // 回到出廠、可配對
            ESP_LOGI("cmd", "CMD: ok bonds cleared");
        }
        ble_bonds_log();
        return;
    } else if (!strcmp(line, "status")) {
        // 下面統一印狀態
    } else {
        ESP_LOGI("cmd", "CMD: help rec start|rec stop|press|long|touch [l|c|r]|bitrate <bps>|wav on|off|status|power|bonds [clear]");
        return;
    }
    print_state();
}

// ---------------------------------------------------------------- device task

static void refresh_status_value(void) {
    uint8_t b[32];
    bap_status_t s;
    bap_device_snapshot(s_dev, &s);
    ble_set_status_value(b, bap_msg_status(b, sizeof b, &s));
}

/// 執行中插拔 SD 卡（ADR 0014）：開機只掛載一次，之後在 App 指令、按鍵、觸控之前補掛載 / 偵測拔卡，
/// 讓「開機後才插卡」也能開始錄音。錄音或播放中檔案開著，不動。
static void sd_check(void) {
    static bool rescan_pending;
    if (bap_device_recording(s_dev) || bap_device_playing(s_dev)) return;
    if (board_sd_check()) rescan_pending = true;
    if (rescan_pending && bap_device_rescan_storage(s_dev)) rescan_pending = false;
}

static void device_task(void *arg) {
    (void)arg;
    event_t e;
    int64_t next_poll = esp_timer_get_time();
    uint32_t last_stats = 0, last_sleep_log = 0;
    for (;;) {
        int64_t wait_us = next_poll - esp_timer_get_time();
        TickType_t wait = wait_us <= 0 ? 0 : pdMS_TO_TICKS((wait_us + 999) / 1000);
        if (xQueueReceive(s_queue, &e, wait ? wait : 1) == pdTRUE) {
            switch (e.type) {
            case EV_CONTROL:
                sd_check();
                bap_device_handle_control(s_dev, e.data, e.len);
                break;
            case EV_SUBSCRIBED: bap_device_set_subscribed(s_dev, e.data[0]); break;
            case EV_FRAME: bap_device_push_frame(s_dev, e.data, e.len); break;
            case EV_KEY_SHORT:
                sd_check();
                bap_device_short_press(s_dev);
                break;
            case EV_KEY_LONG: bap_device_long_press(s_dev); break;
            case EV_TOUCH:
                sd_check();
                bap_device_touch_point(s_dev, e.data[0], e.data[1]);
                break;
            case EV_CMD:
                sd_check();  // 串口 `rec start` 跟按鍵一樣：開機後才插的卡也要先補掛載
                e.data[sizeof e.data - 1] = 0;
                handle_cmd((char *)e.data);
                break;
            case EV_BONDS_CHANGED: bap_device_bonds_changed(s_dev); break;
            case EV_PAIR_REQ: {
                uint32_t code;
                memcpy(&code, e.data, sizeof code);
                bap_device_pairing_request(s_dev, code);
                break;
            }
            case EV_PAIR_DONE:
                bap_device_pairing_done(s_dev, e.data[0]);
                if (e.data[0]) ble_bonds_log();
                break;
            case EV_PLAY_DONE: {
                uint32_t token;
                memcpy(&token, e.data, sizeof token);
                if (token == s_play_token) bap_device_play_finished(s_dev);  // 換段前剛好播完的舊段不算
                break;
            }
            }
        }
        int64_t now = esp_timer_get_time();
        if (now >= next_poll) {
            bap_device_poll(s_dev);
            refresh_status_value();
            uint32_t ms = (uint32_t)(now / 1000);
            update_led(ms);
            if (bap_device_recording(s_dev) && ms - last_stats >= 10000) {
                uint32_t frames, max_us, avg_us, overruns;
                audio_stats(&frames, &max_us, &avg_us, &overruns);
                ESP_LOGI(TAG, "Opus：%u frames、平均 %u µs、最大 %u µs、讀取逾時 %u；heap %u（最低 %u）、PSRAM %u",
                         (unsigned)frames, (unsigned)avg_us, (unsigned)max_us, (unsigned)overruns,
                         (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                         (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                         (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
                last_stats = ms;
            }
            if (!s_standby) {
                last_sleep_log = ms;
                power_sleep_percent();  // 重設統計窗：只算待機期間
            } else if (ms - last_sleep_log >= 60000) {
                uint8_t pct = power_sleep_percent();
                ESP_LOGI(TAG, "待機省電：過去 %u 秒輕睡眠 %u%%", (unsigned)((ms - last_sleep_log) / 1000), pct);
                power_hist_add(pct, ms);
                last_sleep_log = ms;
            }
            next_poll = now + (s_standby ? STANDBY_POLL_MS : POLL_MS) * 1000;
        }
    }
}

void app_main(void) {
    board_power_init();
    esp_reset_reason_t rr = esp_reset_reason();
    esp_sleep_wakeup_cause_t wc = esp_sleep_get_wakeup_cause();
    ESP_LOGI(TAG, "開機原因：reset=%d%s", (int)rr,
             rr == ESP_RST_DEEPSLEEP ? (wc == ESP_SLEEP_WAKEUP_EXT0 ? "（deep sleep 被 PWR 喚醒）" : "（deep sleep 喚醒）")
             : rr == ESP_RST_POWERON ? "（上電）" : "");
    power_init();  // 先鎖全速；bap_device 回報待機後才放開
    esp_err_t err = nvs_flash_init();
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        nvs_flash_erase();
        err = nvs_flash_init();
    }
    ESP_ERROR_CHECK(err);
    // 名稱帶短 ID（藍牙 MAC 最後 2 bytes），電子紙資訊頁與廣播一致，使用者對得上是哪一台（ADR 0012）
    uint8_t mac[6] = {0};
    esp_read_mac(mac, ESP_MAC_BT);
    s_short_id = (uint16_t)(mac[4] << 8 | mac[5]);
    snprintf(s_name, sizeof s_name, "%s-%04X", DEVICE_NAME, s_short_id);
    display_start(FIRMWARE, s_name);  // 要在 bap_device_create 之前：建立時就會送第一張畫面
    if (!board_sd_mount()) ESP_LOGW(TAG, "沒有 SD 卡：插卡後的第一個 App 指令 / 按鍵 / 觸控會補掛載（ADR 0014）");

    s_queue = xQueueCreate(64, sizeof(event_t));
    bap_device_config_t cfg;
    bap_device_config_default(&cfg);
    cfg.firmware = FIRMWARE;
    cfg.storage_dir = REC_DIR;
    cfg.bulk_per_pump = 6;  // 每 10 ms 最多 6 個補傳 / 檔案 notify（E4 量測後調）
    bap_device_ops_t ops = {
        .send_audio = op_send_audio, .send_file = op_send_file, .send_status = op_send_status,
        .max_notify = op_max_notify, .now_ms = op_now_ms, .unix_now = op_unix_now, .set_unix = op_set_unix,
        .load_next_session = op_load_next, .save_next_session = op_save_next, .free_bytes = op_free_bytes,
        .power_info = op_power_info, .recording_changed = op_recording_changed, .ui_changed = op_ui_changed,
        .power_off = op_power_off, .log = op_log, .play_start = op_play_start, .play_stop = op_play_stop,
        .play_pause = op_play_pause, .standby_changed = op_standby_changed, .pairing_reply = op_pairing_reply,
        .bond_count = op_bond_count, .set_pairable = op_set_pairable, .clear_bonds = op_clear_bonds,
        .unpair_current = op_unpair_current,
    };
    s_dev = bap_device_create(&cfg, &ops);
    if (!s_dev) {
        ESP_LOGE(TAG, "bap_device 建立失敗");
        return;
    }
    refresh_status_value();
    audio_set_play_done(on_play_done);
    if (!audio_init(on_frame)) ESP_LOGE(TAG, "音訊初始化失敗");
    uint32_t rtc_now;
    if (board_rtc_read(&rtc_now)) {
        struct timeval tv = {.tv_sec = rtc_now};
        settimeofday(&tv, NULL);
        s_time_valid = true;
        ESP_LOGI(TAG, "RTC 時間：%u（UTC）", (unsigned)rtc_now);
    }
    ESP_LOGI(TAG, "電池 %d mV", board_battery_mv());
    gpio_sleep_sel_dis(PIN_PA_CTRL);  // codec_board 重新設定過功放腳：輕睡眠時保持低（關），不要浮接

    xTaskCreatePinnedToCore(device_task, "device", 8192, NULL, 7, NULL, 0);
    ble_callbacks_t cb = {.control = on_control, .subscribed = on_subscribed, .mtu = on_mtu,
                          .pairing_request = on_pairing_request, .pairing_done = on_pairing_done,
                          .bonds_changed = on_bonds_changed};
    ble_start(s_name, s_short_id, &cb);
    board_keys_start(on_key);
    board_touch_start(on_touch);
    testcmd_start(on_cmd_line);
    ESP_LOGI(TAG, "%s 啟動完成", FIRMWARE);
}
