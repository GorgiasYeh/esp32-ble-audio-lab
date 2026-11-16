// bap_proto 的 host 測試：每個向量用 C 重新產生，與 vectors.txt（Swift 產生）逐 byte 比對。
// 向量的輸入與 GoldenVectorTests.swift 相同；名稱是兩邊的約定。vectors.txt 裡每一行都必須有對應的 C 實作。
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bap_proto.h"

#define BUF 600
typedef size_t (*build_fn)(uint8_t *b);

// ---------------------------------------------------------------- 共用輸入

static const bap_status_t STATUS = {.state = 1, .time_valid = true, .session = 3, .frames = 3000, .markers = 2,
                                    .battery = 81, .free_minutes = 600, .unsynced = 2, .source = BAP_SRC_APP};
static const bap_status_t STATUS_IDLE = {.state = 0, .charging = true, .syncing = true, .battery = 100,
                                         .free_minutes = 65535, .source = BAP_SRC_DEVICE};
static const bap_file_entry_t ENTRY = {3, 0x65432100, 3000, 180016, 0xCBF43926, 2, false};
static const bap_file_entry_t ENTRY_REC = {4, 0, 51, 3076, 0, 0, true};

static size_t cmd(uint8_t *b, bap_cmd_t c) { return bap_cmd_encode(&c, b, BUF); }

static size_t resp(uint8_t *b, uint8_t op, uint8_t req, bap_result_t r) { return bap_msg_resp_simple(b, BUF, op, req, r); }

static size_t resp_u32(uint8_t *b, uint8_t op, uint8_t req, uint32_t v) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, op, req, BAP_RES_OK);
    bap_put_u32(&w, v);
    return w.len;
}

static size_t le32(uint8_t *b, uint32_t v) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_put_u32(&w, v);
    return w.len;
}

static size_t one(uint8_t *b, int v) {
    b[0] = (uint8_t)v;
    return 1;
}

/// header + 3 個 frame（第二個 len = 0）
static size_t small_baf(uint8_t *b) {
    bap_baf_header_t h;
    bap_baf_header_default(&h, 2, 0);
    bap_baf_header_encode(&h, b);
    const uint8_t f[] = {0x02, 0x11, 0x22, 0x00, 0x01, 0x33};
    memcpy(b + BAP_BAF_HEADER_SIZE, f, sizeof f);
    return BAP_BAF_HEADER_SIZE + sizeof f;
}

// ---------------------------------------------------------------- 各向量

#define V(fn) static size_t fn(uint8_t *b)
V(c_getInfo) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_GET_INFO, .req_id = 1}); }
V(c_start) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_START_RECORDING, .req_id = 7}); }
V(c_stop) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_STOP_RECORDING, .req_id = 8}); }
V(c_status) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_GET_STATUS, .req_id = 2}); }
V(c_setTime) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_SET_TIME, .req_id = 4, .p.set_time = {0x01020304, 480}}); }
V(c_setTimeNeg) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_SET_TIME, .req_id = 5, .p.set_time = {1793949940u, -300}}); }
V(c_marker) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_ADD_MARKER, .req_id = 3}); }
V(c_unpair) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_UNPAIR, .req_id = 6}); }
V(c_resend) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_RESEND, .req_id = 9, .p.resend = {5, 100, 149}}); }
V(c_list) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_LIST_FILES, .req_id = 10, .p.list_files = {2}}); }
V(c_read) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_READ_FILE, .req_id = 1, .p.read_file = {3, 0x200, 0x1000}}); }
V(c_delete) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_DELETE_FILE, .req_id = 11, .p.delete_file = {3}}); }
V(c_markers) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_GET_MARKERS, .req_id = 12, .p.get_markers = {3, 43}}); }
V(c_fault) { return cmd(b, (bap_cmd_t){.opcode = BAP_OP_SET_FAULT, .req_id = 13, .p.set_fault = {100, 10000, 25}}); }

static size_t info(uint8_t *b, uint8_t req, uint16_t cap, const char *fw) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, BAP_OP_GET_INFO, req, BAP_RES_OK);
    bap_put_info_body(&w, cap, fw);
    return w.len;
}
V(r_info) { return info(b, 0, 0, "esp32-0.1.0"); }
V(r_infoCap) { return info(b, 1, BAP_CAP_FAULT_INJECTION, "virtual-0.2"); }
V(r_start) { return resp_u32(b, BAP_OP_START_RECORDING, 7, 3); }
V(r_stop) { return resp_u32(b, BAP_OP_STOP_RECORDING, 8, 3); }
V(r_status) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, BAP_OP_GET_STATUS, 2, BAP_RES_OK);
    bap_put_status_body(&w, &STATUS_IDLE);
    return w.len;
}
V(r_setTime) { return resp(b, BAP_OP_SET_TIME, 4, BAP_RES_OK); }
V(r_unpair) { return resp(b, BAP_OP_UNPAIR, 6, BAP_RES_OK); }
V(r_markerInvalid) { return resp(b, BAP_OP_ADD_MARKER, 3, BAP_RES_INVALID_STATE); }
V(r_read) { return resp_u32(b, BAP_OP_READ_FILE, 1, 0x1000); }
V(r_readInvalid) { return resp(b, BAP_OP_READ_FILE, 8, BAP_RES_INVALID_STATE); }
V(r_readNotFound) { return resp(b, BAP_OP_READ_FILE, 9, BAP_RES_NOT_FOUND); }
V(r_list) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, BAP_OP_LIST_FILES, 10, BAP_RES_OK);
    bap_put_u16(&w, 3);
    bap_put_u16(&w, 1);
    bap_put_u8(&w, 2);
    bap_put_file_entry(&w, &ENTRY);
    bap_put_file_entry(&w, &ENTRY_REC);
    return w.len;
}
V(r_listEmpty) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, BAP_OP_LIST_FILES, 11, BAP_RES_OK);
    bap_put_u16(&w, 0);
    bap_put_u16(&w, 0);
    bap_put_u8(&w, 0);
    return w.len;
}
V(r_markers) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_resp_begin(&w, BAP_OP_GET_MARKERS, 12, BAP_RES_OK);
    bap_put_u16(&w, 2);
    bap_put_u16(&w, 0);
    bap_put_u8(&w, 2);
    bap_put_u32(&w, 51);
    bap_put_u32(&w, 3000);
    return w.len;
}
V(r_delete) { return resp(b, BAP_OP_DELETE_FILE, 11, BAP_RES_OK); }
V(r_resend) { return resp(b, BAP_OP_RESEND, 9, BAP_RES_OK); }
V(r_faultUnsupported) { return resp(b, BAP_OP_SET_FAULT, 13, BAP_RES_UNSUPPORTED); }
V(r_noSpace) { return resp(b, BAP_OP_START_RECORDING, 14, BAP_RES_NO_SPACE); }
V(r_unknown) { return resp(b, 0x7F, 5, BAP_RES_UNKNOWN_OPCODE); }
V(r_tooShort) {
    // 與裝置收到 [0x03] 時的處理相同：先解碼，再用解碼結果回錯誤
    bap_cmd_t c;
    const uint8_t in[] = {0x03};
    bap_result_t r = bap_cmd_decode(in, 1, &c);
    return resp(b, c.opcode, c.req_id, r);
}

V(m_status) { return bap_msg_status(b, BUF, &STATUS); }
V(m_statusIdle) { return bap_msg_status(b, BUF, &STATUS_IDLE); }
V(e_started) { return bap_msg_session_started(b, BUF, 3, 0x01020304, BAP_SRC_APP); }
V(e_stopped) { return bap_msg_session_stopped(b, BUF, 3, 3000, BAP_STOP_USER, BAP_SRC_DEVICE); }
V(e_stoppedFull) { return bap_msg_session_stopped(b, BUF, 9, 12, BAP_STOP_STORAGE_FULL, BAP_SRC_AUTO); }
V(e_marker) { return bap_msg_marker(b, BUF, 3, 51, 1, BAP_SRC_DEVICE); }
V(e_warning) { return bap_msg_warning(b, BUF, BAP_WARN_STORAGE_NEARLY_FULL); }

V(a_audio) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_stream_begin(&w, 3, 50, 0);
    bap_stream_add_frame(&w, (const uint8_t[]){0xAA, 0xBB}, 2);
    bap_stream_add_frame(&w, (const uint8_t[]){0xCC}, 1);
    return w.len;
}
V(a_start) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_stream_begin(&w, 1, 0, BAP_STREAM_FLAG_START);
    bap_stream_add_frame(&w, (const uint8_t[]){1, 2, 3}, 3);
    return w.len;
}
V(a_endEmpty) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_stream_begin(&w, 1, 154, BAP_STREAM_FLAG_END);
    return w.len;
}
V(a_resend) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_stream_begin(&w, 0x01020304, 0x00010000, BAP_STREAM_FLAG_RESEND);
    bap_stream_add_frame(&w, (const uint8_t[]){0x10}, 1);
    bap_stream_add_frame(&w, NULL, 0);
    bap_stream_add_frame(&w, (const uint8_t[]){0x20, 0x21}, 2);
    return w.len;
}
V(f_file) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_file_chunk_begin(&w, 3, 0x1234);
    bap_put_bytes(&w, (const uint8_t[]){1, 2, 3}, 3);
    return w.len;
}
V(f_empty) {
    bap_writer_t w;
    bap_writer_init(&w, b, BUF);
    bap_file_chunk_begin(&w, 7, 0);
    return w.len;
}
V(baf_header) {
    bap_baf_header_t h;
    bap_baf_header_default(&h, 3, 0x01020304);
    bap_baf_header_encode(&h, b);
    return BAP_BAF_HEADER_SIZE;
}
V(crc_check) { return le32(b, bap_crc32_update(0, "123456789", 9)); }
V(crc_bytes) {
    uint8_t d[256];
    for (int i = 0; i < 256; i++) d[i] = (uint8_t)i;
    // 分兩段累加，順便驗證可串接
    return le32(b, bap_crc32_update(bap_crc32_update(0, d, 100), d + 100, 156));
}
V(crc_empty) { return le32(b, bap_crc32_update(0, NULL, 0)); }
V(baf_file) { return small_baf(b); }
V(baf_crc) {
    uint8_t f[64];
    size_t n = small_baf(f);
    return le32(b, bap_crc32_update(0, f, n));
}
V(p_fe185) { return one(b, bap_max_file_entries(185)); }
V(p_mf185) { return one(b, bap_max_marker_frames(185)); }
V(p_fe247) { return one(b, bap_max_file_entries(247)); }
V(p_mf247) { return one(b, bap_max_marker_frames(247)); }
V(p_fe515) { return one(b, bap_max_file_entries(515)); }
V(p_mf515) { return one(b, bap_max_marker_frames(515)); }

static const struct {
    const char *name;
    build_fn fn;
} VECTORS[] = {
    {"cmd.getInfo", c_getInfo}, {"cmd.startRecording", c_start}, {"cmd.stopRecording", c_stop},
    {"cmd.getStatus", c_status}, {"cmd.setTime", c_setTime}, {"cmd.setTime.negativeTz", c_setTimeNeg},
    {"cmd.addMarker", c_marker}, {"cmd.unpair", c_unpair}, {"cmd.resend", c_resend}, {"cmd.listFiles", c_list}, {"cmd.readFile", c_read},
    {"cmd.deleteFile", c_delete}, {"cmd.getMarkers", c_markers}, {"cmd.setFault", c_fault},
    {"resp.getInfo", r_info}, {"resp.getInfo.capFault", r_infoCap}, {"resp.startRecording", r_start},
    {"resp.stopRecording", r_stop}, {"resp.getStatus", r_status}, {"resp.setTime", r_setTime},
    {"resp.addMarker.invalidState", r_markerInvalid}, {"resp.readFile", r_read},
    {"resp.readFile.invalidState", r_readInvalid}, {"resp.readFile.notFound", r_readNotFound},
    {"resp.listFiles", r_list}, {"resp.listFiles.empty", r_listEmpty}, {"resp.getMarkers", r_markers},
    {"resp.deleteFile", r_delete}, {"resp.resend", r_resend}, {"resp.unpair", r_unpair}, {"resp.setFault.unsupported", r_faultUnsupported},
    {"resp.startRecording.noSpace", r_noSpace}, {"resp.unknownOpcode", r_unknown}, {"resp.tooShort", r_tooShort},
    {"status", m_status}, {"status.idle", m_statusIdle}, {"event.sessionStarted", e_started},
    {"event.sessionStopped", e_stopped}, {"event.sessionStopped.storageFull", e_stoppedFull},
    {"event.marker", e_marker}, {"event.warning", e_warning}, {"audio", a_audio}, {"audio.start", a_start},
    {"audio.end.empty", a_endEmpty}, {"audio.resend", a_resend}, {"file", f_file}, {"file.empty", f_empty},
    {"baf.header", baf_header}, {"crc32.check", crc_check}, {"crc32.bytes0to255", crc_bytes},
    {"crc32.empty", crc_empty}, {"baf.file", baf_file}, {"baf.file.crc32", baf_crc},
    {"page.fileEntries.mtu185", p_fe185}, {"page.markerFrames.mtu185", p_mf185},
    {"page.fileEntries.mtu247", p_fe247}, {"page.markerFrames.mtu247", p_mf247},
    {"page.fileEntries.mtu515", p_fe515}, {"page.markerFrames.mtu515", p_mf515},
};
#define NVEC (sizeof VECTORS / sizeof VECTORS[0])

// ---------------------------------------------------------------- 比對

static size_t parse_hex(const char *s, uint8_t *out) {
    size_t n = 0;
    while (*s) {
        while (*s == ' ') s++;
        if (!*s || *s == '-') break;
        unsigned v;
        if (sscanf(s, "%2x", &v) != 1) break;
        out[n++] = (uint8_t)v;
        s += 2;
    }
    return n;
}

static void hex(const uint8_t *b, size_t n, char *out) {
    out[0] = 0;
    for (size_t i = 0; i < n; i++) sprintf(out + strlen(out), i ? " %02X" : "%02X", b[i]);
}

static const char *result_name(bap_result_t r) {
    switch (r) {
    case BAP_RES_OK: return "ok";
    case BAP_RES_UNKNOWN_OPCODE: return "unknown_opcode";
    case BAP_RES_BAD_PARAM: return "bad_param";
    default: return "?";
    }
}

/// 不靠向量檔的額外檢查：邊界行為。
static int extra_checks(void) {
    int fail = 0;
    uint8_t b[16];
    bap_writer_t w;
    // 緩衝區不足：overflow、編碼回 0
    bap_writer_init(&w, b, 3);
    bap_put_u32(&w, 1);
    if (!w.overflow || w.len != 0) { printf("FAIL writer overflow\n"); fail++; }
    bap_cmd_t c = {.opcode = BAP_OP_READ_FILE, .req_id = 1};
    if (bap_cmd_encode(&c, b, 5) != 0) { printf("FAIL encode small buffer\n"); fail++; }
    // Audio：放不下的 frame 不寫入、count 不變
    bap_writer_init(&w, b, 13);
    bap_stream_begin(&w, 1, 0, 0);
    uint8_t f[4] = {1, 2, 3, 4};
    if (bap_stream_add_frame(&w, f, 4) || w.len != 10 || b[9] != 0) { printf("FAIL add_frame overflow\n"); fail++; }
    if (!bap_stream_add_frame(&w, f, 2) || b[9] != 1) { printf("FAIL add_frame fit\n"); fail++; }
    // .baf header 解碼
    bap_baf_header_t h, h2;
    bap_baf_header_default(&h, 9, 1234);
    uint8_t hb[16];
    bap_baf_header_encode(&h, hb);
    if (!bap_baf_header_decode(hb, &h2) || h2.session != 9 || h2.start_unix != 1234 || h2.sample_rate != 16000) {
        printf("FAIL baf decode\n");
        fail++;
    }
    hb[0] = 'X';
    if (bap_baf_header_decode(hb, &h2)) { printf("FAIL baf bad magic\n"); fail++; }
    // firmware 字串超過 32 bytes 截斷
    uint8_t big[64];
    bap_writer_init(&w, big, sizeof big);
    bap_put_info_body(&w, 0, "0123456789012345678901234567890123456789");
    if (big[4] != 32 || w.len != 5 + 32) { printf("FAIL fw truncate\n"); fail++; }
    // 解碼的參數值
    const uint8_t rs[] = {0x10, 0x09, 5, 0, 0, 0, 100, 0, 0, 0, 149, 0, 0, 0};
    if (bap_cmd_decode(rs, sizeof rs, &c) != BAP_RES_OK || c.p.resend.session != 5 || c.p.resend.from_seq != 100 ||
        c.p.resend.to_seq != 149) {
        printf("FAIL decode resend values\n");
        fail++;
    }
    const uint8_t st[] = {0x04, 0x05, 0xF4, 0x80, 0xED, 0x6A, 0xD4, 0xFE};
    if (bap_cmd_decode(st, sizeof st, &c) != BAP_RES_OK || c.p.set_time.unix_time != 1793949940u ||
        c.p.set_time.tz_offset_min != -300) {
        printf("FAIL decode setTime values\n");
        fail++;
    }
    return fail;
}

int main(void) {
    FILE *fp = fopen(VECTORS_PATH, "r");
    if (!fp) {
        perror(VECTORS_PATH);
        return 1;
    }
    char line[2048];
    int checked = 0, fail = 0, decodes = 0;
    bool seen[NVEC] = {0};
    while (fgets(line, sizeof line, fp)) {
        line[strcspn(line, "\n")] = 0;
        if (!line[0] || line[0] == '#') continue;
        char *eq = strstr(line, " = ");
        if (!eq) continue;
        *eq = 0;
        const char *name = line, *value = eq + 3;
        uint8_t expect[BUF], got[BUF];
        char got_hex[BUF * 3 + 1], exp_hex[BUF * 3 + 1];

        if (strncmp(name, "decode.", 7) == 0) {
            const char *arrow = strstr(value, "-> ");
            size_t n = parse_hex(value, expect);
            bap_cmd_t c;
            bap_result_t r = bap_cmd_decode(expect, n, &c);
            char out[64];
            snprintf(out, sizeof out, "%s op=%02X req=%02X", result_name(r), c.opcode, c.req_id);
            decodes++;
            if (!arrow || strcmp(out, arrow + 3) != 0) {
                printf("FAIL %s\n  expect %s\n  got    %s\n", name, arrow ? arrow + 3 : "?", out);
                fail++;
            }
            continue;
        }
        size_t i;
        for (i = 0; i < NVEC && strcmp(VECTORS[i].name, name) != 0; i++) {}
        if (i == NVEC) {
            printf("FAIL %s：C 測試沒有這個向量（Swift 新增了，韌體要補）\n", name);
            fail++;
            continue;
        }
        seen[i] = true;
        size_t en = parse_hex(value, expect);
        size_t gn = VECTORS[i].fn(got);
        checked++;
        if (en != gn || memcmp(expect, got, en) != 0) {
            hex(expect, en, exp_hex);
            hex(got, gn, got_hex);
            printf("FAIL %s\n  expect %s\n  got    %s\n", name, exp_hex, got_hex);
            fail++;
        }
    }
    fclose(fp);
    for (size_t i = 0; i < NVEC; i++)
        if (!seen[i]) {
            printf("FAIL %s：vectors.txt 沒有這一行\n", VECTORS[i].name);
            fail++;
        }
    fail += extra_checks();
    printf("%d vectors, %d decode cases, %d failures\n", checked, decodes, fail);
    return fail ? 1 : 0;
}
