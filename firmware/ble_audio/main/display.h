// 電子紙畫面 task（device-ux.md「刷新策略」）：刷新在獨立 task 進行，不阻塞 device task、按鍵與音訊。
#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "bap_device.h"

/// 開電子紙電源並啟動 task；第一張畫面一定全刷（避免停在上次的 REC）。
void display_start(const char *firmware, const char *name);
/// 交一份新的畫面模型（任何 task 可呼叫，只複製、不等刷新）。連續呼叫時只畫最後一份。
void display_update(const bap_ui_t *u);
void display_set_tz(int16_t offset_min);
/// 等最後一次 display_update 畫完（關機前用）；逾時回 false。
bool display_wait_idle(uint32_t timeout_ms);
