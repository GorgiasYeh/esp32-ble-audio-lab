// 在 Mac 上用韌體同一份 ui_draw.c 把各畫面畫出來，輸出一張 PBM（3 × 2 格，每格 200×200 + 8 px 間隔）。
// 用法見 run.sh。
#include <stdio.h>
#include <string.h>

#include "ui_draw.h"

#define COLS 3
#define ROWS 5
#define GAP 8
#define SHEET_W (COLS * UI_W + (COLS + 1) * GAP)
#define SHEET_H (ROWS * UI_H + (ROWS + 1) * GAP)

static uint8_t sheet[SHEET_H][SHEET_W];  // 1 = 墨

static void blit(const uint8_t *fb, int col, int row) {
    int ox = GAP + col * (UI_W + GAP), oy = GAP + row * (UI_H + GAP);
    for (int y = 0; y < UI_H; y++)
        for (int x = 0; x < UI_W; x++) sheet[oy + y][ox + x] = !(fb[y * (UI_W / 8) + x / 8] & (0x80 >> (x & 7)));
}

int main(int argc, char **argv) {
    const char *out = argc > 1 ? argv[1] : "screens.pbm";
    ui_info_t info = {.firmware = "esp32-0.1.0", .name = "BLEAudio-6A75", .tz_offset_min = 480};
    uint32_t clock = 1794555000u / 60;  // 狀態列顯示 15:30（UTC+8）
    bap_ui_t s[COLS * ROWS] = {
        {.screen = BAP_SCREEN_IDLE, .connected = true, .battery = 87, .clock_minute = clock},
        {.screen = BAP_SCREEN_RECORDING, .connected = true, .battery = 86, .minutes = 12, .markers = 3, .clock_minute = clock},
        {.screen = BAP_SCREEN_RECORDING, .connected = false, .offline = true, .battery = 80, .minutes = 105, .markers = 12, .clock_minute = clock},
        {.screen = BAP_SCREEN_SYNCING, .connected = true, .battery = 79, .sync_percent = 60, .unsynced = 2, .clock_minute = clock},
        {.screen = BAP_SCREEN_INFO, .connected = false, .battery = 100, .free_minutes = 4 * 60 + 25},
        {.screen = BAP_SCREEN_OFF, .battery = 64, .unsynced = 1},
        {.screen = BAP_SCREEN_INFO, .connected = true, .battery = 90, .free_minutes = 65535, .can_play = true, .clock_minute = clock},
        {.screen = BAP_SCREEN_PLAYING, .connected = true, .battery = 90, .play_session = 3, .play_seconds = 135, .play_index = 1, .play_count = 3, .clock_minute = clock},
        {.screen = BAP_SCREEN_PLAYING, .connected = false, .battery = 90, .play_session = 12, .play_seconds = 6312, .play_paused = true, .play_index = 12, .play_count = 15, .clock_minute = clock},
        {.screen = BAP_SCREEN_PAIRING, .battery = 88, .pair_phase = BAP_PAIR_CONFIRM, .pair_code = 42917, .pair_seconds = 30, .clock_minute = clock},
        {.screen = BAP_SCREEN_PAIRING, .battery = 88, .pair_phase = BAP_PAIR_WAITING, .clock_minute = clock},
        {.screen = BAP_SCREEN_PAIRING, .connected = true, .battery = 88, .pair_phase = BAP_PAIR_FAILED, .clock_minute = clock},
        {.screen = BAP_SCREEN_IDLE, .battery = 88, .pairable = true, .clock_minute = clock},
        {.screen = BAP_SCREEN_SETTINGS, .connected = true, .battery = 88, .bonds = 2, .clock_minute = clock},
        {.screen = BAP_SCREEN_RESET, .connected = true, .battery = 88, .bonds = 2, .clock_minute = clock},
    };
    memset(sheet, 0, sizeof sheet);
    static uint8_t fb[UI_FB_BYTES];
    for (int i = 0; i < COLS * ROWS; i++) {
        ui_draw(fb, &s[i], &info);
        blit(fb, i % COLS, i / COLS);
    }
    // 格子之間塗灰色感：PBM 只有黑白，間隔留白、外框畫一圈
    FILE *f = fopen(out, "wb");
    if (!f) return 1;
    fprintf(f, "P4\n%d %d\n", SHEET_W, SHEET_H);
    for (int y = 0; y < SHEET_H; y++) {
        for (int x = 0; x < SHEET_W; x += 8) {
            uint8_t b = 0;
            for (int k = 0; k < 8 && x + k < SHEET_W; k++) {
                int cx = (x + k - GAP) % (UI_W + GAP), cy = (y - GAP) % (UI_H + GAP);
                bool border = (x + k) >= GAP - 1 && y >= GAP - 1 && (cx == UI_W || cy == UI_H || x + k == GAP - 1 || y == GAP - 1);
                if (sheet[y][x + k] || border) b |= 0x80 >> k;
            }
            fputc(b, f);
        }
    }
    fclose(f);
    return 0;
}
