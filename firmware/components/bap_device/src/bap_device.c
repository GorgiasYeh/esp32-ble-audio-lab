#include "bap_device.h"

#include <dirent.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// 每段錄音在 storage_dir 下有三個檔（8.3 檔名，FAT 不開 LFN 也能用）：
//   NNNNNNNN.BAF  錄音（ble-gatt.md「.baf」）
//   NNNNNNNN.MRK  標記（u32 frame 陣列，每加一個就寫入，斷電也留得住）
//   NNNNNNNN.INF  結束時寫入的摘要（write_inf）；開機時沒有 .INF 的 .BAF 視為斷電中斷，重新掃描補上
// App 送 deleteFile 後不立刻刪，而是在 .INF 的 flags 標為已同步，保留供本機試聽，空間不夠才刪（ADR 0010）。
#define INF_MAGIC "BAI1"
#define INF_SIZE 28
#define INF_SYNCED 0x0001  // .INF offset 26 的 flags（舊檔為 0 = 未同步）
#define MAX_NOTIFY_CAP 512  // MTU 515 − 3
#define PATH_CAP 256
#define SLOT_SIZE (BAP_STREAM_HEADER_SIZE + 1 + 255)
#define OFFSET_CHUNK (1u << BAP_OFFSET_CHUNK_SHIFT)

typedef struct {
    uint32_t session, start_unix, frames, size, crc32;
    uint16_t markers;
} stored_t;

typedef struct {
    bool active;
    uint32_t session, start_unix, frames, size, crc;
    FILE *fp;
    FILE *mrk;
    uint32_t **chunks;  // chunks[seq >> SHIFT][seq & (OFFSET_CHUNK-1)] = frame 在檔案中的位置（補傳用）
    uint32_t nchunks, chunks_cap;
    uint32_t *markers;
    uint16_t nmarkers, markers_cap;
} recording_t;

typedef struct {
    bool active;
    uint32_t session;
    FILE *fp;
    uint32_t next, end, total;
    int last_percent;
} transfer_t;

typedef struct {
    bool active;
    uint32_t session;
    FILE *fp;
    uint32_t next_seq, to_seq;
} resend_t;

typedef struct {
    uint16_t len;
    uint8_t data[SLOT_SIZE];
} slot_t;

struct bap_device {
    bap_device_config_t cfg;
    bap_device_ops_t ops;
    bool powered, subscribed;
    uint8_t last_source;
    uint32_t next_session;
    stored_t *stored;  // 未同步（App 看得到的）
    int nstored;
    stored_t *kept;    // 已同步、保留供試聽（App 看不到）；依 session 遞增
    int nkept;
    struct {
        bool active, paused;
        uint32_t session, frames;
    } play;
    uint32_t last_reclaim_ms;
    bool standby, standby_valid;
    uint32_t standby_since_ms;  // 待機計時起點：進入待機、按鍵 / 觸控、連線狀態改變時重設
    recording_t rec;
    transfer_t xfer;
    resend_t rs;
    slot_t *pending;
    int pend_head, pend_count;
    bool showing_info;
    uint32_t info_until_ms;
    uint32_t last_marker_ms;
    bool has_marker_time;
    struct {
        bap_pair_phase_t phase;
        uint32_t code, until_ms;  // CONFIRM：比對期限；OK / FAILED：結果顯示到何時
        bool mode;                // 配對模式（從連線設定進入，pair_mode_ms 逾時）
        uint32_t mode_until_ms;
        int bonds;
        bool pairable, pairable_valid;
    } pair;
    bap_screen_t page;            // BAP_SCREEN_SETTINGS / BAP_SCREEN_RESET；其他值 = 沒有開
    uint32_t page_until_ms;
    bap_ui_t ui;
    bool ui_valid;
};

// ---------------------------------------------------------------- 小工具

static void logf_(bap_device_t *d, const char *fmt, ...) {
    if (!d->ops.log) return;
    char buf[160];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    d->ops.log(d->ops.ctx, buf);
}

static uint32_t now_ms(bap_device_t *d) { return d->ops.now_ms ? d->ops.now_ms(d->ops.ctx) : 0; }
static uint32_t unix_now(bap_device_t *d) { return d->ops.unix_now ? d->ops.unix_now(d->ops.ctx) : 0; }

static int max_notify(bap_device_t *d) {
    int n = d->ops.max_notify ? d->ops.max_notify(d->ops.ctx) : BAP_MIN_MTU - 3;
    if (n > MAX_NOTIFY_CAP) n = MAX_NOTIFY_CAP;
    if (n < BAP_STREAM_HEADER_SIZE + 2) n = BAP_STREAM_HEADER_SIZE + 2;
    return n;
}

/// 路徑放不下時回 false 並清空（截斷會讓 .BAF / .INF / .MRK 變成同一個檔名）。
static bool path_for(bap_device_t *d, uint32_t session, const char *ext, char *out, size_t cap) {
    int n = snprintf(out, cap, "%s/%08X.%s", d->cfg.storage_dir, (unsigned)session, ext);
    if (n < 0 || (size_t)n >= cap) {
        out[0] = 0;
        return false;
    }
    return true;
}

static uint16_t free_minutes(bap_device_t *d) {
    if (!d->ops.free_bytes) return 600;
    uint64_t m = d->ops.free_bytes(d->ops.ctx) / (d->cfg.bytes_per_minute ? d->cfg.bytes_per_minute : 1);
    return m > 65535 ? 65535 : (uint16_t)m;
}

static void power_info(bap_device_t *d, uint8_t *bat, bool *chg) {
    *bat = 100;
    *chg = false;
    if (d->ops.power_info) d->ops.power_info(d->ops.ctx, bat, chg);
}

static int find_stored(bap_device_t *d, uint32_t session) {
    for (int i = 0; i < d->nstored; i++)
        if (d->stored[i].session == session) return i;
    return -1;
}

// ---------------------------------------------------------------- Status

void bap_device_snapshot(const bap_device_t *cd, bap_status_t *s) {
    bap_device_t *d = (bap_device_t *)cd;
    memset(s, 0, sizeof *s);
    s->state = d->rec.active ? 1 : 0;
    s->session = d->rec.active ? d->rec.session : 0;
    s->frames = d->rec.active ? d->rec.frames : 0;
    s->markers = d->rec.active ? d->rec.nmarkers : 0;
    power_info(d, &s->battery, &s->charging);
    s->time_valid = unix_now(d) != 0;
    s->syncing = d->xfer.active;
    s->free_minutes = free_minutes(d);
    s->unsynced = (uint16_t)d->nstored;
    s->source = d->last_source;
}

static void send_msg(bap_device_t *d, const uint8_t *b, size_t n) {
    if (!d->subscribed || !n || !d->ops.send_status) return;
    d->ops.send_status(d->ops.ctx, b, n);
}

static void send_status(bap_device_t *d) {
    uint8_t b[32];
    bap_status_t s;
    bap_device_snapshot(d, &s);
    send_msg(d, b, bap_msg_status(b, sizeof b, &s));
}

static void respond(bap_device_t *d, uint8_t op, uint8_t req, bap_result_t r) {
    uint8_t b[8];
    send_msg(d, b, bap_msg_resp_simple(b, sizeof b, op, req, r));
}

static void respond_u32(bap_device_t *d, uint8_t op, uint8_t req, uint32_t v) {
    uint8_t b[8];
    bap_writer_t w;
    bap_writer_init(&w, b, sizeof b);
    bap_resp_begin(&w, op, req, BAP_RES_OK);
    bap_put_u32(&w, v);
    send_msg(d, b, w.len);
}

// ---------------------------------------------------------------- 畫面

static bool compute_standby(const bap_device_t *d) {
    return d->powered && !d->rec.active && !d->play.active && !d->xfer.active && !d->rs.active;
}

/// 待機狀態有變就通知韌體。每次畫面更新前檢查（狀態改變的地方都會呼叫 render）。
static void update_standby(bap_device_t *d) {
    bool s = compute_standby(d);
    if (d->standby_valid && s == d->standby) return;
    d->standby = s;
    d->standby_valid = true;
    if (s) d->standby_since_ms = now_ms(d);
    if (d->ops.standby_changed) d->ops.standby_changed(d->ops.ctx, s);
}

static void render(bap_device_t *d, bool force) {
    update_standby(d);
    bap_ui_t u;
    memset(&u, 0, sizeof u);
    bool chg;
    power_info(d, &u.battery, &chg);
    u.connected = d->subscribed;
    u.unsynced = (uint16_t)d->nstored;
    u.clock_minute = unix_now(d) / 60;
    if (!d->powered) {
        u.screen = BAP_SCREEN_OFF;
        u.led = BAP_LED_OFF;
    } else if (d->pair.phase != BAP_PAIR_NONE && !d->rec.active) {
        u.screen = BAP_SCREEN_PAIRING;
        u.pair_phase = (uint8_t)d->pair.phase;
        u.pair_code = d->pair.code;
        if (d->pair.phase == BAP_PAIR_CONFIRM) {
            int32_t left = (int32_t)(d->pair.until_ms - now_ms(d));
            u.pair_seconds = left <= 0 ? 0 : (uint8_t)((left + 9999) / 10000 * 10);
        }
        u.led = BAP_LED_OFF;
    } else if (d->rec.active) {
        u.screen = BAP_SCREEN_RECORDING;
        u.minutes = d->rec.frames * BAP_FRAME_MS / 60000;
        u.markers = d->rec.nmarkers;
        u.offline = !d->subscribed;
        u.led = d->subscribed ? BAP_LED_ON : BAP_LED_SLOW_BLINK;
    } else if (d->play.active) {
        u.screen = BAP_SCREEN_PLAYING;
        u.play_session = d->play.session;
        u.play_seconds = d->play.frames * BAP_FRAME_MS / 1000;
        u.play_paused = d->play.paused;
        u.play_count = (uint16_t)(d->nstored + d->nkept);
        uint16_t idx = 0;  // 新到舊的位置：比目前這段新（或就是它）的有幾段
        for (int i = 0; i < d->nstored; i++) idx += d->stored[i].session >= d->play.session;
        for (int i = 0; i < d->nkept; i++) idx += d->kept[i].session >= d->play.session;
        u.play_index = idx;
        u.led = BAP_LED_OFF;
    } else if (d->xfer.active) {
        u.screen = BAP_SCREEN_SYNCING;
        uint32_t pct = d->xfer.total ? d->xfer.next * 100 / d->xfer.total : 100;
        u.sync_percent = (uint8_t)((pct > 100 ? 100 : pct) / 10 * 10);
        u.led = BAP_LED_SYNC_PULSE;
    } else if (d->page == BAP_SCREEN_SETTINGS || d->page == BAP_SCREEN_RESET) {
        u.screen = d->page;
        u.led = BAP_LED_OFF;
    } else if (d->showing_info) {
        u.screen = BAP_SCREEN_INFO;
        u.free_minutes = free_minutes(d);
        u.can_play = d->nstored + d->nkept > 0;
        u.led = BAP_LED_OFF;
    } else {
        u.screen = BAP_SCREEN_IDLE;
        u.led = d->pair.pairable ? BAP_LED_PAIR_BLINK : BAP_LED_OFF;
    }
    u.pairable = d->pair.pairable;
    u.bonds = (uint8_t)(d->pair.bonds > 255 ? 255 : d->pair.bonds);
    if (d->pair.mode) {
        int32_t left = (int32_t)(d->pair.mode_until_ms - now_ms(d));
        u.pair_mode_minutes = left <= 0 ? 0 : (uint8_t)((left + 59999) / 60000);
    }
    if (!force && d->ui_valid && memcmp(&u, &d->ui, sizeof u) == 0) return;
    d->ui = u;
    d->ui_valid = true;
    if (d->ops.ui_changed) d->ops.ui_changed(d->ops.ctx, &d->ui);
}

// ---------------------------------------------------------------- 儲存

static bool write_inf(bap_device_t *d, const stored_t *s, uint16_t flags) {
    char p[PATH_CAP];
    path_for(d, s->session, "INF", p, sizeof p);
    uint8_t b[INF_SIZE];
    bap_writer_t w;
    bap_writer_init(&w, b, sizeof b);
    bap_put_bytes(&w, INF_MAGIC, 4);
    bap_put_u32(&w, s->session);
    bap_put_u32(&w, s->start_unix);
    bap_put_u32(&w, s->frames);
    bap_put_u32(&w, s->size);
    bap_put_u32(&w, s->crc32);
    bap_put_u16(&w, s->markers);
    bap_put_u16(&w, flags);
    FILE *f = fopen(p, "wb");
    if (!f) return false;
    bool ok = fwrite(b, 1, sizeof b, f) == sizeof b;
    ok = (fclose(f) == 0) && ok;
    return ok;
}

static bool read_inf(bap_device_t *d, uint32_t session, stored_t *s, uint16_t *flags) {
    char p[PATH_CAP];
    path_for(d, session, "INF", p, sizeof p);
    FILE *f = fopen(p, "rb");
    if (!f) return false;
    uint8_t b[INF_SIZE];
    bool ok = fread(b, 1, sizeof b, f) == sizeof b && memcmp(b, INF_MAGIC, 4) == 0;
    fclose(f);
    if (!ok) return false;
    s->session = bap_get_u32(b + 4);
    s->start_unix = bap_get_u32(b + 8);
    s->frames = bap_get_u32(b + 12);
    s->size = bap_get_u32(b + 16);
    s->crc32 = bap_get_u32(b + 20);
    s->markers = bap_get_u16(b + 24);
    *flags = bap_get_u16(b + 26);
    return s->session == session;
}

static uint32_t file_size(const char *p) {
    struct stat st;
    return stat(p, &st) == 0 ? (uint32_t)st.st_size : 0;
}

/// 斷電恢復：從頭掃 .BAF，只算完整的 frame；最後半個 frame 不算進 size（讀檔只送到 size 為止）。
static bool recover(bap_device_t *d, uint32_t session, stored_t *s) {
    char p[PATH_CAP];
    path_for(d, session, "BAF", p, sizeof p);
    FILE *f = fopen(p, "rb");
    if (!f) return false;
    uint8_t buf[256];
    bap_baf_header_t h;
    if (fread(buf, 1, BAP_BAF_HEADER_SIZE, f) != BAP_BAF_HEADER_SIZE || !bap_baf_header_decode(buf, &h)) {
        fclose(f);
        return false;
    }
    uint32_t crc = bap_crc32_update(0, buf, BAP_BAF_HEADER_SIZE), size = BAP_BAF_HEADER_SIZE, frames = 0;
    int len;
    while ((len = fgetc(f)) != EOF) {
        if (fread(buf + 1, 1, (size_t)len, f) != (size_t)len) break;
        buf[0] = (uint8_t)len;
        crc = bap_crc32_update(crc, buf, (size_t)len + 1);
        size += (uint32_t)len + 1;
        frames++;
    }
    fclose(f);
    path_for(d, session, "MRK", p, sizeof p);
    s->session = session;
    s->start_unix = h.start_unix;
    s->frames = frames;
    s->size = size;
    s->crc32 = crc;
    s->markers = (uint16_t)(file_size(p) / 4);
    logf_(d, "恢復 session=%u：%u frames（上次沒有正常結束）", (unsigned)session, (unsigned)frames);
    return write_inf(d, s, 0);
}

static int cmp_stored(const void *a, const void *b) {
    uint32_t x = ((const stored_t *)a)->session, y = ((const stored_t *)b)->session;
    return x < y ? -1 : x > y;
}

static bool remove_files(bap_device_t *d, uint32_t session);

static void scan_storage(bap_device_t *d) {
    d->nstored = 0;
    d->nkept = 0;
    DIR *dir = opendir(d->cfg.storage_dir);
    if (!dir) {
        logf_(d, "打不開 %s", d->cfg.storage_dir);
        return;
    }
    struct dirent *e;
    while ((e = readdir(dir)) != NULL && d->nstored < d->cfg.max_files) {
        unsigned session;
        char ext[8];
        if (sscanf(e->d_name, "%8X.%3s", &session, ext) != 2 || strlen(e->d_name) != 12) continue;
        if (strcmp(ext, "BAF") != 0 && strcmp(ext, "baf") != 0) continue;
        stored_t s;
        uint16_t flags = 0;
        if (!read_inf(d, session, &s, &flags) && !recover(d, session, &s)) continue;
        if (flags & INF_SYNCED) {
            if (d->nkept < d->cfg.max_files) d->kept[d->nkept++] = s;
            else remove_files(d, session);  // 已同步、App 已有，保留數超過就直接釋放
        } else {
            d->stored[d->nstored++] = s;
        }
        if (session >= d->next_session) d->next_session = session + 1;
    }
    closedir(dir);
    qsort(d->stored, (size_t)d->nstored, sizeof(stored_t), cmp_stored);
    qsort(d->kept, (size_t)d->nkept, sizeof(stored_t), cmp_stored);
}

// ---------------------------------------------------------------- 已同步段的保留與回收（ADR 0010）

static bool remove_files(bap_device_t *d, uint32_t session) {
    char p[PATH_CAP];
    const char *exts[] = {"BAF", "MRK", "INF"};
    bool ok = true;
    for (int k = 0; k < 3; k++) {
        path_for(d, session, exts[k], p, sizeof p);
        if (remove(p) != 0 && k == 0) ok = false;
    }
    return ok;
}

static void drop_kept(bap_device_t *d, int i, const char *why) {
    uint32_t session = d->kept[i].session;
    remove_files(d, session);
    memmove(&d->kept[i], &d->kept[i + 1], (size_t)(d->nkept - i - 1) * sizeof(stored_t));
    d->nkept--;
    logf_(d, "釋放已同步 session=%u（%s）", (unsigned)session, why);
}

/// 最舊、而且不是正在播放的已同步段；沒有回 -1。
static int oldest_droppable(bap_device_t *d) {
    for (int i = 0; i < d->nkept; i++)
        if (!(d->play.active && d->kept[i].session == d->play.session)) return i;
    return -1;
}

/// 剩餘空間不夠時，從最舊的已同步段開始刪。
static void reclaim(bap_device_t *d) {
    d->last_reclaim_ms = now_ms(d);
    if (!d->ops.free_bytes || !d->cfg.min_free_bytes) return;
    int i;
    while (d->ops.free_bytes(d->ops.ctx) < d->cfg.min_free_bytes && (i = oldest_droppable(d)) >= 0)
        drop_kept(d, i, "空間不足");
}

/// 加進 kept（保持 session 遞增）；滿了先刪最舊的。
static void add_kept(bap_device_t *d, const stored_t *s) {
    if (d->nkept == d->cfg.max_files) {
        int i = oldest_droppable(d);
        if (i < 0) return;
        drop_kept(d, i, "保留段數已滿");
    }
    int at = d->nkept;
    while (at > 0 && d->kept[at - 1].session > s->session) at--;
    memmove(&d->kept[at + 1], &d->kept[at], (size_t)(d->nkept - at) * sizeof(stored_t));
    d->kept[at] = *s;
    d->nkept++;
}

static bool read_markers(bap_device_t *d, uint32_t session, uint32_t **out, uint16_t *n) {
    char p[PATH_CAP];
    path_for(d, session, "MRK", p, sizeof p);
    *n = (uint16_t)(file_size(p) / 4);
    *out = NULL;
    if (*n == 0) return true;
    FILE *f = fopen(p, "rb");
    if (!f) return false;
    *out = malloc(*n * 4u);
    uint8_t b[4];
    for (uint16_t i = 0; *out && i < *n; i++) {
        if (fread(b, 1, 4, f) != 4) { *n = i; break; }
        (*out)[i] = bap_get_u32(b);
    }
    fclose(f);
    return *out != NULL;
}

// ---------------------------------------------------------------- 即時串流與背壓

static bool emit_audio(bap_device_t *d, const uint8_t *b, size_t n) {
    return d->ops.send_audio && d->ops.send_audio(d->ops.ctx, b, n);
}

static void flush_pending(bap_device_t *d) {
    while (d->pend_count > 0) {
        slot_t *s = &d->pending[d->pend_head];
        if (!emit_audio(d, s->data, s->len)) return;
        d->pend_head = (d->pend_head + 1) % d->cfg.pending_limit;
        d->pend_count--;
    }
}

static void enqueue(bap_device_t *d, const uint8_t *b, size_t n) {
    if (n > SLOT_SIZE) return;
    if (d->pend_count == d->cfg.pending_limit) {  // 滿了丟最舊的（App 之後用 resend 補）
        d->pend_head = (d->pend_head + 1) % d->cfg.pending_limit;
        d->pend_count--;
    }
    slot_t *s = &d->pending[(d->pend_head + d->pend_count) % d->cfg.pending_limit];
    memcpy(s->data, b, n);
    s->len = (uint16_t)n;
    d->pend_count++;
    flush_pending(d);
}

static void clear_pending(bap_device_t *d) { d->pend_head = d->pend_count = 0; }

// ---------------------------------------------------------------- 補傳與傳檔

static void cancel_resend(bap_device_t *d, const char *why) {
    if (!d->rs.active) return;
    if (d->rs.fp) fclose(d->rs.fp);
    memset(&d->rs, 0, sizeof d->rs);
    logf_(d, "補傳中斷（%s）", why);
}

static void stop_transfer(bap_device_t *d) {
    if (d->xfer.fp) fclose(d->xfer.fp);
    memset(&d->xfer, 0, sizeof d->xfer);
}

static void cancel_transfer(bap_device_t *d, const char *why) {
    if (!d->xfer.active) return;
    logf_(d, "傳檔中斷 session=%u 於 %u（%s）", (unsigned)d->xfer.session, (unsigned)d->xfer.next, why);
    stop_transfer(d);
    render(d, false);
}

static void finish_transfer(bap_device_t *d) {
    logf_(d, "傳檔完成 session=%u", (unsigned)d->xfer.session);
    stop_transfer(d);
    send_status(d);  // syncing = 0：App 還沒收滿就知道要重讀
    render(d, false);
}

static void pump_resend(bap_device_t *d, int *budget) {
    if (!d->rs.active) return;
    int limit = max_notify(d);
    uint8_t pkt[MAX_NOTIFY_CAP], frame[256];
    while (*budget > 0 && d->rs.next_seq <= d->rs.to_seq) {
        long pos = ftell(d->rs.fp);
        bap_writer_t w;
        bap_writer_init(&w, pkt, (size_t)limit);
        bap_stream_begin(&w, d->rs.session, d->rs.next_seq, BAP_STREAM_FLAG_RESEND);
        uint32_t seq = d->rs.next_seq;
        while (seq <= d->rs.to_seq) {
            long here = ftell(d->rs.fp);
            int len = fgetc(d->rs.fp);
            if (len == EOF || fread(frame, 1, (size_t)len, d->rs.fp) != (size_t)len) {
                cancel_resend(d, "讀檔失敗");
                return;
            }
            if (!bap_stream_add_frame(&w, frame, (size_t)len)) {
                fseek(d->rs.fp, here, SEEK_SET);  // 放不下，留給下一包
                break;
            }
            seq++;
        }
        if (!emit_audio(d, pkt, w.len)) {
            fseek(d->rs.fp, pos, SEEK_SET);
            *budget = 0;
            return;
        }
        d->rs.next_seq = seq;
        (*budget)--;
    }
    if (d->rs.next_seq > d->rs.to_seq) {
        logf_(d, "補傳完成 session=%u 到 seq %u", (unsigned)d->rs.session, (unsigned)d->rs.to_seq);
        fclose(d->rs.fp);
        memset(&d->rs, 0, sizeof d->rs);
    }
}

static void pump_file(bap_device_t *d, int budget) {
    if (!d->xfer.active || budget <= 0) return;
    uint8_t pkt[MAX_NOTIFY_CAP];
    size_t chunk = (size_t)max_notify(d) - BAP_FILE_CHUNK_HEADER_SIZE;
    for (int i = 0; i < budget && d->xfer.next < d->xfer.end; i++) {
        size_t n = d->xfer.end - d->xfer.next;
        if (n > chunk) n = chunk;
        bap_writer_t w;
        bap_writer_init(&w, pkt, sizeof pkt);
        bap_file_chunk_begin(&w, d->xfer.session, d->xfer.next);
        if (fseek(d->xfer.fp, (long)d->xfer.next, SEEK_SET) != 0 ||
            fread(pkt + w.len, 1, n, d->xfer.fp) != n) {
            cancel_transfer(d, "讀檔失敗");
            return;
        }
        if (!d->ops.send_file || !d->ops.send_file(d->ops.ctx, pkt, w.len + n)) break;
        d->xfer.next += (uint32_t)n;
    }
    int pct = d->xfer.total ? (int)((uint64_t)d->xfer.next * 100 / d->xfer.total) : 100;
    bool redraw = pct / 10 != d->xfer.last_percent / 10;
    d->xfer.last_percent = pct;
    if (d->xfer.next >= d->xfer.end) finish_transfer(d);
    else if (redraw) render(d, false);
}

/// 優先順序：即時音訊 > 補傳 > 檔案（ADR 0006）。
static void pump(bap_device_t *d) {
    flush_pending(d);
    if (d->pend_count > 0) return;
    int budget = d->cfg.bulk_per_pump;
    pump_resend(d, &budget);
    pump_file(d, budget);
}

// ---------------------------------------------------------------- 錄音

static void close_recording_files(recording_t *r) {
    if (r->fp) fclose(r->fp);
    if (r->mrk) fclose(r->mrk);
    for (uint32_t i = 0; i < r->nchunks; i++) free(r->chunks[i]);
    free(r->chunks);
    free(r->markers);
    memset(r, 0, sizeof *r);
}

static void stop_playback(bap_device_t *d, const char *why);

static bap_result_t start_recording(bap_device_t *d, bap_source_t src) {
    stop_playback(d, "開始錄音");  // 喇叭聲會被麥克風收進去，而且 I2S 共用
    reclaim(d);
    if (d->nstored >= d->cfg.max_files) return BAP_RES_NO_SPACE;
    uint32_t session = d->next_session;
    char p[PATH_CAP];
    path_for(d, session, "BAF", p, sizeof p);
    recording_t *r = &d->rec;
    memset(r, 0, sizeof *r);
    r->fp = fopen(p, "wb");  // 補傳另外開一個唯讀的 FILE（FATFS_FS_LOCK = 0 時允許同檔多開）
    path_for(d, session, "MRK", p, sizeof p);
    r->mrk = fopen(p, "wb");
    if (!r->fp || !r->mrk) {
        close_recording_files(r);
        return BAP_RES_STORAGE_ERROR;
    }
    r->session = session;
    r->start_unix = unix_now(d);
    bap_baf_header_t h;
    bap_baf_header_default(&h, session, r->start_unix);
    uint8_t hb[BAP_BAF_HEADER_SIZE];
    bap_baf_header_encode(&h, hb);
    if (fwrite(hb, 1, sizeof hb, r->fp) != sizeof hb) {
        close_recording_files(r);
        return BAP_RES_STORAGE_ERROR;
    }
    r->size = BAP_BAF_HEADER_SIZE;
    r->crc = bap_crc32_update(0, hb, sizeof hb);
    r->active = true;
    d->next_session = session + 1;
    if (d->ops.save_next_session) d->ops.save_next_session(d->ops.ctx, d->next_session);
    d->last_source = (uint8_t)src;
    d->showing_info = false;
    clear_pending(d);
    logf_(d, "開始錄音 session=%u（來源 %d）", (unsigned)session, src);
    return BAP_RES_OK;
}

/// start_recording 成功之後：事件、狀態、開始擷取。
static void announce_started(bap_device_t *d, bap_source_t src) {
    uint8_t b[16];
    send_msg(d, b, bap_msg_session_started(b, sizeof b, d->rec.session, d->rec.start_unix, src));
    send_status(d);
    render(d, false);
    if (d->ops.recording_changed) d->ops.recording_changed(d->ops.ctx, true);
}

static void stop_recording(bap_device_t *d, bap_source_t src, bap_stop_reason_t reason) {
    recording_t *r = &d->rec;
    if (!r->active) return;
    if (d->ops.recording_changed) d->ops.recording_changed(d->ops.ctx, false);
    if (d->rs.active && d->rs.session == r->session) cancel_resend(d, "錄音結束");
    // 最後一包：0 個 frame + bit2，seq = 總 frame 數（App 以 nextSeq 對帳）
    if (d->subscribed) {
        uint8_t pkt[BAP_STREAM_HEADER_SIZE];
        bap_writer_t w;
        bap_writer_init(&w, pkt, sizeof pkt);
        bap_stream_begin(&w, r->session, r->frames, BAP_STREAM_FLAG_END);
        enqueue(d, pkt, w.len);
    }
    stored_t s = {r->session, r->start_unix, r->frames, r->size, r->crc, r->nmarkers};
    bool ok = fflush(r->fp) == 0;
    close_recording_files(r);
    ok = write_inf(d, &s, 0) && ok;
    if (!ok) logf_(d, "寫入 session=%u 摘要失敗", (unsigned)s.session);
    if (d->nstored < d->cfg.max_files) d->stored[d->nstored++] = s;
    d->last_source = (uint8_t)src;
    logf_(d, "停止錄音 session=%u，%u frames，標記 %u", (unsigned)s.session, (unsigned)s.frames, s.markers);
    uint8_t b[16];
    send_msg(d, b, bap_msg_session_stopped(b, sizeof b, s.session, s.frames, reason, src));
    send_status(d);
    render(d, false);
    reclaim(d);
}

static void add_marker(bap_device_t *d, bap_source_t src) {
    recording_t *r = &d->rec;
    if (!r->active) return;
    if (r->nmarkers == r->markers_cap) {
        uint16_t cap = r->markers_cap ? (uint16_t)(r->markers_cap * 2) : 16;
        uint32_t *m = realloc(r->markers, cap * sizeof(uint32_t));
        if (!m) return;
        r->markers = m;
        r->markers_cap = cap;
    }
    uint32_t frame = r->frames;
    r->markers[r->nmarkers++] = frame;
    uint8_t b[4] = {(uint8_t)frame, (uint8_t)(frame >> 8), (uint8_t)(frame >> 16), (uint8_t)(frame >> 24)};
    fwrite(b, 1, 4, r->mrk);
    fflush(r->mrk);
    d->last_marker_ms = now_ms(d);
    d->has_marker_time = true;
    uint8_t m[16];
    send_msg(d, m, bap_msg_marker(m, sizeof m, r->session, frame, r->nmarkers, src));
    render(d, false);
}

/// 索引滿了就多配一塊。指標陣列本身很小（每塊 4 bytes），用 realloc 加倍無妨。
static bool add_offset_chunk(recording_t *r) {
    if (r->nchunks == r->chunks_cap) {
        uint32_t cap = r->chunks_cap ? r->chunks_cap * 2 : 8;
        uint32_t **c = realloc(r->chunks, cap * sizeof *c);
        if (!c) return false;
        r->chunks = c;
        r->chunks_cap = cap;
    }
    uint32_t *chunk = malloc(OFFSET_CHUNK * sizeof(uint32_t));
    if (!chunk) return false;
    r->chunks[r->nchunks++] = chunk;
    return true;
}

void bap_device_push_frame(bap_device_t *d, const uint8_t *frame, size_t len) {
    recording_t *r = &d->rec;
    if (!r->active || len == 0 || len > 255) return;
    if (r->frames == r->nchunks * OFFSET_CHUNK && !add_offset_chunk(r)) {
        bap_device_auto_stop(d, BAP_STOP_ERROR);
        return;
    }
    uint8_t l = (uint8_t)len;
    if (fwrite(&l, 1, 1, r->fp) != 1 || fwrite(frame, 1, len, r->fp) != len) {
        uint8_t b[4];
        send_msg(d, b, bap_msg_warning(b, sizeof b, BAP_WARN_STORAGE_ERROR));
        bap_device_auto_stop(d, BAP_STOP_ERROR);
        return;
    }
    uint32_t seq = r->frames;
    r->chunks[seq >> BAP_OFFSET_CHUNK_SHIFT][seq & (OFFSET_CHUNK - 1)] = r->size;
    r->crc = bap_crc32_update(r->crc, &l, 1);
    r->crc = bap_crc32_update(r->crc, frame, len);
    r->size += (uint32_t)len + 1;
    r->frames++;
    // 斷電最多損失約 1 秒：每秒把 stdio 緩衝寫出，每 10 秒 fsync（FAT 目錄項的檔案大小也會更新）
    if (r->frames % (1000 / BAP_FRAME_MS) == 0) {
        fflush(r->fp);
        if (r->frames % (10000 / BAP_FRAME_MS) == 0) fsync(fileno(r->fp));
    }
    if (d->subscribed) {
        uint8_t pkt[SLOT_SIZE];
        bap_writer_t w;
        bap_writer_init(&w, pkt, sizeof pkt);
        bap_stream_begin(&w, r->session, seq, seq == 0 ? BAP_STREAM_FLAG_START : 0);
        bap_stream_add_frame(&w, frame, len);
        enqueue(d, pkt, w.len);
    }
    // 每分鐘：狀態快照、畫面（時長以分鐘顯示）、空間檢查
    if (r->frames % (60000 / BAP_FRAME_MS) == 0) {
        uint16_t free_min = free_minutes(d);
        if (free_min == 0) {
            uint8_t b[4];
            send_msg(d, b, bap_msg_warning(b, sizeof b, BAP_WARN_STORAGE_FULL));
            bap_device_auto_stop(d, BAP_STOP_STORAGE_FULL);
            return;
        }
        if (free_min < 30 && free_min + 1 >= 30) {
            uint8_t b[4];
            send_msg(d, b, bap_msg_warning(b, sizeof b, BAP_WARN_STORAGE_NEARLY_FULL));
        }
        send_status(d);
        render(d, false);
    }
}

void bap_device_auto_stop(bap_device_t *d, bap_stop_reason_t reason) { stop_recording(d, BAP_SRC_AUTO, reason); }

// ---------------------------------------------------------------- Control

static void handle_list(bap_device_t *d, const bap_cmd_t *c) {
    uint8_t b[MAX_NOTIFY_CAP];
    int total = d->nstored + (d->rec.active ? 1 : 0);
    int n = bap_max_file_entries(max_notify(d) + 3);
    int start = c->p.list_files.start_index;
    int count = start < total ? total - start : 0;
    if (count > n) count = n;
    bap_writer_t w;
    bap_writer_init(&w, b, sizeof b);
    bap_resp_begin(&w, c->opcode, c->req_id, BAP_RES_OK);
    bap_put_u16(&w, (uint16_t)total);
    bap_put_u16(&w, (uint16_t)start);
    bap_put_u8(&w, (uint8_t)count);
    for (int i = start; i < start + count; i++) {
        bap_file_entry_t e;
        if (i < d->nstored) {
            const stored_t *s = &d->stored[i];
            e = (bap_file_entry_t){s->session, s->start_unix, s->frames, s->size, s->crc32, s->markers, false};
        } else {
            const recording_t *r = &d->rec;
            e = (bap_file_entry_t){r->session, r->start_unix, r->frames, r->size, 0, r->nmarkers, true};
        }
        bap_put_file_entry(&w, &e);
    }
    send_msg(d, b, w.len);
}

static void handle_markers(bap_device_t *d, const bap_cmd_t *c) {
    uint32_t session = c->p.get_markers.session;
    uint32_t *list = NULL;
    uint16_t total = 0;
    bool owned = false;
    if (d->rec.active && d->rec.session == session) {
        list = d->rec.markers;
        total = d->rec.nmarkers;
    } else if (find_stored(d, session) >= 0) {
        if (!read_markers(d, session, &list, &total)) return respond(d, c->opcode, c->req_id, BAP_RES_STORAGE_ERROR);
        owned = true;
    } else {
        return respond(d, c->opcode, c->req_id, BAP_RES_NOT_FOUND);
    }
    int n = bap_max_marker_frames(max_notify(d) + 3);
    int start = c->p.get_markers.start_index;
    int count = start < total ? total - start : 0;
    if (count > n) count = n;
    uint8_t b[MAX_NOTIFY_CAP];
    bap_writer_t w;
    bap_writer_init(&w, b, sizeof b);
    bap_resp_begin(&w, c->opcode, c->req_id, BAP_RES_OK);
    bap_put_u16(&w, total);
    bap_put_u16(&w, (uint16_t)start);
    bap_put_u8(&w, (uint8_t)count);
    for (int i = start; i < start + count; i++) bap_put_u32(&w, list[i]);
    if (owned) free(list);
    send_msg(d, b, w.len);
}

static void handle_read(bap_device_t *d, const bap_cmd_t *c) {
    uint32_t session = c->p.read_file.session, off = c->p.read_file.offset, len = c->p.read_file.length;
    if (d->rec.active && d->rec.session == session) return respond(d, c->opcode, c->req_id, BAP_RES_INVALID_STATE);
    int i = find_stored(d, session);
    if (i < 0) return respond(d, c->opcode, c->req_id, BAP_RES_NOT_FOUND);
    uint32_t size = d->stored[i].size;
    if (off > size) return respond(d, c->opcode, c->req_id, BAP_RES_BAD_PARAM);
    uint32_t remaining = size - off;
    uint32_t n = (len == 0 || len > remaining) ? remaining : len;
    char p[PATH_CAP];
    path_for(d, session, "BAF", p, sizeof p);
    FILE *f = fopen(p, "rb");
    if (!f) return respond(d, c->opcode, c->req_id, BAP_RES_STORAGE_ERROR);
    respond_u32(d, c->opcode, c->req_id, n);
    if (d->xfer.active) {  // 新的 readFile 取代進行中的（ADR 0006）
        logf_(d, "傳檔改從 %u 重讀 session=%u（原本在 %u）", (unsigned)off, (unsigned)session, (unsigned)d->xfer.next);
        stop_transfer(d);
    }
    d->xfer = (transfer_t){true, session, f, off, off + n, size, -1};
    logf_(d, "傳檔 session=%u bytes %u..<%u", (unsigned)session, (unsigned)off, (unsigned)(off + n));
    send_status(d);
    render(d, false);
    if (n == 0) finish_transfer(d);
    else pump(d);
}

static void handle_delete(bap_device_t *d, const bap_cmd_t *c) {
    uint32_t session = c->p.delete_file.session;
    if (d->rec.active && d->rec.session == session) return respond(d, c->opcode, c->req_id, BAP_RES_INVALID_STATE);
    int i = find_stored(d, session);
    if (i < 0) return respond(d, c->opcode, c->req_id, BAP_RES_NOT_FOUND);
    if (d->xfer.active && d->xfer.session == session) cancel_transfer(d, "刪除");
    if (d->rs.active && d->rs.session == session) cancel_resend(d, "刪除");
    // 標為已同步、保留供試聽（ADR 0010）；標不上就照舊直接刪
    stored_t s = d->stored[i];
    bool kept = write_inf(d, &s, INF_SYNCED);
    if (!kept && !remove_files(d, session)) return respond(d, c->opcode, c->req_id, BAP_RES_STORAGE_ERROR);
    memmove(&d->stored[i], &d->stored[i + 1], (size_t)(d->nstored - i - 1) * sizeof(stored_t));
    d->nstored--;
    if (kept) add_kept(d, &s);
    logf_(d, "刪除 session=%u（App 已確認；%s）", (unsigned)session, kept ? "保留供試聽" : "已刪檔");
    respond(d, c->opcode, c->req_id, BAP_RES_OK);
    send_status(d);
    render(d, false);
}

/// 找到 seq 在檔案中的位置：錄音中的段查分塊索引；已結束的段從頭掃。
static bool seek_frame(bap_device_t *d, FILE *f, uint32_t session, uint32_t seq) {
    if (d->rec.active && d->rec.session == session) {
        uint32_t pos = d->rec.chunks[seq >> BAP_OFFSET_CHUNK_SHIFT][seq & (OFFSET_CHUNK - 1)];
        return fseek(f, (long)pos, SEEK_SET) == 0;
    }
    if (fseek(f, BAP_BAF_HEADER_SIZE, SEEK_SET) != 0) return false;
    for (uint32_t i = 0; i < seq; i++) {
        int len = fgetc(f);
        if (len == EOF || fseek(f, len, SEEK_CUR) != 0) return false;
    }
    return true;
}

static void handle_resend(bap_device_t *d, const bap_cmd_t *c) {
    uint32_t session = c->p.resend.session, from = c->p.resend.from_seq, to = c->p.resend.to_seq;
    uint32_t frames;
    bool live = d->rec.active && d->rec.session == session;
    int i = find_stored(d, session);
    if (live) frames = d->rec.frames;
    else if (i >= 0) frames = d->stored[i].frames;
    else return respond(d, c->opcode, c->req_id, BAP_RES_NOT_FOUND);
    if (to >= frames) return respond(d, c->opcode, c->req_id, BAP_RES_BAD_PARAM);
    char p[PATH_CAP];
    path_for(d, session, "BAF", p, sizeof p);
    // 讀檔前把寫入的緩衝送出。fflush 不夠：ESP-IDF FATFS 的資料還在寫入端 FIL 的 sector 緩衝、目錄項的檔案大小
    // 也要 f_sync 才更新，另開的 FILE 會讀到舊大小而 EOF（E1 實機自我測試 #13；POSIX 的 host_sim 不會發生）。
    if (live) {
        fflush(d->rec.fp);
        fsync(fileno(d->rec.fp));
    }
    FILE *f = fopen(p, "rb");
    if (!f || !seek_frame(d, f, session, from)) {
        if (f) fclose(f);
        return respond(d, c->opcode, c->req_id, BAP_RES_STORAGE_ERROR);
    }
    respond(d, c->opcode, c->req_id, BAP_RES_OK);
    if (d->rs.active) cancel_resend(d, "新的補傳取代");  // App 一次只等一個範圍
    d->rs = (resend_t){true, session, f, from, to};
    pump(d);
}

void bap_device_handle_control(bap_device_t *d, const uint8_t *data, size_t len) {
    if (!d->powered) return;
    bap_cmd_t c;
    bap_result_t r = bap_cmd_decode(data, len, &c);
    if (r != BAP_RES_OK) {
        if (r == BAP_RES_UNKNOWN_OPCODE) logf_(d, "Control：未知 opcode 0x%02X", c.opcode);
        return respond(d, c.opcode, c.req_id, r);
    }
    uint8_t b[64];
    bap_writer_t w;
    switch (c.opcode) {
    case BAP_OP_GET_INFO:
        bap_writer_init(&w, b, sizeof b);
        bap_resp_begin(&w, c.opcode, c.req_id, BAP_RES_OK);
        bap_put_info_body(&w, 0, d->cfg.firmware);
        send_msg(d, b, w.len);
        break;
    case BAP_OP_START_RECORDING: {
        if (d->rec.active) return respond(d, c.opcode, c.req_id, BAP_RES_INVALID_STATE);
        if (free_minutes(d) == 0) return respond(d, c.opcode, c.req_id, BAP_RES_NO_SPACE);
        bap_result_t sr = start_recording(d, BAP_SRC_APP);
        if (sr != BAP_RES_OK) return respond(d, c.opcode, c.req_id, sr);
        respond_u32(d, c.opcode, c.req_id, d->rec.session);
        announce_started(d, BAP_SRC_APP);
        break;
    }
    case BAP_OP_STOP_RECORDING:
        if (!d->rec.active) return respond(d, c.opcode, c.req_id, BAP_RES_INVALID_STATE);
        respond_u32(d, c.opcode, c.req_id, d->rec.session);
        stop_recording(d, BAP_SRC_APP, BAP_STOP_USER);
        break;
    case BAP_OP_GET_STATUS: {
        bap_status_t s;
        bap_device_snapshot(d, &s);
        bap_writer_init(&w, b, sizeof b);
        bap_resp_begin(&w, c.opcode, c.req_id, BAP_RES_OK);
        bap_put_status_body(&w, &s);
        send_msg(d, b, w.len);
        break;
    }
    case BAP_OP_SET_TIME:
        if (d->ops.set_unix) d->ops.set_unix(d->ops.ctx, c.p.set_time.unix_time, c.p.set_time.tz_offset_min);
        respond(d, c.opcode, c.req_id, BAP_RES_OK);
        render(d, false);
        break;
    case BAP_OP_ADD_MARKER:
        if (!d->rec.active) return respond(d, c.opcode, c.req_id, BAP_RES_INVALID_STATE);
        respond(d, c.opcode, c.req_id, BAP_RES_OK);
        add_marker(d, BAP_SRC_APP);
        break;
    case BAP_OP_RESEND: handle_resend(d, &c); break;
    case BAP_OP_LIST_FILES: handle_list(d, &c); break;
    case BAP_OP_READ_FILE: handle_read(d, &c); break;
    case BAP_OP_DELETE_FILE: handle_delete(d, &c); break;
    case BAP_OP_GET_MARKERS: handle_markers(d, &c); break;
    case BAP_OP_UNPAIR:  // ADR 0012：先回應，BLE 層再刪綁定並斷線
        respond(d, c.opcode, c.req_id, BAP_RES_OK);
        logf_(d, "App 要求解除配對");
        if (d->ops.unpair_current) d->ops.unpair_current(d->ops.ctx);
        break;
    case BAP_OP_SET_FAULT: respond(d, c.opcode, c.req_id, BAP_RES_UNSUPPORTED); break;  // 只有虛擬裝置支援
    default: respond(d, c.opcode, c.req_id, BAP_RES_UNKNOWN_OPCODE); break;
    }
}

// ---------------------------------------------------------------- 傳輸層、輸入、週期

// ---------------------------------------------------------------- 本機試聽（ADR 0010）

// 播放清單 = 未同步 + 已同步保留，依 session 由新到舊（與 App 清單同順序）。
// 不另存清單：每次用 session 找相鄰的一段，回收或新錄音改變了檔案也不會指到不存在的段。

/// 比 session 舊（older = true）或新的段裡最接近的一段；沒有回 NULL。
static const stored_t *neighbor(bap_device_t *d, uint32_t session, bool older) {
    const stored_t *best = NULL;
    const stored_t *lists[2] = {d->stored, d->kept};
    int counts[2] = {d->nstored, d->nkept};
    for (int l = 0; l < 2; l++)
        for (int i = 0; i < counts[l]; i++) {
            const stored_t *s = &lists[l][i];
            if (s->frames == 0) continue;
            bool ok = older ? s->session < session : s->session > session;
            if (ok && (!best || (older ? s->session > best->session : s->session < best->session))) best = s;
        }
    return best;
}

/// 最近一段（未同步與已同步裡 session 最大、有內容的）。
static const stored_t *latest(bap_device_t *d) { return neighbor(d, 0xFFFFFFFFu, true); }

static bool start_playback(bap_device_t *d, const stored_t *s) {
    if (!s || s->frames == 0 || !d->ops.play_start || d->rec.active) return false;
    char p[PATH_CAP];
    path_for(d, s->session, "BAF", p, sizeof p);
    d->showing_info = false;
    if (!d->ops.play_start(d->ops.ctx, p, s->frames)) {  // 播放中呼叫 = 換段（韌體會先停掉舊的）
        logf_(d, "無法播放 session=%u", (unsigned)s->session);
        if (d->play.active && d->ops.play_stop) d->ops.play_stop(d->ops.ctx);  // 換段失敗：舊的也停掉
        d->play.active = false;
        d->play.paused = false;
        render(d, false);
        return false;
    }
    d->play.active = true;
    d->play.paused = false;
    d->play.session = s->session;
    d->play.frames = s->frames;
    logf_(d, "播放 session=%u（%u frames）", (unsigned)s->session, (unsigned)s->frames);
    render(d, false);
    return true;
}

static void stop_playback(bap_device_t *d, const char *why) {
    if (!d->play.active) return;
    d->play.active = false;
    d->play.paused = false;
    if (d->ops.play_stop) d->ops.play_stop(d->ops.ctx);
    logf_(d, "停止播放 session=%u（%s）", (unsigned)d->play.session, why);
    render(d, false);
}

static void toggle_pause(bap_device_t *d) {
    d->play.paused = !d->play.paused;
    if (d->ops.play_pause) d->ops.play_pause(d->ops.ctx, d->play.paused);
    logf_(d, "%s session=%u", d->play.paused ? "暫停" : "繼續", (unsigned)d->play.session);
    render(d, false);
}

/// 換段：上一段（較新）到頂就從頭重播這段；下一段（較舊）到底就不動。
static void skip(bap_device_t *d, bool older) {
    const stored_t *s = neighbor(d, d->play.session, older);
    if (!s && !older) {
        uint32_t cur = d->play.session;
        s = neighbor(d, cur + 1, true);  // 就是目前這段
        if (s && s->session != cur) s = NULL;
    }
    if (!s) return;
    logf_(d, "%s", older ? "下一段" : "上一段");
    start_playback(d, s);
}

void bap_device_play_finished(bap_device_t *d) {
    if (!d->play.active) return;
    logf_(d, "播放完畢 session=%u", (unsigned)d->play.session);
    const stored_t *next = neighbor(d, d->play.session, true);
    if (next && start_playback(d, next)) return;
    d->play.active = false;
    d->play.paused = false;
    logf_(d, "全部播完");
    render(d, false);
}

// ---------------------------------------------------------------- 配對（ADR 0012）

/// 重新計算「接受新配對」：出廠（沒有綁定）或配對模式中。有變就通知 BLE 層（廣播旗標、配對閘門）。
static void update_pairable(bap_device_t *d) {
    d->pair.bonds = d->ops.bond_count ? d->ops.bond_count(d->ops.ctx) : 0;
    bool p = d->pair.bonds == 0 || d->pair.mode;
    if (d->pair.pairable_valid && p == d->pair.pairable) return;
    d->pair.pairable = p;
    d->pair.pairable_valid = true;
    logf_(d, "配對：%s（已綁定 %d 支）", d->pair.bonds == 0 ? "出廠，等待配對" : d->pair.mode ? "配對模式" : "只接受已綁定的手機",
          d->pair.bonds);
    if (d->ops.set_pairable) d->ops.set_pairable(d->ops.ctx, p, d->pair.bonds > 0);
}

static void set_pair_mode(bap_device_t *d, bool on, const char *why) {
    if (d->pair.mode == on) return;
    d->pair.mode = on;
    d->pair.mode_until_ms = now_ms(d) + d->cfg.pair_mode_ms;
    logf_(d, "%s配對模式（%s）", on ? "進入" : "結束", why);
    update_pairable(d);
}

void bap_device_bonds_changed(bap_device_t *d) {
    update_pairable(d);
    render(d, false);
}

static void close_page(bap_device_t *d) { d->page = BAP_SCREEN_OFF; }

static void open_page(bap_device_t *d, bap_screen_t page) {
    d->page = page;
    d->page_until_ms = now_ms(d) + d->cfg.settings_page_ms;
    d->showing_info = false;
    render(d, false);
}

static void pair_reply(bap_device_t *d, bool accept) {
    if (d->ops.pairing_reply) d->ops.pairing_reply(d->ops.ctx, accept);
}

static void pair_result(bap_device_t *d, bool ok) {
    d->pair.phase = ok ? BAP_PAIR_OK : BAP_PAIR_FAILED;
    d->pair.until_ms = now_ms(d) + d->cfg.pair_result_ms;
    render(d, false);
}

void bap_device_pairing_request(bap_device_t *d, uint32_t code) {
    d->standby_since_ms = now_ms(d);
    if (!d->powered || d->rec.active || d->play.active || !d->pair.pairable) {
        logf_(d, "配對要求：%s，拒絕",
              !d->powered ? "關機中" : d->rec.active ? "錄音中" : d->play.active ? "播放中" : "不在配對模式");
        pair_reply(d, false);
        return;
    }
    if (d->pair.phase == BAP_PAIR_CONFIRM) pair_reply(d, false);  // 上一個還沒回覆（不應發生）
    d->pair.phase = BAP_PAIR_CONFIRM;
    d->pair.code = code % 1000000;
    d->pair.until_ms = now_ms(d) + d->cfg.pair_confirm_ms;
    d->showing_info = false;
    close_page(d);
    logf_(d, "配對要求：%06u", (unsigned)d->pair.code);
    render(d, false);
}

void bap_device_pairing_done(bap_device_t *d, bool ok) {
    if (d->pair.phase == BAP_PAIR_NONE) return;
    if (d->pair.phase == BAP_PAIR_CONFIRM) pair_reply(d, false);  // 對方先放棄：仍要回覆一次
    logf_(d, "配對%s", ok ? "成功" : "失敗");
    if (ok) set_pair_mode(d, false, "已加入新手機");
    update_pairable(d);  // 出廠 → 已綁定
    pair_result(d, ok);
}

/// 配對畫面上的 PWR：短按確認、長按取消；等待與結果階段不作用（避免誤開錄音）。
static bool pair_press(bap_device_t *d, bool long_press) {
    if (d->pair.phase == BAP_PAIR_NONE) return false;
    if (d->pair.phase == BAP_PAIR_CONFIRM) {
        pair_reply(d, !long_press);
        if (long_press) {
            logf_(d, "使用者取消配對");
            pair_result(d, false);
        } else {
            d->pair.phase = BAP_PAIR_WAITING;
            render(d, false);
        }
    }
    return true;
}

static void pair_poll(bap_device_t *d) {
    if (d->pair.mode && (int32_t)(now_ms(d) - d->pair.mode_until_ms) >= 0) {
        set_pair_mode(d, false, "逾時");
        render(d, false);
    }
    if ((d->page == BAP_SCREEN_SETTINGS || d->page == BAP_SCREEN_RESET) &&
        (int32_t)(now_ms(d) - d->page_until_ms) >= 0) {
        close_page(d);
        render(d, false);
    }
    if (d->pair.phase == BAP_PAIR_NONE || (int32_t)(now_ms(d) - d->pair.until_ms) < 0) return;
    if (d->pair.phase == BAP_PAIR_CONFIRM) {
        logf_(d, "配對碼逾時");
        pair_reply(d, false);
        pair_result(d, false);
    } else if (d->pair.phase != BAP_PAIR_WAITING) {  // WAITING 等 BLE 層的結果（SMP 自己會逾時）
        d->pair.phase = BAP_PAIR_NONE;
        render(d, false);
    }
}

static void power_off(bap_device_t *d) {
    d->powered = false;
    d->showing_info = false;
    logf_(d, "關機");
    render(d, true);
    if (d->ops.power_off) d->ops.power_off(d->ops.ctx);
}

void bap_device_set_subscribed(bap_device_t *d, bool subscribed) {
    bool before = d->subscribed;
    d->subscribed = subscribed;
    d->standby_since_ms = now_ms(d);  // 斷線後重新計時
    if (!subscribed) {
        clear_pending(d);
        cancel_transfer(d, "斷線");
        cancel_resend(d, "斷線");
    }
    if (!before && subscribed) send_status(d);
    if (before != subscribed) render(d, false);
}

void bap_device_transport_ready(bap_device_t *d) { pump(d); }

void bap_device_poll(bap_device_t *d) {
    pump(d);
    if (d->showing_info && (int32_t)(now_ms(d) - d->info_until_ms) >= 0) d->showing_info = false;
    pair_poll(d);
    if (now_ms(d) - d->last_reclaim_ms >= 60000) reclaim(d);
    render(d, false);  // 只有內容（含時鐘分鐘）變了才會呼叫 ui_changed
    if (d->standby && !d->subscribed && d->cfg.auto_off_ms && now_ms(d) - d->standby_since_ms >= d->cfg.auto_off_ms) {
        logf_(d, "待機 %u 秒沒有連線，自動關機", (unsigned)(d->cfg.auto_off_ms / 1000));
        power_off(d);
    }
}

void bap_device_short_press(bap_device_t *d) {
    d->standby_since_ms = now_ms(d);
    if (!d->powered) {
        d->powered = true;
        logf_(d, "開機");
        render(d, true);
        return;
    }
    if (pair_press(d, false)) return;
    if (d->page == BAP_SCREEN_RESET) {
        logf_(d, "重置：清除所有配對（錄音保留）");
        if (d->ops.clear_bonds) d->ops.clear_bonds(d->ops.ctx);
        set_pair_mode(d, false, "重置");
        close_page(d);
        update_pairable(d);
        render(d, false);
        return;
    }
    if (d->page == BAP_SCREEN_SETTINGS) return;  // 連線設定頁短按無作用（不會誤開錄音）
    if (d->play.active) {  // 退出播放器，不順便開始錄音
        stop_playback(d, "PWR 退出");
        return;
    }
    if (d->rec.active) return;  // 錄音中短按無作用（防誤觸）
    if (start_recording(d, BAP_SRC_DEVICE) == BAP_RES_OK) announce_started(d, BAP_SRC_DEVICE);
    else {
        uint8_t b[4];
        send_msg(d, b, bap_msg_warning(b, sizeof b, BAP_WARN_STORAGE_ERROR));
    }
}

void bap_device_long_press(bap_device_t *d) {
    d->standby_since_ms = now_ms(d);
    if (!d->powered) return;
    if (pair_press(d, true)) return;
    if (d->page == BAP_SCREEN_RESET) {  // 取消重置 → 回連線設定
        open_page(d, BAP_SCREEN_SETTINGS);
        return;
    }
    if (d->page == BAP_SCREEN_SETTINGS) {  // 返回
        close_page(d);
        render(d, false);
        return;
    }
    if (d->play.active) {  // 退出播放器，不關機
        stop_playback(d, "PWR 長按退出");
        return;
    }
    if (d->rec.active) {
        stop_recording(d, BAP_SRC_DEVICE, BAP_STOP_USER);
        return;
    }
    if (d->pair.mode) {  // 配對模式中長按 = 取消配對模式（出廠狀態長按照常關機）
        set_pair_mode(d, false, "使用者取消");
        render(d, false);
        return;
    }
    power_off(d);
}

void bap_device_touch(bap_device_t *d) { bap_device_touch_at(d, BAP_TOUCH_CENTER); }

void bap_device_touch_at(bap_device_t *d, bap_touch_zone_t zone) {
    bap_device_touch_point(d, zone == BAP_TOUCH_LEFT ? 33 : zone == BAP_TOUCH_RIGHT ? 166 : 100, 100);
}

#define SETTINGS_STRIP_Y 160  // 資訊頁下方 40 px：「連線設定 ›」（device-ux.md）

void bap_device_touch_point(bap_device_t *d, int x, int y) {
    bap_touch_zone_t zone = x < 67 ? BAP_TOUCH_LEFT : x >= 133 ? BAP_TOUCH_RIGHT : BAP_TOUCH_CENTER;
    if (d->powered && d->pair.phase == BAP_PAIR_NONE && !d->rec.active && !d->play.active) {
        if (d->page == BAP_SCREEN_SETTINGS) {
            d->standby_since_ms = now_ms(d);
            if (x < 100) {
                close_page(d);
                set_pair_mode(d, true, "連線設定");
                render(d, false);
            } else {
                open_page(d, BAP_SCREEN_RESET);
            }
            return;
        }
        if (d->page == BAP_SCREEN_RESET) return;  // 只用 PWR 確認 / 取消
        if (d->showing_info && y >= SETTINGS_STRIP_Y) {
            d->standby_since_ms = now_ms(d);
            open_page(d, BAP_SCREEN_SETTINGS);
            return;
        }
    }
    d->standby_since_ms = now_ms(d);
    if (!d->powered || d->pair.phase != BAP_PAIR_NONE) return;  // 配對畫面觸控無作用
    uint32_t now = now_ms(d);
    if (d->play.active) {
        if (zone == BAP_TOUCH_LEFT) skip(d, false);
        else if (zone == BAP_TOUCH_RIGHT) skip(d, true);
        else toggle_pause(d);
    } else if (d->rec.active) {
        if (d->has_marker_time && now - d->last_marker_ms < d->cfg.marker_min_interval_ms) return;
        add_marker(d, BAP_SRC_DEVICE);
    } else if (d->showing_info && latest(d)) {
        start_playback(d, latest(d));
    } else {
        d->showing_info = true;
        d->info_until_ms = now + d->cfg.info_page_ms;
        render(d, false);
    }
}

bool bap_device_rescan_storage(bap_device_t *d) {
    if (d->rec.active || d->play.active || d->xfer.active || d->rs.active) return false;
    scan_storage(d);
    logf_(d, "重新掃描儲存空間：未同步 %d 段、保留 %d 段", d->nstored, d->nkept);
    send_status(d);
    render(d, false);
    return true;
}

bool bap_device_recording(const bap_device_t *d) { return d->rec.active; }
uint32_t bap_device_current_session(const bap_device_t *d) { return d->rec.active ? d->rec.session : 0; }
int bap_device_unsynced(const bap_device_t *d) { return d->nstored; }
bool bap_device_playing(const bap_device_t *d) { return d->play.active; }
bool bap_device_standby(const bap_device_t *d) { return compute_standby(d); }
int bap_device_kept(const bap_device_t *d) { return d->nkept; }

// ---------------------------------------------------------------- 建立

void bap_device_config_default(bap_device_config_t *c) {
    memset(c, 0, sizeof *c);
    c->firmware = "esp32-0.1.0";
    c->storage_dir = "/sdcard/rec";
    c->first_session = 1;
    c->pending_limit = 250;  // 5 秒
    c->bulk_per_pump = 2;
    c->marker_min_interval_ms = 1000;
    c->info_page_ms = 10000;
    c->bytes_per_minute = 190000;  // 24 kbps Opus + 每 frame 1 byte 長度 ≈ 3.05 KB/s
    c->max_files = 200;
    c->min_free_bytes = 60ull * c->bytes_per_minute;  // 留一小時的錄音空間
    c->auto_off_ms = 10 * 60 * 1000;
    c->pair_confirm_ms = 25000;
    c->pair_result_ms = 2000;
    c->pair_mode_ms = 3 * 60 * 1000;
    c->settings_page_ms = 30000;
}

bap_device_t *bap_device_create(const bap_device_config_t *cfg, const bap_device_ops_t *ops) {
    bap_device_t *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->cfg = *cfg;
    d->ops = *ops;
    char probe[PATH_CAP];
    if (!cfg->storage_dir || !path_for(d, 0xFFFFFFFFu, "BAF", probe, sizeof probe)) {
        free(d);  // 資料夾路徑太長
        return NULL;
    }
    if (d->cfg.pending_limit < 1) d->cfg.pending_limit = 1;
    if (d->cfg.max_files < 1) d->cfg.max_files = 1;
    d->pending = calloc((size_t)d->cfg.pending_limit, sizeof(slot_t));
    d->stored = calloc((size_t)d->cfg.max_files, sizeof(stored_t));
    d->kept = calloc((size_t)d->cfg.max_files, sizeof(stored_t));
    if (!d->pending || !d->stored || !d->kept) {
        bap_device_destroy(d);
        return NULL;
    }
    d->powered = true;
    d->last_source = BAP_SRC_DEVICE;
    uint32_t saved = ops->load_next_session ? ops->load_next_session(ops->ctx) : 0;
    d->next_session = saved ? saved : cfg->first_session;
    scan_storage(d);  // 編號一定大於現有的檔案（NVS 被清掉也不會重複）
    reclaim(d);
    d->page = BAP_SCREEN_OFF;
    update_pairable(d);
    logf_(d, "裝置就緒：%d 段未同步、%d 段已同步保留，下一段 session=%u", d->nstored, d->nkept,
          (unsigned)d->next_session);
    render(d, true);
    return d;
}

void bap_device_destroy(bap_device_t *d) {
    if (!d) return;
    if (d->rec.active) stop_recording(d, BAP_SRC_DEVICE, BAP_STOP_USER);
    stop_playback(d, "結束");
    stop_transfer(d);
    if (d->rs.fp) fclose(d->rs.fp);
    free(d->pending);
    free(d->stored);
    free(d->kept);
    free(d);
}
