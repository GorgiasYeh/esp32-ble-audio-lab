#include "bap_proto.h"

#include <string.h>

// ---------------------------------------------------------------- 位元組讀寫

void bap_writer_init(bap_writer_t *w, uint8_t *buf, size_t cap) {
    w->buf = buf;
    w->cap = cap;
    w->len = 0;
    w->overflow = false;
}

void bap_put_bytes(bap_writer_t *w, const void *p, size_t n) {
    if (w->overflow) return;
    if (w->len + n > w->cap) {
        w->overflow = true;
        return;
    }
    if (n) memcpy(w->buf + w->len, p, n);
    w->len += n;
}

void bap_put_u8(bap_writer_t *w, uint8_t v) { bap_put_bytes(w, &v, 1); }

void bap_put_u16(bap_writer_t *w, uint16_t v) {
    uint8_t b[2] = {(uint8_t)v, (uint8_t)(v >> 8)};
    bap_put_bytes(w, b, 2);
}

void bap_put_i16(bap_writer_t *w, int16_t v) { bap_put_u16(w, (uint16_t)v); }

void bap_put_u32(bap_writer_t *w, uint32_t v) {
    uint8_t b[4] = {(uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24)};
    bap_put_bytes(w, b, 4);
}

uint16_t bap_get_u16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }

uint32_t bap_get_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static size_t finish(const bap_writer_t *w) { return w->overflow ? 0 : w->len; }

// ---------------------------------------------------------------- Control

/// 依 opcode 需要的最少參數長度；未知 opcode 回 -1。
static int params_len(uint8_t op) {
    switch (op) {
    case BAP_OP_GET_INFO:
    case BAP_OP_START_RECORDING:
    case BAP_OP_STOP_RECORDING:
    case BAP_OP_GET_STATUS:
    case BAP_OP_ADD_MARKER:
    case BAP_OP_UNPAIR: return 0;
    case BAP_OP_SET_TIME: return 6;
    case BAP_OP_RESEND: return 12;
    case BAP_OP_LIST_FILES: return 2;
    case BAP_OP_READ_FILE: return 12;
    case BAP_OP_DELETE_FILE: return 4;
    case BAP_OP_GET_MARKERS: return 6;
    case BAP_OP_SET_FAULT: return 7;
    default: return -1;
    }
}

bap_result_t bap_cmd_decode(const uint8_t *data, size_t len, bap_cmd_t *cmd) {
    memset(cmd, 0, sizeof(*cmd));
    if (len < 2) {
        cmd->opcode = len ? data[0] : 0;
        cmd->req_id = 0;
        return BAP_RES_BAD_PARAM;
    }
    cmd->opcode = data[0];
    cmd->req_id = data[1];
    int need = params_len(data[0]);
    if (need < 0) return BAP_RES_UNKNOWN_OPCODE;
    if (len - 2 < (size_t)need) return BAP_RES_BAD_PARAM;  // 多出來的 bytes 忽略（與 Swift 相同）
    const uint8_t *p = data + 2;
    switch (data[0]) {
    case BAP_OP_SET_TIME:
        cmd->p.set_time.unix_time = bap_get_u32(p);
        cmd->p.set_time.tz_offset_min = (int16_t)bap_get_u16(p + 4);
        break;
    case BAP_OP_RESEND:
        cmd->p.resend.session = bap_get_u32(p);
        cmd->p.resend.from_seq = bap_get_u32(p + 4);
        cmd->p.resend.to_seq = bap_get_u32(p + 8);
        if (cmd->p.resend.from_seq > cmd->p.resend.to_seq) return BAP_RES_BAD_PARAM;
        break;
    case BAP_OP_LIST_FILES: cmd->p.list_files.start_index = bap_get_u16(p); break;
    case BAP_OP_READ_FILE:
        cmd->p.read_file.session = bap_get_u32(p);
        cmd->p.read_file.offset = bap_get_u32(p + 4);
        cmd->p.read_file.length = bap_get_u32(p + 8);
        break;
    case BAP_OP_DELETE_FILE: cmd->p.delete_file.session = bap_get_u32(p); break;
    case BAP_OP_GET_MARKERS:
        cmd->p.get_markers.session = bap_get_u32(p);
        cmd->p.get_markers.start_index = bap_get_u16(p + 4);
        break;
    case BAP_OP_SET_FAULT:
        cmd->p.set_fault.drop_permille = bap_get_u16(p);
        cmd->p.set_fault.disconnect_after_ms = bap_get_u32(p + 2);
        cmd->p.set_fault.throttle_percent = p[6];
        if (cmd->p.set_fault.drop_permille > 1000 || cmd->p.set_fault.throttle_percent > 100) return BAP_RES_BAD_PARAM;
        break;
    default: break;
    }
    return BAP_RES_OK;
}

size_t bap_cmd_encode(const bap_cmd_t *c, uint8_t *buf, size_t cap) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, c->opcode);
    bap_put_u8(&w, c->req_id);
    switch (c->opcode) {
    case BAP_OP_SET_TIME:
        bap_put_u32(&w, c->p.set_time.unix_time);
        bap_put_i16(&w, c->p.set_time.tz_offset_min);
        break;
    case BAP_OP_RESEND:
        bap_put_u32(&w, c->p.resend.session);
        bap_put_u32(&w, c->p.resend.from_seq);
        bap_put_u32(&w, c->p.resend.to_seq);
        break;
    case BAP_OP_LIST_FILES: bap_put_u16(&w, c->p.list_files.start_index); break;
    case BAP_OP_READ_FILE:
        bap_put_u32(&w, c->p.read_file.session);
        bap_put_u32(&w, c->p.read_file.offset);
        bap_put_u32(&w, c->p.read_file.length);
        break;
    case BAP_OP_DELETE_FILE: bap_put_u32(&w, c->p.delete_file.session); break;
    case BAP_OP_GET_MARKERS:
        bap_put_u32(&w, c->p.get_markers.session);
        bap_put_u16(&w, c->p.get_markers.start_index);
        break;
    case BAP_OP_SET_FAULT:
        bap_put_u16(&w, c->p.set_fault.drop_permille);
        bap_put_u32(&w, c->p.set_fault.disconnect_after_ms);
        bap_put_u8(&w, c->p.set_fault.throttle_percent);
        break;
    default: break;
    }
    return finish(&w);
}

// ---------------------------------------------------------------- Status

void bap_put_status_body(bap_writer_t *w, const bap_status_t *s) {
    bap_put_u8(w, s->state);
    bap_put_u8(w, (uint8_t)((s->charging ? BAP_STATUS_FLAG_CHARGING : 0) | (s->time_valid ? BAP_STATUS_FLAG_TIME_VALID : 0) |
                            (s->syncing ? BAP_STATUS_FLAG_SYNCING : 0)));
    bap_put_u32(w, s->session);
    bap_put_u32(w, s->frames);
    bap_put_u16(w, s->markers);
    bap_put_u8(w, s->battery);
    bap_put_u16(w, s->free_minutes);
    bap_put_u16(w, s->unsynced);
    bap_put_u8(w, s->source);
}

void bap_put_file_entry(bap_writer_t *w, const bap_file_entry_t *e) {
    bap_put_u32(w, e->session);
    bap_put_u32(w, e->start_unix);
    bap_put_u32(w, e->frames);
    bap_put_u32(w, e->size);
    bap_put_u32(w, e->crc32);
    bap_put_u16(w, e->markers);
    bap_put_u8(w, e->recording ? 1 : 0);
}

size_t bap_msg_status(uint8_t *buf, size_t cap, const bap_status_t *s) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, BAP_KIND_STATUS);
    bap_put_status_body(&w, s);
    return finish(&w);
}

void bap_resp_begin(bap_writer_t *w, uint8_t opcode, uint8_t req_id, bap_result_t result) {
    bap_put_u8(w, BAP_KIND_RESPONSE);
    bap_put_u8(w, opcode);
    bap_put_u8(w, req_id);
    bap_put_u8(w, (uint8_t)result);
}

size_t bap_msg_resp_simple(uint8_t *buf, size_t cap, uint8_t opcode, uint8_t req_id, bap_result_t result) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_resp_begin(&w, opcode, req_id, result);
    return finish(&w);
}

void bap_put_info_body(bap_writer_t *w, uint16_t capabilities, const char *firmware) {
    bap_put_u8(w, BAP_PROTO_MAJOR);
    bap_put_u8(w, BAP_PROTO_MINOR);
    bap_put_u16(w, capabilities);
    size_t n = firmware ? strlen(firmware) : 0;
    if (n > BAP_FW_MAX_LEN) n = BAP_FW_MAX_LEN;  // 與 Swift 的 utf8.prefix(32) 相同（以 byte 截斷）
    bap_put_u8(w, (uint8_t)n);
    bap_put_bytes(w, firmware, n);
}

size_t bap_msg_session_started(uint8_t *buf, size_t cap, uint32_t session, uint32_t start_unix, bap_source_t src) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, BAP_KIND_SESSION_STARTED);
    bap_put_u32(&w, session);
    bap_put_u32(&w, start_unix);
    bap_put_u8(&w, (uint8_t)src);
    return finish(&w);
}

size_t bap_msg_session_stopped(uint8_t *buf, size_t cap, uint32_t session, uint32_t frames, bap_stop_reason_t reason,
                               bap_source_t src) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, BAP_KIND_SESSION_STOPPED);
    bap_put_u32(&w, session);
    bap_put_u32(&w, frames);
    bap_put_u8(&w, (uint8_t)reason);
    bap_put_u8(&w, (uint8_t)src);
    return finish(&w);
}

size_t bap_msg_marker(uint8_t *buf, size_t cap, uint32_t session, uint32_t frame, uint16_t index, bap_source_t src) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, BAP_KIND_MARKER);
    bap_put_u32(&w, session);
    bap_put_u32(&w, frame);
    bap_put_u16(&w, index);
    bap_put_u8(&w, (uint8_t)src);
    return finish(&w);
}

size_t bap_msg_warning(uint8_t *buf, size_t cap, bap_warning_t code) {
    bap_writer_t w;
    bap_writer_init(&w, buf, cap);
    bap_put_u8(&w, BAP_KIND_WARNING);
    bap_put_u8(&w, (uint8_t)code);
    return finish(&w);
}

// 回應開頭 4 bytes + total u16 + start u16 + n u8 = 9
int bap_max_file_entries(int mtu) {
    int n = (mtu - 3 - 9) / BAP_FILE_ENTRY_SIZE;
    return n > 0 ? n : 0;
}

int bap_max_marker_frames(int mtu) {
    int n = (mtu - 3 - 9) / 4;
    return n > 0 ? n : 0;
}

// ---------------------------------------------------------------- Audio / File

void bap_stream_begin(bap_writer_t *w, uint32_t session, uint32_t seq, uint8_t flags) {
    bap_put_u32(w, session);
    bap_put_u32(w, seq);
    bap_put_u8(w, flags);
    bap_put_u8(w, 0);  // count，由 add_frame 遞增
}

bool bap_stream_add_frame(bap_writer_t *w, const uint8_t *frame, size_t len) {
    if (w->overflow || w->len < BAP_STREAM_HEADER_SIZE || len > 255) return false;
    if (w->len + 1 + len > w->cap) return false;
    if (w->buf[9] == 255) return false;
    bap_put_u8(w, (uint8_t)len);
    bap_put_bytes(w, frame, len);
    w->buf[9]++;
    return true;
}

void bap_file_chunk_begin(bap_writer_t *w, uint32_t session, uint32_t offset) {
    bap_put_u32(w, session);
    bap_put_u32(w, offset);
}

// ---------------------------------------------------------------- .baf 與 CRC32

void bap_baf_header_default(bap_baf_header_t *h, uint32_t session, uint32_t start_unix) {
    h->session = session;
    h->start_unix = start_unix;
    h->sample_rate = 16000;
    h->channels = 1;
    h->frame_ms = BAP_FRAME_MS;
}

void bap_baf_header_encode(const bap_baf_header_t *h, uint8_t out[BAP_BAF_HEADER_SIZE]) {
    bap_writer_t w;
    bap_writer_init(&w, out, BAP_BAF_HEADER_SIZE);
    bap_put_bytes(&w, "BAF1", 4);
    bap_put_u32(&w, h->session);
    bap_put_u32(&w, h->start_unix);
    bap_put_u16(&w, h->sample_rate);
    bap_put_u8(&w, h->channels);
    bap_put_u8(&w, h->frame_ms);
}

bool bap_baf_header_decode(const uint8_t in[BAP_BAF_HEADER_SIZE], bap_baf_header_t *h) {
    if (memcmp(in, "BAF1", 4) != 0) return false;
    h->session = bap_get_u32(in + 4);
    h->start_unix = bap_get_u32(in + 8);
    h->sample_rate = bap_get_u16(in + 12);
    h->channels = in[14];
    h->frame_ms = in[15];
    return true;
}

static uint32_t crc_table[256];
static bool crc_ready;

static void crc_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        crc_table[i] = c;
    }
    crc_ready = true;
}

uint32_t bap_crc32_update(uint32_t crc, const void *data, size_t len) {
    if (!crc_ready) crc_init();
    const uint8_t *p = (const uint8_t *)data;
    uint32_t c = ~crc;
    for (size_t i = 0; i < len; i++) c = crc_table[(c ^ p[i]) & 0xFF] ^ (c >> 8);
    return ~c;
}
