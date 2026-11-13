#include "board.h"

#include <sys/stat.h>

#include "driver/sdmmc_host.h"
#include "esp_log.h"
#include "esp_sleep.h"
#include "esp_vfs_fat.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "sdmmc_cmd.h"

static const char *TAG = "board";

#define KEY_POLL_MS 10
#define SHORT_MAX_MS 1000  // device-ux.md「按鍵對應」
#define LONG_MS 1500
#define TOUCH_DEBOUNCE_MS 300

static void out_pin(gpio_num_t pin, int level) {
    gpio_config_t c = {.pin_bit_mask = 1ULL << pin, .mode = GPIO_MODE_OUTPUT};
    gpio_config(&c);
    gpio_set_level(pin, level);
}

void board_power_init(void) {
    out_pin(PIN_BAT_CONTROL, 1);
    out_pin(PIN_AUDIO_PWR, 0);
    out_pin(PIN_PA_CTRL, 0);
    out_pin(PIN_EPD_PWR, 1);  // 先關；display_start() 再開
    out_pin(PIN_LED, 0);
}

void board_power_off(void) {
    ESP_LOGI(TAG, "關機");
    gpio_set_level(PIN_AUDIO_PWR, 1);
    gpio_set_level(PIN_LED, 0);
    vTaskDelay(pdMS_TO_TICKS(50));
    gpio_set_level(PIN_BAT_CONTROL, 0);  // 電池供電：到這裡就斷電
    vTaskDelay(pdMS_TO_TICKS(200));
    // 還活著 = USB 供電：deep sleep，PWR（低電位）喚醒後重新開機
    esp_sleep_enable_ext0_wakeup(PIN_PWR_KEY, 0);
    esp_deep_sleep_start();
}

// ---------------------------------------------------------------- 按鍵

static key_cb_t s_key_cb;

static void key_task(void *arg) {
    (void)arg;
    gpio_config_t c = {.pin_bit_mask = 1ULL << PIN_PWR_KEY, .mode = GPIO_MODE_INPUT};
    gpio_config(&c);
    while (gpio_get_level(PIN_PWR_KEY) == 0) vTaskDelay(pdMS_TO_TICKS(KEY_POLL_MS));  // 開機那一下
    int held = -1;  // -1 = 沒按
    bool long_fired = false;
    for (;;) {
        bool down = gpio_get_level(PIN_PWR_KEY) == 0;
        if (down) {
            if (held < 0) {
                held = 0;
                long_fired = false;
            } else {
                held += KEY_POLL_MS;
            }
            if (!long_fired && held >= LONG_MS) {
                long_fired = true;
                s_key_cb(KEY_LONG);
            }
        } else if (held >= 0) {
            if (!long_fired && held >= 2 * KEY_POLL_MS && held < SHORT_MAX_MS) s_key_cb(KEY_SHORT);
            held = -1;
        }
        vTaskDelay(pdMS_TO_TICKS(KEY_POLL_MS));
    }
}

void board_keys_start(key_cb_t cb) {
    s_key_cb = cb;
    xTaskCreatePinnedToCore(key_task, "keys", 3072, NULL, 5, NULL, 1);
}

// ---------------------------------------------------------------- 觸控

static touch_cb_t s_touch_cb;
static TaskHandle_t s_touch_task;

static void IRAM_ATTR touch_isr(void *arg) {
    (void)arg;
    BaseType_t woke = pdFALSE;
    vTaskNotifyGiveFromISR(s_touch_task, &woke);
    portYIELD_FROM_ISR(woke);
}

static void touch_task(void *arg) {
    (void)arg;
    TickType_t last = 0;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        TickType_t now = xTaskGetTickCount();
        if (now - last >= pdMS_TO_TICKS(TOUCH_DEBOUNCE_MS)) s_touch_cb();
        last = now;
    }
}

void board_touch_start(touch_cb_t cb) {
    s_touch_cb = cb;
    // RST：高 → 低 → 高，各 100 ms（13_FT6336_Test/main/ft6336_bsp.cpp）
    out_pin(PIN_TP_RST, 1);
    vTaskDelay(pdMS_TO_TICKS(100));
    gpio_set_level(PIN_TP_RST, 0);
    vTaskDelay(pdMS_TO_TICKS(100));
    gpio_set_level(PIN_TP_RST, 1);
    vTaskDelay(pdMS_TO_TICKS(100));
    xTaskCreatePinnedToCore(touch_task, "touch", 3072, NULL, 4, &s_touch_task, 1);
    gpio_config_t c = {.pin_bit_mask = 1ULL << PIN_TP_INT, .mode = GPIO_MODE_INPUT,
                       .pull_up_en = GPIO_PULLUP_ENABLE, .intr_type = GPIO_INTR_NEGEDGE};
    gpio_config(&c);
    gpio_install_isr_service(0);
    gpio_isr_handler_add(PIN_TP_INT, touch_isr, NULL);
}

void board_led_set(bool on) { gpio_set_level(PIN_LED, on ? 1 : 0); }

// ---------------------------------------------------------------- SD 卡

static sdmmc_card_t *s_card;

bool board_sd_mount(void) {
    // 設定照 04_SD_Card/components/sdcard_bsp/sdcard_bsp.c
    esp_vfs_fat_sdmmc_mount_config_t mount = {
        .format_if_mount_failed = false,
        .max_files = 8,  // 錄音 .BAF + .MRK、補傳、傳檔、.INF、掃描
        .allocation_unit_size = 16 * 1024 * 3,
    };
    sdmmc_host_t host = SDMMC_HOST_DEFAULT();
    host.max_freq_khz = SDMMC_FREQ_HIGHSPEED;
    sdmmc_slot_config_t slot = SDMMC_SLOT_CONFIG_DEFAULT();
    slot.width = 1;
    slot.clk = PIN_SD_CLK;
    slot.cmd = PIN_SD_CMD;
    slot.d0 = PIN_SD_D0;
    esp_err_t err = esp_vfs_fat_sdmmc_mount(SD_MOUNT, &host, &slot, &mount, &s_card);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "SD 卡掛載失敗：%s", esp_err_to_name(err));
        return false;
    }
    sdmmc_card_print_info(stdout, s_card);
    mkdir(REC_DIR, 0775);
    return true;
}

uint64_t board_sd_free_bytes(void) {
    uint64_t total = 0, free = 0;
    if (!s_card || esp_vfs_fat_info(SD_MOUNT, &total, &free) != ESP_OK) return 0;
    return free;
}
