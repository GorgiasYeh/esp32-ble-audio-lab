// 待機省電（ADR 0011）：自動降頻 + 輕睡眠。只在待機時放開，錄音 / 播放 / 傳檔時維持全速。
#pragma once

#include <stdbool.h>
#include <stdint.h>

/// 設定 esp_pm（240 / 80 MHz、允許自動輕睡眠），一開始先鎖住全速（等 bap_device 回報待機才放開）。
void power_init(void);
void power_set_standby(bool standby);
/// 上次呼叫到現在，有多少比例的時間在輕睡眠（0–100）。
uint8_t power_sleep_percent(void);
