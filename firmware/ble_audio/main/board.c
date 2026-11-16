#include "board.h"

#include <sys/stat.h>

#include "codec_init.h"
#include "driver/i2c_master.h"
#include "driver/sdmmc_host.h"
#include "esp_log.h"
#include "esp_sleep.h"
#include "esp_timer.h"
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
    gpio_sleep_sel_dis(pin);  // 輕睡眠時維持原本的輸出（BAT_Control、電源開關不能浮接；ADR 0011）
}

void board_power_init(void) {
    out_pin(PIN_BAT_CONTROL, 1);
    out_pin(PIN_AUDIO_PWR, 0);
    out_pin(PIN_PA_CTRL, 0);
    out_pin(PIN_EPD_PWR, 1);  // 先關；display_start() 再開
    out_pin(PIN_LED, !LED_ON_LEVEL);
    gpio_install_isr_service(0);  // 按鍵與觸控共用
}

void board_power_off(void) {
    ESP_LOGI(TAG, "關機");
    gpio_set_level(PIN_AUDIO_PWR, 1);
    gpio_set_level(PIN_LED, !LED_ON_LEVEL);
    vTaskDelay(pdMS_TO_TICKS(50));
    gpio_set_level(PIN_BAT_CONTROL, 0);  // 電池供電：到這裡就斷電
    vTaskDelay(pdMS_TO_TICKS(200));
    // 還活著 = USB 供電：deep sleep，PWR（低電位）喚醒後重新開機。
    // 長按 1.5 s 就觸發關機，這時手通常還按著；直接睡會被同一個低電位立刻叫醒，看起來像「關機又開機」。
    // 所以先等放開（最多 10 s），放開後再等 100 ms 去彈跳。
    for (int i = 0; i < 1000 && gpio_get_level(PIN_PWR_KEY) == 0; i++) vTaskDelay(pdMS_TO_TICKS(10));
    vTaskDelay(pdMS_TO_TICKS(100));
    if (gpio_get_level(PIN_PWR_KEY) == 0) ESP_LOGW(TAG, "PWR 一直按著：deep sleep 會馬上被喚醒");
    gpio_wakeup_disable(PIN_TP_INT);  // 輕睡眠用的 GPIO 喚醒源；deep sleep 只用 PWR（ext0）
    esp_sleep_enable_ext0_wakeup(PIN_PWR_KEY, 0);
    ESP_LOGI(TAG, "USB 供電：進入 deep sleep，按 PWR 開機");
    esp_deep_sleep_start();
}

// ---------------------------------------------------------------- 按鍵

static key_cb_t s_key_cb;
static TaskHandle_t s_key_task, s_touch_task;

/// 低電位中斷：先關掉中斷（不然按住期間會一直觸發），交給 task 處理。輕睡眠中同一個低電位會喚醒 CPU。
static void low_level_isr(void *arg) {
    gpio_num_t pin = (gpio_num_t)(intptr_t)arg;
    gpio_intr_disable(pin);
    BaseType_t woke = pdFALSE;
    vTaskNotifyGiveFromISR(pin == PIN_PWR_KEY ? s_key_task : s_touch_task, &woke);
    portYIELD_FROM_ISR(woke);
}

static void low_level_input(gpio_num_t pin, bool pull_up) {
    gpio_config_t c = {.pin_bit_mask = 1ULL << pin, .mode = GPIO_MODE_INPUT,
                       .pull_up_en = pull_up ? GPIO_PULLUP_ENABLE : GPIO_PULLUP_DISABLE,
                       .intr_type = GPIO_INTR_LOW_LEVEL};
    gpio_config(&c);
    gpio_intr_disable(pin);
    gpio_isr_handler_add(pin, low_level_isr, (void *)(intptr_t)pin);
    gpio_sleep_sel_dis(pin);                       // 睡眠時保留上拉與輸入（不被 GPIO 隔離）
    gpio_wakeup_enable(pin, GPIO_INTR_LOW_LEVEL);  // 輕睡眠喚醒源（ADR 0011）
}

/// 沒按的時候不輪詢：等中斷。按下後每 10 ms 看一次，直到放開。
static void key_task(void *arg) {
    (void)arg;
    while (gpio_get_level(PIN_PWR_KEY) == 0) vTaskDelay(pdMS_TO_TICKS(KEY_POLL_MS));  // 開機那一下
    for (;;) {
        gpio_intr_enable(PIN_PWR_KEY);
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        int held = 0;
        bool long_fired = false;
        while (gpio_get_level(PIN_PWR_KEY) == 0) {
            vTaskDelay(pdMS_TO_TICKS(KEY_POLL_MS));
            held += KEY_POLL_MS;
            if (!long_fired && held >= LONG_MS) {
                long_fired = true;
                s_key_cb(KEY_LONG);
            }
        }
        if (!long_fired && held >= 2 * KEY_POLL_MS && held < SHORT_MAX_MS) s_key_cb(KEY_SHORT);
    }
}

void board_keys_start(key_cb_t cb) {
    s_key_cb = cb;
    low_level_input(PIN_PWR_KEY, false);  // 板上已有 10K 上拉
    xTaskCreatePinnedToCore(key_task, "keys", 3072, NULL, 5, &s_key_task, 1);
}

// ---------------------------------------------------------------- 觸控

static touch_cb_t s_touch_cb;
static i2c_master_dev_handle_t s_tp;

/// 讀第一點座標（照官方 port_ft6336.cpp：0x02 觸點數，0x03 起 4 bytes 為 XH XL YH YL，各取 12 bit）。
static bool touch_read(int *x, int *y) {
    if (!s_tp) return false;
    uint8_t reg = 0x02, n = 0, b[4];
    if (i2c_master_transmit_receive(s_tp, &reg, 1, &n, 1, 50) != ESP_OK || (n & 0x0F) == 0) return false;
    reg = 0x03;
    if (i2c_master_transmit_receive(s_tp, &reg, 1, b, 4, 50) != ESP_OK) return false;
    *x = ((b[0] & 0x0F) << 8) | b[1];
    *y = ((b[2] & 0x0F) << 8) | b[3];
    if (*x > 199) *x = 199;
    if (*y > 199) *y = 199;
    return true;
}

static void touch_task(void *arg) {
    (void)arg;
    TickType_t last = 0;
    for (;;) {
        gpio_intr_enable(PIN_TP_INT);
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        TickType_t now = xTaskGetTickCount();
        if (now - last >= pdMS_TO_TICKS(TOUCH_DEBOUNCE_MS)) {
            int x = -1, y = -1;
            if (!touch_read(&x, &y)) x = y = -1;
            s_touch_cb(x, y);
        }
        // 等 INT 回到高電位再開中斷（按住時 FT6336 會反覆拉低；300 ms 去彈跳照舊）
        for (int i = 0; i < 50 && gpio_get_level(PIN_TP_INT) == 0; i++) vTaskDelay(pdMS_TO_TICKS(20));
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
    i2c_master_bus_handle_t bus = get_i2c_bus_handle(0);  // codec_board 建立的匯流排
    i2c_device_config_t dc = {.dev_addr_length = I2C_ADDR_BIT_LEN_7, .device_address = TP_I2C_ADDR, .scl_speed_hz = 400000};
    if (!bus || i2c_master_bus_add_device(bus, &dc, &s_tp) != ESP_OK) {
        s_tp = NULL;
        ESP_LOGW(TAG, "FT6336 加不進 I2C 匯流排：觸控只能判斷有沒有按，不分區");
    }
    xTaskCreatePinnedToCore(touch_task, "touch", 3072, NULL, 4, &s_touch_task, 1);
    low_level_input(PIN_TP_INT, true);
}

void board_led_set(bool on) { gpio_set_level(PIN_LED, on ? LED_ON_LEVEL : !LED_ON_LEVEL); }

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

bool board_sd_mounted(void) { return s_card != NULL; }

bool board_sd_check(void) {
    // 板子的 TF 卡槽沒有卡偵測腳（只接 CLK / CMD / D0），只能用掛載 / CMD13 試。
    // 沒卡時掛載失敗要走完卡片初始化的逾時，所以最多每 2 秒試一次（ADR 0014）。
    static int64_t last_us;
    int64_t now = esp_timer_get_time();
    if (last_us && now - last_us < 2000000) return false;
    last_us = now;
    if (!s_card) {
        if (!board_sd_mount()) return false;
        ESP_LOGI(TAG, "SD 卡插入，已掛載");
        return true;
    }
    if (sdmmc_get_status(s_card) == ESP_OK) return false;
    ESP_LOGW(TAG, "SD 卡沒有回應（拔出？），卸載");
    esp_vfs_fat_sdcard_unmount(SD_MOUNT, s_card);
    s_card = NULL;
    return true;
}

uint64_t board_sd_free_bytes(void) {
    uint64_t total = 0, free = 0;
    if (!s_card || esp_vfs_fat_info(SD_MOUNT, &total, &free) != ESP_OK) return 0;
    return free;
}

// ---------------------------------------------------------------- 電池電壓（官方 V1/01_ADC_Test：ADC1 CH3 = GPIO4、12 dB、×2）

#include "esp_adc/adc_cali_scheme.h"
#include "esp_adc/adc_oneshot.h"

static adc_oneshot_unit_handle_t s_adc;
static adc_cali_handle_t s_adc_cali;

int board_battery_mv(void) {
    if (!s_adc) {
        adc_cali_curve_fitting_config_t cc = {.unit_id = ADC_UNIT_1, .atten = ADC_ATTEN_DB_12, .bitwidth = ADC_BITWIDTH_12};
        adc_oneshot_unit_init_cfg_t uc = {.unit_id = ADC_UNIT_1};
        adc_oneshot_chan_cfg_t ch = {.atten = ADC_ATTEN_DB_12, .bitwidth = ADC_BITWIDTH_12};
        if (adc_cali_create_scheme_curve_fitting(&cc, &s_adc_cali) != ESP_OK || adc_oneshot_new_unit(&uc, &s_adc) != ESP_OK ||
            adc_oneshot_config_channel(s_adc, ADC_CHANNEL_3, &ch) != ESP_OK) {
            ESP_LOGE(TAG, "BAT_ADC 初始化失敗");
            s_adc = NULL;
            return -1;
        }
    }
    int sum = 0, n = 0;
    for (int i = 0; i < 16; i++) {
        int raw, mv;
        if (adc_oneshot_read(s_adc, ADC_CHANNEL_3, &raw) == ESP_OK && adc_cali_raw_to_voltage(s_adc_cali, raw, &mv) == ESP_OK) {
            sum += mv;
            n++;
        }
    }
    return n ? sum * 2 / n : -1;  // 200K / 200K 分壓
}

uint8_t board_battery_percent(int mv) {
    // 單顆鋰電池放電曲線的粗略對照（無負載）；之後用實測放電曲線校正（E6）
    static const int pts[][2] = {{4150, 100}, {4000, 85}, {3900, 72}, {3800, 55}, {3700, 35}, {3600, 15}, {3450, 5}, {3300, 0}};
    if (mv >= pts[0][0]) return 100;
    for (size_t i = 1; i < sizeof pts / sizeof pts[0]; i++) {
        if (mv >= pts[i][0]) {
            int dv = pts[i - 1][0] - pts[i][0], dp = pts[i - 1][1] - pts[i][1];
            return (uint8_t)(pts[i][1] + (mv - pts[i][0]) * dp / dv);
        }
    }
    return 0;
}

// ---------------------------------------------------------------- RTC（PCF85063，I2C 0x51；暫存器照官方 SensorLib）

#include <time.h>

static i2c_master_dev_handle_t s_rtc;

static bool rtc_dev(void) {
    if (s_rtc) return true;
    i2c_master_bus_handle_t bus = get_i2c_bus_handle(0);
    i2c_device_config_t dc = {.dev_addr_length = I2C_ADDR_BIT_LEN_7, .device_address = 0x51, .scl_speed_hz = 100000};
    if (!bus || i2c_master_bus_add_device(bus, &dc, &s_rtc) != ESP_OK) s_rtc = NULL;
    return s_rtc != NULL;
}

static uint8_t bcd2dec(uint8_t v) { return (uint8_t)((v >> 4) * 10 + (v & 0x0F)); }
static uint8_t dec2bcd(int v) { return (uint8_t)(((v / 10) << 4) | (v % 10)); }

bool board_rtc_read(uint32_t *unix_utc) {
    uint8_t reg = 0x04, b[7];  // 0x04 秒 … 0x0A 年
    if (!rtc_dev() || i2c_master_transmit_receive(s_rtc, &reg, 1, b, sizeof b, 50) != ESP_OK) {
        ESP_LOGW(TAG, "RTC 讀取失敗");
        return false;
    }
    if (b[0] & 0x80) {  // OS：振盪器停過（斷電），時間不可信
        ESP_LOGW(TAG, "RTC 時間無效（OS 旗標：斷電過或從未設定）");
        return false;
    }
    struct tm t = {.tm_sec = bcd2dec(b[0] & 0x7F), .tm_min = bcd2dec(b[1] & 0x7F), .tm_hour = bcd2dec(b[2] & 0x3F),
                   .tm_mday = bcd2dec(b[3] & 0x3F), .tm_mon = bcd2dec(b[5] & 0x1F) - 1, .tm_year = bcd2dec(b[6]) + 100};
    // RTC 存 UTC；newlib 沒有設 TZ 時 mktime 就是 UTC
    time_t v = mktime(&t);
    if (v < 1704067200 || v > 2051222400) {  // 2024–2035 以外當成沒設定過（出廠時是任意值，實測讀到 2056 年）
        ESP_LOGW(TAG, "RTC 時間不合理（%lld），當作未設定", (long long)v);
        return false;
    }
    *unix_utc = (uint32_t)v;
    return true;
}

void board_rtc_write(uint32_t unix_utc) {
    time_t v = unix_utc;
    struct tm t;
    gmtime_r(&v, &t);
    uint8_t b[8] = {0x04, dec2bcd(t.tm_sec), dec2bcd(t.tm_min), dec2bcd(t.tm_hour), dec2bcd(t.tm_mday),
                    (uint8_t)t.tm_wday, dec2bcd(t.tm_mon + 1), dec2bcd(t.tm_year % 100)};  // 寫秒會清掉 OS 旗標
    if (!rtc_dev() || i2c_master_transmit(s_rtc, b, sizeof b, 50) != ESP_OK) ESP_LOGW(TAG, "RTC 寫入失敗");
}
