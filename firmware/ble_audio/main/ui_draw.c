#include "ui_draw.h"

#include <stdio.h>
#include <string.h>

#include "epd_font.h"

// 注意：scripts/make-epd-font.swift 會掃這個檔案的字串常值決定要轉哪些字。
// 畫面上出現的中文一定要以字串常值寫在這裡（不要從別處組字串）。

// ---------------------------------------------------------------- 像素

static void px(uint8_t *fb, int x, int y, bool ink) {
    if (x < 0 || y < 0 || x >= UI_W || y >= UI_H) return;
    uint8_t *b = &fb[y * (UI_W / 8) + (x >> 3)];
    uint8_t m = 0x80 >> (x & 7);
    if (ink) *b &= ~m; else *b |= m;
}

static void rect(uint8_t *fb, int x, int y, int w, int h, bool ink) {
    for (int j = y; j < y + h; j++)
        for (int i = x; i < x + w; i++) px(fb, i, j, ink);
}

static void frame(uint8_t *fb, int x, int y, int w, int h, int t) {
    rect(fb, x, y, w, t, true);
    rect(fb, x, y + h - t, w, t, true);
    rect(fb, x, y, t, h, true);
    rect(fb, x + w - t, y, t, h, true);
}

// ---------------------------------------------------------------- 文字

static uint32_t next_cp(const char **s) {
    const uint8_t *p = (const uint8_t *)*s;
    uint32_t c = *p++;
    int extra = c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : 0;
    if (extra) c &= 0x3F >> extra;
    while (extra-- && (*p & 0xC0) == 0x80) c = (c << 6) | (*p++ & 0x3F);
    *s = (const char *)p;
    return c;
}

static const epd_glyph_t *lookup(const epd_font_t *f, uint32_t cp) {
    int lo = 0, hi = f->count - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        if (f->glyphs[mid].cp == cp) return &f->glyphs[mid];
        if (f->glyphs[mid].cp < cp) lo = mid + 1; else hi = mid - 1;
    }
    return NULL;
}

static const epd_glyph_t *find(const epd_font_t *f, uint32_t cp) {
    const epd_glyph_t *g = lookup(f, cp);
    return g ? g : lookup(f, '?');  // 缺字畫 ?（字串不是常值時才會發生）
}

static int text_w(const epd_font_t *f, const char *s) {
    int w = 0;
    while (*s) {
        const epd_glyph_t *g = find(f, next_cp(&s));
        if (g) w += g->width;
    }
    return w;
}

static int text(uint8_t *fb, int x, int y, const epd_font_t *f, const char *s) {
    while (*s) {
        const epd_glyph_t *g = find(f, next_cp(&s));
        if (!g) continue;
        int rb = (g->width + 7) / 8;
        const uint8_t *bits = f->bits + g->offset;
        for (int j = 0; j < f->height; j++)
            for (int i = 0; i < g->width; i++)
                if (bits[j * rb + (i >> 3)] & (0x80 >> (i & 7))) px(fb, x + i, y + j, true);
        x += g->width;
    }
    return x;
}

static void center(uint8_t *fb, int y, const epd_font_t *f, const char *s) {
    text(fb, (UI_W - text_w(f, s)) / 2, y, f, s);
}

// 把幾行字（各自的字型與行距）在 [top, bottom) 之間垂直置中
typedef struct {
    const epd_font_t *font;
    const char *s;
    int gap_after;
} line_t;

static void center_block(uint8_t *fb, int top, int bottom, const line_t *lines, int n) {
    int h = 0;
    for (int i = 0; i < n; i++) h += lines[i].font->height + (i < n - 1 ? lines[i].gap_after : 0);
    int y = top + (bottom - top - h) / 2;
    for (int i = 0; i < n; i++) {
        center(fb, y, lines[i].font, lines[i].s);
        y += lines[i].font->height + lines[i].gap_after;
    }
}

// ---------------------------------------------------------------- 版面
// 字級：內文 24、副標 32、標題 48、大字 72。200 px 寬約放 8 個 24 px 中文字，提示要短。

#define BAR_H 32     // 狀態列（字 24 px + 上下各 4）
#define HINT_H 32    // 下方提示列

static void status_bar(uint8_t *fb, const bap_ui_t *u, const ui_info_t *info) {
    text(fb, 4, 4, &epd_font_24, info->insecure ? (u->connected ? "不安全✓" : "不安全✕") : u->connected ? "BLE ✓" : "BLE ✕");
    char clock[8] = "--:--";
    if (u->clock_minute) {
        int64_t m = ((int64_t)u->clock_minute + info->tz_offset_min) % 1440;
        if (m < 0) m += 1440;
        snprintf(clock, sizeof clock, "%02d:%02d", (int)(m / 60), (int)(m % 60));
    }
    center(fb, 4, &epd_font_24, clock);
    char bat[8];
    snprintf(bat, sizeof bat, "%u%%", u->battery);
    text(fb, UI_W - 4 - text_w(&epd_font_24, bat), 4, &epd_font_24, bat);
    rect(fb, 0, BAR_H, UI_W, 2, true);
}

static void hint(uint8_t *fb, const char *s) {
    rect(fb, 0, UI_H - HINT_H - 2, UI_W, 2, true);
    center(fb, UI_H - HINT_H + 4, &epd_font_24, s);
}

/// 白字：先畫黑底再把字「挖」成白色（只用在反白的按鈕列）
static void text_inverse(uint8_t *fb, int x, int y, const epd_font_t *f, const char *s) {
    while (*s) {
        const epd_glyph_t *g = find(f, next_cp(&s));
        if (!g) continue;
        int rb = (g->width + 7) / 8;
        const uint8_t *bits = f->bits + g->offset;
        for (int j = 0; j < f->height; j++)
            for (int i = 0; i < g->width; i++)
                if (bits[j * rb + (i >> 3)] & (0x80 >> (i & 7))) px(fb, x + i, y + j, false);
        x += g->width;
    }
}

/// 下方反白的按鈕列（資訊頁的「連線設定 ›」）：看起來可以按
static void hint_button(uint8_t *fb, const char *s) {
    rect(fb, 0, UI_H - HINT_H - 2, UI_W, HINT_H + 2, true);
    text_inverse(fb, (UI_W - text_w(&epd_font_24, s)) / 2, UI_H - HINT_H + 4, &epd_font_24, s);
}

// 大數字 + 小單位，底部對齊（「12分」：數字 72、分 32）
// 播放器按鈕：下方 70 px 分三格，圖示用實心三角形與長條（字型的符號太細）
#define BTN_H 70
#define ICON_W 20
#define ICON_H 34
/// 實心三角形：左緣在 x、垂直置中於 cy，寬 ICON_W、高 ICON_H；right = 尖端朝右。
static void tri(uint8_t *fb, int x, int cy, bool right) {
    for (int i = 0; i < ICON_W; i++) {
        int h = (right ? ICON_W - i : i + 1) * ICON_H / ICON_W;
        rect(fb, x + i, cy - h / 2, 1, h, true);
    }
}

#define NUM_H 72
static void number_with_unit(uint8_t *fb, int y, const char *num, const char *unit) {
    int w = text_w(&epd_font_72, num) + 4 + text_w(&epd_font_32, unit);
    int x = text(fb, (UI_W - w) / 2, y, &epd_font_72, num) + 4;
    // 兩種字型的 descent 約為高度的 1/5：對齊基線
    text(fb, x, y + NUM_H - 32 - (NUM_H - 32) / 5, &epd_font_32, unit);
}

void ui_draw(uint8_t *fb, const bap_ui_t *u, const ui_info_t *info) {
    memset(fb, 0xFF, UI_FB_BYTES);
    const int top = BAR_H + 2, bottom = UI_H - HINT_H - 2;  // 中間 132 px
    char a[32], b[32];

    switch (u->screen) {
    case BAP_SCREEN_IDLE: {
        status_bar(fb, u, info);
        if (u->pairable) {  // ADR 0012：出廠或配對模式
            if (u->pair_mode_minutes) snprintf(a, sizeof a, "剩 %u 分・可錄音", u->pair_mode_minutes);
            else snprintf(a, sizeof a, "在 App 新增裝置");
            line_t l[] = {{&epd_font_48, "等待配對", 6}, {&epd_font_24, info->name, 4}, {&epd_font_24, a, 0}};
            center_block(fb, top, bottom, l, 3);
            hint(fb, u->pair_mode_minutes ? "長按 PWR 取消" : "短按 PWR 錄音");
            break;
        }
        if (u->unsynced) snprintf(a, sizeof a, "%u 段未同步", u->unsynced);
        else snprintf(a, sizeof a, "短按 PWR 錄音");
        line_t l[] = {{&epd_font_72, "待機", 4}, {&epd_font_24, a, 0}};
        center_block(fb, top, bottom, l, 2);
        hint(fb, "長按 PWR 關機省電");  // 待機也耗電：提醒不用時關機
        break;
    }
    case BAP_SCREEN_RECORDING: {
        status_bar(fb, u, info);
        // ● REC 32 + 數字 72 + 一行 24（標記、離線併成一行）
        b[0] = 0;
        if (u->markers && u->offline) snprintf(b, sizeof b, "標記 %u・離線", u->markers);
        else if (u->markers) snprintf(b, sizeof b, "標記 %u", u->markers);
        else if (u->offline) snprintf(b, sizeof b, "離線・存在本機");
        int h = 32 + NUM_H + (b[0] ? 24 : 0);
        int y = top + (bottom - top - h) / 2;
        center(fb, y, &epd_font_32, "● REC");
        y += 32;
        snprintf(a, sizeof a, "%lu", (unsigned long)u->minutes);
        number_with_unit(fb, y, a, "分");
        y += NUM_H;
        if (b[0]) center(fb, y, &epd_font_24, b);
        hint(fb, "長按 PWR 停止");
        break;
    }
    case BAP_SCREEN_SYNCING: {
        status_bar(fb, u, info);
        snprintf(a, sizeof a, "%u%%・剩 %u 段", u->sync_percent, u->unsynced);
        // 標題 48 + 8 + 進度條 20 + 8 + 24
        int y = top + (bottom - top - (48 + 8 + 20 + 8 + 24)) / 2;
        center(fb, y, &epd_font_48, "同步中");
        y += 48 + 8;
        frame(fb, 12, y, 176, 20, 2);
        rect(fb, 12, y, 176 * u->sync_percent / 100, 20, true);
        y += 20 + 8;
        center(fb, y, &epd_font_24, a);
        hint(fb, "按 PWR 可錄音");
        break;
    }
    case BAP_SCREEN_INFO: {
        status_bar(fb, u, info);
        // 名稱 32 + 6 + 三行 24（行距 4）
        int y = top + (bottom - top - (32 + 6 + 24 * 3 + 4 * 2)) / 2;
        text(fb, 8, y, &epd_font_32, info->name);
        y += 32 + 6;
        snprintf(a, sizeof a, "電量 %u%%", u->battery);
        text(fb, 8, y, &epd_font_24, a);
        y += 24 + 4;
        snprintf(a, sizeof a, "可錄 %u 時 %u 分", u->free_minutes / 60, u->free_minutes % 60);
        text(fb, 8, y, &epd_font_24, a);
        y += 24 + 4;
        text(fb, 8, y, &epd_font_24, u->can_play ? "觸控上方播放" : info->firmware);
        hint_button(fb, "連線設定 ›");  // 觸控 y ≥ 160 進入（bap_device_touch_point）
        break;
    }
    case BAP_SCREEN_PLAYING: {
        status_bar(fb, u, info);
        // 上半：狀態 + 第幾段；下半：三顆大按鈕，對應觸控的左中右三區
        const int btn_top = UI_H - BTN_H;
        snprintf(b, sizeof b, "第 %u / %u 段", u->play_index, u->play_count);
        line_t l[] = {{&epd_font_32, u->play_paused ? "暫停中" : "▶ 播放中", 6}, {&epd_font_32, b, 0}};
        center_block(fb, top, btn_top - 2, l, 2);
        rect(fb, 0, btn_top - 2, UI_W, 2, true);
        for (int i = 0; i < 3; i++) {
            int x0 = i * UI_W / 3, w = (i + 1) * UI_W / 3 - x0, cx = x0 + w / 2, cy = btn_top + BTN_H / 2;
            if (i) rect(fb, x0 - 1, btn_top, 2, BTN_H, true);
            if (i == 0) {  // 上一段 ◀◀
                tri(fb, cx - ICON_W, cy, false);
                tri(fb, cx, cy, false);
            } else if (i == 2) {  // 下一段 ▶▶
                tri(fb, cx - ICON_W, cy, true);
                tri(fb, cx, cy, true);
            } else if (u->play_paused) {  // 繼續 ▶
                tri(fb, cx - ICON_W / 2, cy, true);
            } else {  // 暫停 ❚❚
                rect(fb, cx - 12, cy - ICON_H / 2, 9, ICON_H, true);
                rect(fb, cx + 3, cy - ICON_H / 2, 9, ICON_H, true);
            }
        }
        break;
    }
    case BAP_SCREEN_PAIRING: {  // ADR 0012：數字比對
        status_bar(fb, u, info);
        if (u->pair_phase == BAP_PAIR_CONFIRM) {
            // 「與手機相同？」24 + 配對碼 48（三位一組）+ 剩餘秒數 24
            snprintf(a, sizeof a, "%03u %03u", (unsigned)(u->pair_code / 1000 % 1000), (unsigned)(u->pair_code % 1000));
            snprintf(b, sizeof b, "剩 %u 秒", u->pair_seconds);
            line_t l[] = {{&epd_font_24, "與手機相同？", 8}, {&epd_font_48, a, 8}, {&epd_font_24, b, 0}};
            center_block(fb, top, bottom, l, 3);
            hint(fb, "PWR 確認・長按取消");
        } else if (u->pair_phase == BAP_PAIR_WAITING) {
            line_t l[] = {{&epd_font_48, "已確認", 8}, {&epd_font_24, "等待手機…", 0}};
            center_block(fb, top, bottom, l, 2);
        } else {
            line_t l[] = {{&epd_font_48, u->pair_phase == BAP_PAIR_OK ? "已配對" : "配對失敗", 0}};
            center_block(fb, top, bottom, l, 1);
        }
        break;
    }
    case BAP_SCREEN_SETTINGS: {  // ADR 0012：左 = 配對新手機、右 = 重置
        status_bar(fb, u, info);
        snprintf(a, sizeof a, "已配對 %u 支手機", u->bonds);
        center(fb, top + 6, &epd_font_32, "連線設定");
        center(fb, top + 6 + 32 + 4, &epd_font_24, a);
        const int bt = top + 6 + 32 + 4 + 24 + 6, bh = UI_H - HINT_H - 2 - bt;  // 兩顆按鈕
        frame(fb, 4, bt, UI_W / 2 - 6, bh - 4, 2);
        frame(fb, UI_W / 2 + 2, bt, UI_W / 2 - 6, bh - 4, 2);
        line_t l1[] = {{&epd_font_24, "配對", 2}, {&epd_font_24, "新手機", 0}};
        int y = bt + (bh - 4 - 50) / 2;
        text(fb, 4 + (UI_W / 2 - 6 - text_w(&epd_font_24, l1[0].s)) / 2, y, &epd_font_24, l1[0].s);
        text(fb, 4 + (UI_W / 2 - 6 - text_w(&epd_font_24, l1[1].s)) / 2, y + 26, &epd_font_24, l1[1].s);
        text(fb, UI_W / 2 + 2 + (UI_W / 2 - 6 - text_w(&epd_font_24, "重置")) / 2, bt + (bh - 4 - 24) / 2, &epd_font_24,
             "重置");
        hint(fb, "長按 PWR 返回");
        break;
    }
    case BAP_SCREEN_RESET: {
        status_bar(fb, u, info);
        line_t l[] = {{&epd_font_32, "清除所有配對？", 8}, {&epd_font_24, "錄音會保留", 4}, {&epd_font_24, "手機要重新配對", 0}};
        center_block(fb, top, bottom, l, 3);
        hint(fb, "PWR 確認・長按取消");
        break;
    }
    case BAP_SCREEN_OFF: {
        snprintf(a, sizeof a, "%u 段未同步", u->unsynced);
        snprintf(b, sizeof b, "電量 %u%%", u->battery);
        line_t l[3] = {{&epd_font_48, "已關機", 16}};
        int n = 1;
        if (u->unsynced) l[n++] = (line_t){&epd_font_24, a, 8};
        l[n++] = (line_t){&epd_font_24, b, 0};
        center_block(fb, 0, UI_H, l, n);
        break;
    }
    }
}
