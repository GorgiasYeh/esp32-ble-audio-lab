// 把 bap_ui_t 畫成 200×200 的 1-bit 畫面（docs/research/device-ux.md「畫面」；版面同 iOS 的虛擬電子紙 EPaperView）。
// 純 C、不碰硬體：韌體與 Mac 上的預覽（firmware/ble_audio/preview）共用。
#pragma once

#include <stdint.h>

#include "bap_device.h"

#define UI_W 200
#define UI_H 200
#define UI_FB_BYTES (UI_W * UI_H / 8)  // 與 epd.h 相同：每列 25 bytes、MSB 在左、1 = 白

typedef struct {
    const char *firmware;
    const char *name;
    int16_t tz_offset_min;  // 狀態列時鐘用（setTime 帶來）
    bool insecure;          // 建置時關掉 BLE 加密（menuconfig BAP_BLE_SECURITY，ADR 0012）：狀態列提示「不安全」
} ui_info_t;

void ui_draw(uint8_t *fb, const bap_ui_t *u, const ui_info_t *info);
