// Waveshare ESP32-S3-Touch-ePaper-1.54 的腳位與板子功能。
// 腳位全部出自 docs/hardware/board.md（已與官方範例、電路圖交叉確認）；標「待 E1」的行為要等板子實測。
#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "driver/gpio.h"

// 電源（board.md「電源控制」「音訊電源」）
#define PIN_BAT_CONTROL GPIO_NUM_17  // 高 = 電池供電保持（開機後要立刻拉高）
#define PIN_AUDIO_PWR GPIO_NUM_42    // PA_EN，低 = 開 PAVCC（ES8311 與功放）
#define PIN_EPD_PWR GPIO_NUM_6       // EPD3V3_EN，低 = 開
#define PIN_PA_CTRL GPIO_NUM_46      // NS4150B 功放使能；只錄音不放音，保持關閉

// 電子紙 SPI（SPI2_HOST；epd.c）
#define PIN_EPD_SCK GPIO_NUM_12
#define PIN_EPD_MOSI GPIO_NUM_13
#define PIN_EPD_CS GPIO_NUM_11
#define PIN_EPD_DC GPIO_NUM_10
#define PIN_EPD_RST GPIO_NUM_9
#define PIN_EPD_BUSY GPIO_NUM_8  // 高 = 忙

// 按鍵（按下 = 低，10K 上拉）
#define PIN_PWR_KEY GPIO_NUM_18
// BOOT（GPIO0）保留給下載模式，韌體不用（ADR 0003）

// 觸控 FT6336（I2C 0x38，與 ES8311 共用 SDA 47 / SCL 48）
#define PIN_TP_INT GPIO_NUM_21  // 下降緣
#define PIN_TP_RST GPIO_NUM_7
#define TP_I2C_ADDR 0x38
// 播放器的左右分區用哪一軸、要不要反向（實測決定；開機後觸控會在 log 印座標）
#define TOUCH_ZONE_AXIS_X 1  // 1 = 用 x、0 = 用 y
#define TOUCH_ZONE_FLIP 0    // 1 = 座標大的是左邊
// 上下方向（資訊頁下方「連線設定 ›」用，ADR 0012）：待實機確認；1 = 座標大的是上面
#define TOUCH_Y_FLIP 0

// LED_G：低電位 = 亮（2026-11-15 實測：原本假設高 = 亮，結果錄音時滅、待機時亮）
#define PIN_LED GPIO_NUM_3
#define LED_ON_LEVEL 0

// SD 卡：SDMMC 1-bit（範例 04_SD_Card）
#define PIN_SD_CLK GPIO_NUM_39
#define PIN_SD_CMD GPIO_NUM_41
#define PIN_SD_D0 GPIO_NUM_40
#define SD_MOUNT "/sdcard"
#define REC_DIR SD_MOUNT "/rec"

typedef enum { KEY_SHORT, KEY_LONG } key_event_t;
typedef void (*key_cb_t)(key_event_t ev);
/// 觸控：x、y 為 0–199（讀不到座標時都是 -1）。
typedef void (*touch_cb_t)(int x, int y);

/// 開機第一件事：保持電池供電、開音訊電源、關功放與電子紙電源。
void board_power_init(void);
/// 關機：電池供電時切斷 BAT_Control；USB 供電時進 deep sleep，按 PWR 喚醒。
void board_power_off(void);
/// PWR 鍵：短按（放開時 < 1 s）、長按（按住滿 1.5 s 當下）。開機時按住的那一下不算。
void board_keys_start(key_cb_t cb);
/// 觸控中斷後從 FT6336 讀第一點座標（I2C 匯流排與 ES8311 共用，要在 audio_init 之後呼叫）。
void board_touch_start(touch_cb_t cb);
void board_led_set(bool on);
/// 掛載 SD 卡並建立 REC_DIR。
bool board_sd_mount(void);
bool board_sd_mounted(void);
/// 執行中插拔 SD 卡（ADR 0014）：沒掛載就試著掛載、已掛載就用 CMD13 確認卡還在（不在就卸載）。
/// 最多每 2 秒真的試一次。掛載狀態有變回 true（呼叫端要請 bap_device 重新掃描）。
/// 呼叫端負責確定沒有開著的錄音 / 播放檔。
bool board_sd_check(void);
uint64_t board_sd_free_bytes(void);

/// 電池電壓（mV，BAT_ADC ×2；失敗回 -1）。接 USB 沒電池時量到的是充電 IC 的輸出。
int board_battery_mv(void);
uint8_t board_battery_percent(int mv);
/// PCF85063（存 UTC）。要在 audio_init 之後（I2C 匯流排由 codec_board 建立）。時間無效回 false。
bool board_rtc_read(uint32_t *unix_utc);
void board_rtc_write(uint32_t unix_utc);
