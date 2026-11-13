#include "power.h"

#include "esp_log.h"
#include "esp_pm.h"
#include "esp_sleep.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"

static const char *TAG = "power";

static esp_pm_lock_handle_t s_cpu_max, s_no_sleep;
static bool s_locked;
static portMUX_TYPE s_mux = portMUX_INITIALIZER_UNLOCKED;
static int64_t s_sleep_us, s_window_start;

// 在 IDLE task 上呼叫：累計實際輕睡眠的時間
static esp_err_t on_sleep_exit(int64_t sleep_time_us, void *arg) {
    (void)arg;
    portENTER_CRITICAL(&s_mux);
    s_sleep_us += sleep_time_us;
    portEXIT_CRITICAL(&s_mux);
    return ESP_OK;
}

void power_init(void) {
    esp_pm_config_t pm = {.max_freq_mhz = 240, .min_freq_mhz = 80, .light_sleep_enable = true};
    esp_err_t err = esp_pm_configure(&pm);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "esp_pm_configure 失敗：%s（沒有省電）", esp_err_to_name(err));
        return;
    }
    esp_pm_lock_create(ESP_PM_CPU_FREQ_MAX, 0, "active", &s_cpu_max);
    esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "active", &s_no_sleep);
    esp_pm_lock_acquire(s_cpu_max);
    esp_pm_lock_acquire(s_no_sleep);
    s_locked = true;
    esp_pm_sleep_cbs_register_config_t cbs = {.exit_cb = on_sleep_exit};
    esp_pm_light_sleep_register_cbs(&cbs);
    // 按鍵與觸控 INT 都是低電位有效：輕睡眠中用 GPIO 低電位喚醒（腳位在 board.c 設定）
    esp_sleep_enable_gpio_wakeup();
    s_window_start = esp_timer_get_time();
}

void power_set_standby(bool standby) {
    if (!s_cpu_max || standby == !s_locked) return;
    if (standby) {
        esp_pm_lock_release(s_no_sleep);
        esp_pm_lock_release(s_cpu_max);
    } else {
        esp_pm_lock_acquire(s_cpu_max);
        esp_pm_lock_acquire(s_no_sleep);
    }
    s_locked = !standby;
    ESP_LOGI(TAG, "%s", standby ? "待機：允許降頻與輕睡眠" : "工作中：全速、不睡眠");
}

uint8_t power_sleep_percent(void) {
    int64_t now = esp_timer_get_time();
    portENTER_CRITICAL(&s_mux);
    int64_t slept = s_sleep_us;
    s_sleep_us = 0;
    portEXIT_CRITICAL(&s_mux);
    int64_t span = now - s_window_start;
    s_window_start = now;
    if (span <= 0) return 0;
    int64_t pct = slept * 100 / span;
    return (uint8_t)(pct > 100 ? 100 : pct);
}
