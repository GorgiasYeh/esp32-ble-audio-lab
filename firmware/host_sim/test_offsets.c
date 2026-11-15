// 錄音中 frame 位置索引（分塊，ADR 0013）的 host 測試。
//
// 直接呼叫 bap_device（不經 stdin / stdout）：錄 N 個假 frame，在錄音中與停止後對指定 seq 送 resend，
// 檢查補傳回來的 frame 與當初推入的完全相同；最後順便測 bap_device_rescan_storage。
//   test_offsets       預設分塊（65536），推 1,100,000 frames（> 1M、跨 16 塊，約 6 小時的錄音）
//   test_offsets_small -DBAP_OFFSET_CHUNK_SHIFT=4（16 個一塊），推 2,000 frames，大量換塊邊界
//
// 用法：test_offsets <暫存資料夾> <frames>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "bap_device.h"

#define MAX_FRAMES_PER_CHECK 64

static uint32_t g_now;
static uint32_t g_session;
static uint32_t g_expect_next;  // 補傳回來下一個應該是哪個 seq
static uint32_t g_got;          // 這次補傳收到幾個 frame
static int g_failures;

/// 與 host_sim/main.c 相同：長度與內容都由 seq 決定。
static size_t fake_frame(uint32_t seq, uint8_t *f) {
    size_t n = 30 + (seq * 7) % 65;
    for (size_t i = 0; i < n; i++) f[i] = (uint8_t)(seq * 31 + i * 17 + 1);
    return n;
}

static bool send_audio(void *c, const uint8_t *d, size_t n) {
    (void)c;
    if (n < BAP_STREAM_HEADER_SIZE) return true;
    uint32_t session = bap_get_u32(d), seq = bap_get_u32(d + 4);
    uint8_t flags = d[8], count = d[9];
    if (!(flags & BAP_STREAM_FLAG_RESEND) || session != g_session) return true;
    if (seq != g_expect_next) {
        fprintf(stderr, "補傳 seq %u，預期 %u\n", (unsigned)seq, (unsigned)g_expect_next);
        g_failures++;
    }
    size_t pos = BAP_STREAM_HEADER_SIZE;
    for (uint8_t i = 0; i < count; i++, seq++) {
        uint8_t want[128];
        size_t wn = fake_frame(seq, want);
        size_t len = d[pos++];
        if (len != wn || pos + len > n || memcmp(d + pos, want, len) != 0) {
            fprintf(stderr, "seq %u 內容不符（長度 %zu / 預期 %zu）\n", (unsigned)seq, len, wn);
            g_failures++;
            return true;
        }
        pos += len;
        g_got++;
    }
    g_expect_next = seq;
    return true;
}

static void send_status(void *c, const uint8_t *d, size_t n) { (void)c; (void)d; (void)n; }
static int max_notify(void *c) { (void)c; return 244; }
static uint32_t now_ms(void *c) { (void)c; return g_now; }
static uint64_t free_bytes(void *c) { (void)c; return 1ull << 40; }

static void resend(bap_device_t *dev, uint32_t from, uint32_t to, const char *when) {
    static uint8_t req;
    bap_cmd_t cmd = {.opcode = BAP_OP_RESEND, .req_id = ++req};
    cmd.p.resend.session = g_session;
    cmd.p.resend.from_seq = from;
    cmd.p.resend.to_seq = to;
    uint8_t b[32];
    size_t n = bap_cmd_encode(&cmd, b, sizeof b);
    g_expect_next = from;
    g_got = 0;
    bap_device_handle_control(dev, b, n);
    for (int i = 0; i < 1000 && g_got < to - from + 1; i++) bap_device_poll(dev);
    if (g_got != to - from + 1) {
        fprintf(stderr, "%s resend %u–%u：收到 %u 個 frame\n", when, (unsigned)from, (unsigned)to, (unsigned)g_got);
        g_failures++;
    }
}

static void check_all(bap_device_t *dev, uint32_t frames, const char *when) {
    const uint32_t chunk = 1u << BAP_OFFSET_CHUNK_SHIFT;
    uint32_t seqs[] = {0, 1, chunk - 1, chunk, chunk + 1, 2 * chunk - 1, 2 * chunk, frames / 2, frames - 2, frames - 1};
    for (size_t i = 0; i < sizeof seqs / sizeof seqs[0]; i++) {
        if (seqs[i] >= frames) continue;
        resend(dev, seqs[i], seqs[i], when);
    }
    // 跨塊的範圍
    if (chunk + 10 < frames) resend(dev, chunk - 10, chunk + 10, when);
    uint32_t last = frames - 1, first = last >= MAX_FRAMES_PER_CHECK ? last - MAX_FRAMES_PER_CHECK + 1 : 0;
    resend(dev, first, last, when);
    // 每塊的開頭與結尾
    for (uint32_t c = 1; c * chunk < frames; c++) {
        resend(dev, c * chunk - 1, c * chunk, when);
        if (frames > 100000 && c > 4) c += 3;  // 大測試抽樣就好（停止後的段要從頭掃）
    }
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "用法：%s <暫存資料夾> <frames>\n", argv[0]);
        return 2;
    }
    mkdir(argv[1], 0755);
    uint32_t frames = (uint32_t)strtoul(argv[2], NULL, 10);

    bap_device_config_t cfg;
    bap_device_config_default(&cfg);
    cfg.firmware = "test-offsets";
    cfg.storage_dir = argv[1];
    bap_device_ops_t ops = {
        .send_audio = send_audio, .send_status = send_status, .max_notify = max_notify,
        .now_ms = now_ms, .free_bytes = free_bytes,
    };
    bap_device_t *dev = bap_device_create(&cfg, &ops);
    if (!dev) return 1;
    bap_device_short_press(dev);  // 開始錄音（建立時已開機）
    if (!bap_device_recording(dev)) {
        fprintf(stderr, "無法開始錄音\n");
        return 1;
    }
    g_session = bap_device_current_session(dev);
    for (uint32_t seq = 0; seq < frames; seq++) {
        uint8_t f[128];
        size_t n = fake_frame(seq, f);
        bap_device_push_frame(dev, f, n);
        g_now += BAP_FRAME_MS;
        if (!bap_device_recording(dev)) {
            fprintf(stderr, "第 %u 個 frame 時錄音自動停止\n", (unsigned)seq);
            return 1;
        }
    }
    check_all(dev, frames, "錄音中");
    bap_device_auto_stop(dev, BAP_STOP_ERROR);  // 錄音中短按無作用、長按會關機，直接停止
    if (bap_device_recording(dev)) {
        fprintf(stderr, "無法停止錄音\n");
        return 1;
    }
    check_all(dev, frames, "停止後");
    // 執行中插拔卡後的重新掃描（ADR 0013）：掃兩次也不會重複計段，掃完仍補傳得到
    int unsynced = bap_device_unsynced(dev), kept = bap_device_kept(dev);
    for (int i = 0; i < 2; i++) {
        if (!bap_device_rescan_storage(dev) || bap_device_unsynced(dev) != unsynced || bap_device_kept(dev) != kept) {
            fprintf(stderr, "重新掃描後：未同步 %d（預期 %d）、保留 %d（預期 %d）\n", bap_device_unsynced(dev),
                    unsynced, bap_device_kept(dev), kept);
            g_failures++;
        }
    }
    resend(dev, frames - 1, frames - 1, "重新掃描後");
    bap_device_destroy(dev);
    printf("frame 位置索引（每塊 %u）：%u frames，%s\n", 1u << BAP_OFFSET_CHUNK_SHIFT, (unsigned)frames,
           g_failures ? "失敗" : "通過");
    return g_failures ? 1 : 0;
}
