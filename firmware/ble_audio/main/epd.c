#include "epd.h"

#include <string.h>

#include "board.h"
#include "driver/gpio.h"
#include "driver/spi_master.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TAG = "epd";

static spi_device_handle_t s_spi;
static bool s_partial_mode;  // 目前載入的是局刷 LUT

// LUT_FULL / LUT_PARTIAL：建置時從官方範例抽出（scripts/make-epd-lut.py），不進版控
#include "epd_lut.h"

// ---------------------------------------------------------------- SPI 與控制線

static void wait_busy(void) {
    int ms = 0;
    while (gpio_get_level(PIN_EPD_BUSY) == 1) {  // 高 = 忙
        vTaskDelay(pdMS_TO_TICKS(5));
        if ((ms += 5) == 5000) ESP_LOGW(TAG, "BUSY 超過 5 s");
    }
}

static void write(bool data, const uint8_t *buf, size_t len) {
    gpio_set_level(PIN_EPD_DC, data);
    gpio_set_level(PIN_EPD_CS, 0);
    spi_transaction_t t = {.length = 8 * len, .tx_buffer = buf};
    ESP_ERROR_CHECK(spi_device_polling_transmit(s_spi, &t));
    gpio_set_level(PIN_EPD_CS, 1);
}

static void cmd(uint8_t c) { write(false, &c, 1); }
static void data(uint8_t d) { write(true, &d, 1); }

static void reset(void) {
    gpio_set_level(PIN_EPD_RST, 1);
    vTaskDelay(pdMS_TO_TICKS(50));
    gpio_set_level(PIN_EPD_RST, 0);
    vTaskDelay(pdMS_TO_TICKS(20));
    gpio_set_level(PIN_EPD_RST, 1);
    vTaskDelay(pdMS_TO_TICKS(50));
    wait_busy();
}

static void set_lut(const uint8_t *lut) {
    cmd(0x32);
    write(true, lut, 153);
    wait_busy();
    cmd(0x3F); data(lut[153]);
    cmd(0x03); data(lut[154]);
    cmd(0x04); data(lut[155]); data(lut[156]); data(lut[157]);
    cmd(0x2C); data(lut[158]);
}

// ---------------------------------------------------------------- 全刷 / 局刷初始化（官方 EPD_Init / EPD_Init_Partial）

static void init_full(void) {
    reset();
    cmd(0x12);  // SWRESET
    wait_busy();
    cmd(0x01); data(0xC7); data(0x00); data(0x01);  // Driver output control：200 列
    cmd(0x11); data(0x01);                          // Data entry：X 遞增、Y 遞減
    cmd(0x44); data(0x00); data((EPD_W - 1) >> 3);  // RAM X 範圍
    cmd(0x45); data(EPD_H - 1); data(0x00); data(0x00); data(0x00);  // RAM Y 範圍（199 → 0）
    cmd(0x3C); data(0x01);  // Border
    cmd(0x18); data(0x80);  // 內建溫度感測
    cmd(0x22); data(0xB1);  // 載入溫度與波形
    cmd(0x20);
    cmd(0x4E); data(0x00);                          // RAM X 計數器
    cmd(0x4F); data(EPD_H - 1); data(0x00);         // RAM Y 計數器
    wait_busy();
    set_lut(LUT_FULL);
    s_partial_mode = false;
}

static void init_partial(void) {
    reset();
    set_lut(LUT_PARTIAL);
    static const uint8_t opt[10] = {0, 0, 0, 0, 0, 0x40, 0, 0, 0, 0};
    cmd(0x37);
    write(true, opt, sizeof opt);
    cmd(0x3C); data(0x80);
    cmd(0x22); data(0xC0);
    cmd(0x20);
    wait_busy();
    s_partial_mode = true;
}

// ---------------------------------------------------------------- 對外

void epd_init(void) {
    gpio_set_level(PIN_EPD_PWR, 0);  // EPD3V3_EN 低 = 開
    vTaskDelay(pdMS_TO_TICKS(10));

    spi_bus_config_t bus = {
        .mosi_io_num = PIN_EPD_MOSI, .miso_io_num = -1, .sclk_io_num = PIN_EPD_SCK,
        .quadwp_io_num = -1, .quadhd_io_num = -1, .max_transfer_sz = EPD_FB_BYTES,
    };
    ESP_ERROR_CHECK(spi_bus_initialize(SPI2_HOST, &bus, SPI_DMA_CH_AUTO));
    spi_device_interface_config_t dev = {.clock_speed_hz = 20 * 1000 * 1000, .mode = 0, .spics_io_num = -1, .queue_size = 2};
    ESP_ERROR_CHECK(spi_bus_add_device(SPI2_HOST, &dev, &s_spi));

    gpio_config_t out = {.pin_bit_mask = (1ULL << PIN_EPD_RST) | (1ULL << PIN_EPD_DC) | (1ULL << PIN_EPD_CS),
                         .mode = GPIO_MODE_OUTPUT};
    gpio_config(&out);
    gpio_set_level(PIN_EPD_CS, 1);
    // 輕睡眠時 GPIO 預設會被隔離：RST 浮接可能讓控制器重置（局刷的底圖就沒了），CS 浮接可能收到雜訊
    gpio_sleep_sel_dis(PIN_EPD_RST);
    gpio_sleep_sel_dis(PIN_EPD_DC);
    gpio_sleep_sel_dis(PIN_EPD_CS);
    gpio_config_t in = {.pin_bit_mask = 1ULL << PIN_EPD_BUSY, .mode = GPIO_MODE_INPUT};
    gpio_config(&in);
}

void epd_show_full(const uint8_t *fb) {
    init_full();
    cmd(0x24); write(true, fb, EPD_FB_BYTES);  // 新圖
    cmd(0x26); write(true, fb, EPD_FB_BYTES);  // 局刷的底圖
    cmd(0x22); data(0xC7);
    cmd(0x20);
    wait_busy();
    init_partial();  // 之後預設局刷
}

void epd_show_partial(const uint8_t *fb) {
    if (!s_partial_mode) init_partial();
    cmd(0x24); write(true, fb, EPD_FB_BYTES);
    cmd(0x22); data(0xCF);
    cmd(0x20);
    wait_busy();
}

void epd_sleep(void) {
    cmd(0x10); data(0x01);  // Deep sleep mode 1（RAM 保留、畫面保留）
    s_partial_mode = false;
}
