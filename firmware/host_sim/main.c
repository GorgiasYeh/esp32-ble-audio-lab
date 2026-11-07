// bap_devsim：在 Mac / Linux 上執行韌體的裝置邏輯（bap_device），用 stdin / stdout 代替 BLE。
// Swift 的 CFirmwareSelfTests 以此執行 ProtocolSelfTest，板子到貨前就驗證 C 實作符合協定 v0.2。
//
// 用法：bap_devsim <錄音資料夾> [mtu]
// 訊框（雙向）：[type u8][len u16 LE][payload]
//   輸入：'C' Control 寫入、'S' 訂閱（payload 1 byte：0/1）、'M' MTU（u16）、
//         'P' PWR 短按、'L' PWR 長按、'T' 觸控、'Q' 結束
//   輸出：'A' Audio notify、'F' File notify、'T' Status notify、'G' log（UTF-8）、'U' 畫面（screen,led,minutes）
// 音訊：錄音中每 20 ms 產生一個假的 Opus frame（長度 30–94 bytes，內容由 seq 決定，可重現）。
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "bap_device.h"

static int g_mtu = 247;
static long g_unix_offset;  // 0 = 未對時
static bool g_time_set;
static bool g_capturing;
static uint32_t g_frame_seq;
static char g_dir[512];

static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

static void write_all(const void *p, size_t n) {
    const uint8_t *b = p;
    while (n) {
        ssize_t w = write(STDOUT_FILENO, b, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            exit(0);  // 對方關閉
        }
        b += w;
        n -= (size_t)w;
    }
}

static void out(uint8_t type, const uint8_t *d, size_t n) {
    uint8_t h[3] = {type, (uint8_t)n, (uint8_t)(n >> 8)};
    write_all(h, 3);
    if (n) write_all(d, n);
}

// ---------------------------------------------------------------- ops

static bool send_audio(void *c, const uint8_t *d, size_t n) { (void)c; out('A', d, n); return true; }
static bool send_file(void *c, const uint8_t *d, size_t n) { (void)c; out('F', d, n); return true; }
static void send_status(void *c, const uint8_t *d, size_t n) { (void)c; out('T', d, n); }
static int max_notify(void *c) { (void)c; return g_mtu - 3; }
static uint32_t now_ms(void *c) { (void)c; return (uint32_t)mono_ms(); }
static uint32_t unix_now(void *c) { (void)c; return g_time_set ? (uint32_t)(time(NULL) + g_unix_offset) : 0; }
static void set_unix(void *c, uint32_t t, int16_t tz) {
    (void)c;
    (void)tz;
    g_unix_offset = (long)t - (long)time(NULL);
    g_time_set = true;
}

static void session_path(char *p, size_t cap) { snprintf(p, cap, "%s/NEXT", g_dir); }

static uint32_t load_next(void *c) {
    (void)c;
    char p[600];
    session_path(p, sizeof p);
    FILE *f = fopen(p, "r");
    unsigned v = 0;
    if (f) {
        if (fscanf(f, "%u", &v) != 1) v = 0;
        fclose(f);
    }
    return v;
}

static void save_next(void *c, uint32_t v) {
    (void)c;
    char p[600];
    session_path(p, sizeof p);
    FILE *f = fopen(p, "w");
    if (f) {
        fprintf(f, "%u\n", (unsigned)v);
        fclose(f);
    }
}

static uint64_t free_bytes(void *c) { (void)c; return 600ull * 190000; }  // 約 600 分鐘
static void power_info(void *c, uint8_t *b, bool *chg) { (void)c; *b = 87; *chg = false; }
static void recording_changed(void *c, bool on) { (void)c; g_capturing = on; g_frame_seq = 0; }
static void ui_changed(void *c, const bap_ui_t *u) {
    (void)c;
    uint8_t b[3] = {(uint8_t)u->screen, (uint8_t)u->led, (uint8_t)u->minutes};
    out('U', b, 3);
}
static void power_off(void *c) { (void)c; }
static void log_msg(void *c, const char *m) { (void)c; out('G', (const uint8_t *)m, strlen(m)); }

/// 假的 Opus frame：長度與內容都由 seq 決定（Swift 端比對即時 / 補傳 / 檔案三者相同）。
static size_t fake_frame(uint32_t seq, uint8_t *f) {
    size_t n = 30 + (seq * 7) % 65;
    for (size_t i = 0; i < n; i++) f[i] = (uint8_t)(seq * 31 + i * 17 + 1);
    return n;
}

// ---------------------------------------------------------------- 輸入

static uint8_t inbuf[4096];
static size_t inlen;

static void handle_input(bap_device_t *dev, bool *quit) {
    ssize_t r = read(STDIN_FILENO, inbuf + inlen, sizeof inbuf - inlen);
    if (r <= 0) {
        *quit = true;
        return;
    }
    inlen += (size_t)r;
    size_t pos = 0;
    while (inlen - pos >= 3) {
        uint8_t type = inbuf[pos];
        size_t n = inbuf[pos + 1] | (inbuf[pos + 2] << 8);
        if (inlen - pos < 3 + n) break;
        const uint8_t *p = inbuf + pos + 3;
        switch (type) {
        case 'C': bap_device_handle_control(dev, p, n); break;
        case 'S': bap_device_set_subscribed(dev, n > 0 && p[0]); break;
        case 'M': if (n >= 2) g_mtu = p[0] | (p[1] << 8); break;
        case 'P': bap_device_short_press(dev); break;
        case 'L': bap_device_long_press(dev); break;
        case 'T': bap_device_touch(dev); break;
        case 'Q': *quit = true; break;
        default: break;
        }
        pos += 3 + n;
    }
    memmove(inbuf, inbuf + pos, inlen - pos);
    inlen -= pos;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "用法：%s <錄音資料夾> [mtu]\n", argv[0]);
        return 2;
    }
    snprintf(g_dir, sizeof g_dir, "%s", argv[1]);
    mkdir(g_dir, 0755);
    if (argc > 2) g_mtu = atoi(argv[2]);

    bap_device_config_t cfg;
    bap_device_config_default(&cfg);
    cfg.firmware = "host-sim-0.1";
    cfg.storage_dir = g_dir;
    bap_device_ops_t ops = {
        .send_audio = send_audio, .send_file = send_file, .send_status = send_status, .max_notify = max_notify,
        .now_ms = now_ms, .unix_now = unix_now, .set_unix = set_unix, .load_next_session = load_next,
        .save_next_session = save_next, .free_bytes = free_bytes, .power_info = power_info,
        .recording_changed = recording_changed, .ui_changed = ui_changed, .power_off = power_off, .log = log_msg,
    };
    bap_device_t *dev = bap_device_create(&cfg, &ops);
    if (!dev) return 1;

    uint64_t next_poll = mono_ms(), next_frame = 0;
    bool quit = false;
    while (!quit) {
        uint64_t now = mono_ms();
        if (g_capturing && next_frame == 0) next_frame = now + BAP_FRAME_MS;
        if (!g_capturing) next_frame = 0;
        uint64_t deadline = next_poll;
        if (next_frame && next_frame < deadline) deadline = next_frame;
        long wait = deadline > now ? (long)(deadline - now) : 0;
        fd_set rf;
        FD_ZERO(&rf);
        FD_SET(STDIN_FILENO, &rf);
        struct timeval tv = {wait / 1000, (wait % 1000) * 1000};
        if (select(STDIN_FILENO + 1, &rf, NULL, NULL, &tv) > 0) handle_input(dev, &quit);
        now = mono_ms();
        // 以排程時間推進（不累積誤差），每 20 ms 一個 frame
        while (g_capturing && next_frame && now >= next_frame) {
            uint8_t f[128];
            size_t n = fake_frame(g_frame_seq++, f);
            bap_device_push_frame(dev, f, n);
            next_frame += BAP_FRAME_MS;
        }
        if (now >= next_poll) {
            bap_device_poll(dev);
            next_poll += 10;
            if (next_poll < now) next_poll = now + 10;
        }
    }
    // 'Q' 正常結束；直接被 kill 時不會走到這裡（用來模擬斷電）
    bap_device_destroy(dev);
    return 0;
}
