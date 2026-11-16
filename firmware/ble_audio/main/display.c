#include "display.h"

#include <string.h>

#include "epd.h"
#include "sdkconfig.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "ui_draw.h"

static const char *TAG = "display";

#define PARTIALS_BEFORE_FULL 10  // device-ux.md：局刷 10 次後全刷一次清殘影

static TaskHandle_t s_task;
static SemaphoreHandle_t s_lock;
static SemaphoreHandle_t s_done;  // 每畫完一張 give 一次
static bap_ui_t s_pending;
static uint32_t s_requested, s_drawn;  // 序號：requested > drawn 代表還有沒畫的
static ui_info_t s_info;
static uint8_t s_fb[EPD_FB_BYTES];

static void display_task(void *arg) {
    (void)arg;
    epd_init();
    int partials = PARTIALS_BEFORE_FULL;  // 第一張強制全刷
    bap_ui_t last = {0};
    bool have_last = false;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        xSemaphoreTake(s_lock, portMAX_DELAY);
        bap_ui_t u = s_pending;
        uint32_t seq = s_requested;
        ui_info_t info = s_info;
        xSemaphoreGive(s_lock);

        // LED 欄位不影響畫面；其他都一樣就不刷
        bap_ui_t a = u, b = last;
        a.led = b.led = 0;
        if (!have_last || memcmp(&a, &b, sizeof a) != 0) {
            ui_draw(s_fb, &u, &info);
            // 關機畫面要長期保留：全刷，畫完讓電子紙睡
            // 播放器裡連續操作時不插入 2 秒的全刷（離開播放器的第一張再補）；殘影最多累積到 3 倍
            bool due = partials >= (u.screen == BAP_SCREEN_PLAYING ? 3 * PARTIALS_BEFORE_FULL : PARTIALS_BEFORE_FULL);
            // 進入配對畫面全刷：配對碼要清楚，不留上一個畫面的殘影（25 s 的確認時間夠等 2 s）
            bool entering_pair = u.screen == BAP_SCREEN_PAIRING && (!have_last || last.screen != BAP_SCREEN_PAIRING);
            bool full = due || u.screen == BAP_SCREEN_OFF || entering_pair;
            int64_t t0 = esp_timer_get_time();
            if (full) {
                epd_show_full(s_fb);
                partials = 0;
            } else {
                epd_show_partial(s_fb);
                partials++;
            }
            ESP_LOGI(TAG, "%s %d ms", full ? "全刷" : "局刷", (int)((esp_timer_get_time() - t0) / 1000));
            if (u.screen == BAP_SCREEN_OFF) epd_sleep();
            last = u;
            have_last = true;
        }

        xSemaphoreTake(s_lock, portMAX_DELAY);
        s_drawn = seq;
        xSemaphoreGive(s_lock);
        xSemaphoreGive(s_done);
    }
}

void display_start(const char *firmware, const char *name) {
    s_lock = xSemaphoreCreateMutex();
    s_done = xSemaphoreCreateBinary();
    s_info = (ui_info_t){.firmware = firmware, .name = name, .tz_offset_min = 0,
#if !CONFIG_BAP_BLE_SECURITY
                         .insecure = true,
#endif
    };
    // core 0、比 device task 低：電子紙 BUSY 期間只是 vTaskDelay，不搶音訊（core 1）
    xTaskCreatePinnedToCore(display_task, "display", 4096, NULL, 3, &s_task, 0);
}

void display_update(const bap_ui_t *u) {
    xSemaphoreTake(s_lock, portMAX_DELAY);
    s_pending = *u;
    s_requested++;
    xSemaphoreGive(s_lock);
    xTaskNotifyGive(s_task);
}

void display_set_tz(int16_t offset_min) {
    xSemaphoreTake(s_lock, portMAX_DELAY);
    s_info.tz_offset_min = offset_min;
    xSemaphoreGive(s_lock);
}

bool display_wait_idle(uint32_t timeout_ms) {
    int64_t deadline = esp_timer_get_time() + (int64_t)timeout_ms * 1000;
    for (;;) {
        xSemaphoreTake(s_lock, portMAX_DELAY);
        bool idle = s_drawn == s_requested;
        xSemaphoreGive(s_lock);
        if (idle) return true;
        int64_t left = deadline - esp_timer_get_time();
        if (left <= 0) return false;
        xSemaphoreTake(s_done, pdMS_TO_TICKS(left / 1000 + 1));
    }
}
