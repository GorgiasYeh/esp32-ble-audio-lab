// 電子紙點陣字型（資料由 scripts/make-epd-font.swift 在建置時產生到 build 目錄）。
#pragma once

#include <stdint.h>

typedef struct {
    uint32_t cp;      // Unicode code point（依此排序，二分搜尋）
    uint8_t width;    // 像素寬 = advance
    uint32_t offset;  // 在 bits 裡的起點；每列 (width + 7) / 8 bytes、MSB 在左、1 = 墨
} epd_glyph_t;

typedef struct {
    uint8_t height;
    uint16_t count;
    const epd_glyph_t *glyphs;
    const uint8_t *bits;
} epd_font_t;

extern const epd_font_t epd_font_24;
extern const epd_font_t epd_font_32;
extern const epd_font_t epd_font_48;
extern const epd_font_t epd_font_72;
