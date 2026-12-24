// 1.54 吋電子紙 200×200（SSD1681 類控制器）驅動。
// 移植自官方 V2/11_FactoryProgram 的 port_bsp/port_display.cpp：
// 指令順序參考官方範例，改寫成 C、不分配全域 buffer；波形表在建置時抽出，不放在這個 repo。
#pragma once

#include <stdint.h>

#define EPD_W 200
#define EPD_H 200
#define EPD_FB_BYTES (EPD_W * EPD_H / 8)  // 每列 25 bytes、MSB 在左、1 = 白

/// 開電子紙電源、初始化 SPI 與 GPIO。只呼叫一次。
void epd_init(void);
/// 全刷（約 2 s，會閃黑白）：清殘影，並把這張當成之後局刷的底圖。
void epd_show_full(const uint8_t *fb);
/// 局刷（約 0.3 s）：要先做過一次 epd_show_full。
void epd_show_partial(const uint8_t *fb);
/// 進入 deep sleep（畫面保留）；之後要 epd_show_full 才會醒來。
void epd_sleep(void);
