// BLE Audio 協定 v0.2 的 C 實作（編解碼、CRC32、.baf header）。
// 規格：docs/research/ble-gatt.md；Swift 對應：shared/BLEAudioKit/Sources/BLEAudioKit/ProtocolV2.swift。
// 純 C99，不依賴 ESP-IDF：韌體與 host 單元測試（test/）共用同一份。
// 位元組必須與 test/vectors.txt（Swift 產生）完全相同。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BAP_PROTO_MAJOR 0
#define BAP_PROTO_MINOR 3  // 0.3：unpair（ADR 0012）

#define BAP_FRAME_MS 20
#define BAP_MIN_MTU 185
#define BAP_STREAM_HEADER_SIZE 10
#define BAP_FILE_CHUNK_HEADER_SIZE 8
#define BAP_FILE_ENTRY_SIZE 23
#define BAP_STATUS_SNAPSHOT_SIZE 18
#define BAP_BAF_HEADER_SIZE 16
#define BAP_FW_MAX_LEN 32

// GATT UUID（ble-gatt.md「Service 與 Characteristics」）
#define BAP_UUID_SERVICE "1C4854DF-5173-4C5C-A90E-9CE03FB69429"
#define BAP_UUID_AUDIO "E01BC75C-CFE0-4002-86A1-CB3443FE13AC"
#define BAP_UUID_CONTROL "3ED2127A-8539-4300-94F5-2D99FCF1B173"
#define BAP_UUID_STATUS "9AAA06BA-BAC7-4399-B21A-FE46726B4825"
#define BAP_UUID_FILE "4233C421-F3CC-4E34-951A-27B8C6A14B35"

typedef enum {
    BAP_OP_GET_INFO = 0x00,
    BAP_OP_START_RECORDING = 0x01,
    BAP_OP_STOP_RECORDING = 0x02,
    BAP_OP_GET_STATUS = 0x03,
    BAP_OP_SET_TIME = 0x04,
    BAP_OP_ADD_MARKER = 0x05,
    BAP_OP_UNPAIR = 0x06,
    BAP_OP_RESEND = 0x10,
    BAP_OP_LIST_FILES = 0x20,
    BAP_OP_READ_FILE = 0x21,
    BAP_OP_DELETE_FILE = 0x22,
    BAP_OP_GET_MARKERS = 0x23,
    BAP_OP_SET_FAULT = 0x30,
} bap_opcode_t;

typedef enum {
    BAP_RES_OK = 0x00,
    BAP_RES_UNKNOWN_OPCODE = 0x01,
    BAP_RES_BAD_PARAM = 0x02,
    BAP_RES_INVALID_STATE = 0x03,
    BAP_RES_NOT_FOUND = 0x04,
    BAP_RES_NO_SPACE = 0x05,
    BAP_RES_STORAGE_ERROR = 0x06,
    BAP_RES_UNSUPPORTED = 0x07,
    BAP_RES_BUSY = 0x08,
} bap_result_t;

typedef enum { BAP_SRC_DEVICE = 0, BAP_SRC_APP = 1, BAP_SRC_AUTO = 2 } bap_source_t;
typedef enum { BAP_STOP_USER = 0, BAP_STOP_BATTERY_LOW = 1, BAP_STOP_STORAGE_FULL = 2, BAP_STOP_ERROR = 3 } bap_stop_reason_t;
typedef enum {
    BAP_WARN_BATTERY_LOW = 0x01,
    BAP_WARN_STORAGE_NEARLY_FULL = 0x02,
    BAP_WARN_STORAGE_ERROR = 0x03,
    BAP_WARN_STORAGE_FULL = 0x04,
} bap_warning_t;

typedef enum {
    BAP_KIND_STATUS = 0x01,
    BAP_KIND_RESPONSE = 0x02,
    BAP_KIND_SESSION_STARTED = 0x10,
    BAP_KIND_SESSION_STOPPED = 0x11,
    BAP_KIND_MARKER = 0x12,
    BAP_KIND_WARNING = 0x13,
} bap_kind_t;

#define BAP_CAP_FAULT_INJECTION (1u << 0)

#define BAP_STREAM_FLAG_RESEND (1u << 0)
#define BAP_STREAM_FLAG_START (1u << 1)
#define BAP_STREAM_FLAG_END (1u << 2)

#define BAP_STATUS_FLAG_CHARGING (1u << 0)
#define BAP_STATUS_FLAG_TIME_VALID (1u << 1)
#define BAP_STATUS_FLAG_SYNCING (1u << 2)

// ---------------------------------------------------------------- 位元組寫入（little-endian）

/// 寫入固定大小的緩衝區；超出容量時設 overflow，之後的寫入都忽略（呼叫端檢查一次即可）。
typedef struct {
    uint8_t *buf;
    size_t cap;
    size_t len;
    bool overflow;
} bap_writer_t;

void bap_writer_init(bap_writer_t *w, uint8_t *buf, size_t cap);
void bap_put_u8(bap_writer_t *w, uint8_t v);
void bap_put_u16(bap_writer_t *w, uint16_t v);
void bap_put_i16(bap_writer_t *w, int16_t v);
void bap_put_u32(bap_writer_t *w, uint32_t v);
void bap_put_bytes(bap_writer_t *w, const void *p, size_t n);

uint16_t bap_get_u16(const uint8_t *p);
uint32_t bap_get_u32(const uint8_t *p);

// ---------------------------------------------------------------- Control（App → 裝置）

typedef struct {
    uint8_t opcode;  // bap_opcode_t；解碼失敗時為收到的原始 byte
    uint8_t req_id;
    union {
        struct { uint32_t unix_time; int16_t tz_offset_min; } set_time;
        struct { uint32_t session, from_seq, to_seq; } resend;
        struct { uint16_t start_index; } list_files;
        struct { uint32_t session, offset, length; } read_file;
        struct { uint32_t session; } delete_file;
        struct { uint32_t session; uint16_t start_index; } get_markers;
        struct { uint16_t drop_permille; uint32_t disconnect_after_ms; uint8_t throttle_percent; } set_fault;
    } p;
} bap_cmd_t;

/// 解碼 Control 寫入。回傳 BAP_RES_OK、BAP_RES_UNKNOWN_OPCODE 或 BAP_RES_BAD_PARAM；
/// 失敗時 cmd->opcode / req_id 仍填好，直接拿來回錯誤（少於 2 bytes 時 req_id = 0）。
bap_result_t bap_cmd_decode(const uint8_t *data, size_t len, bap_cmd_t *cmd);
/// 編碼 Control 指令（App 端 / 測試用）。回傳長度；緩衝區不足回 0。
size_t bap_cmd_encode(const bap_cmd_t *cmd, uint8_t *buf, size_t cap);

// ---------------------------------------------------------------- Status（裝置 → App）

typedef struct {
    uint8_t state;  // 0 待機、1 錄音中
    bool charging, time_valid, syncing;
    uint32_t session;
    uint32_t frames;
    uint16_t markers;
    uint8_t battery;
    uint16_t free_minutes;
    uint16_t unsynced;
    uint8_t source;  // bap_source_t
} bap_status_t;

typedef struct {
    uint32_t session;
    uint32_t start_unix;
    uint32_t frames;
    uint32_t size;
    uint32_t crc32;
    uint16_t markers;
    bool recording;
} bap_file_entry_t;

void bap_put_status_body(bap_writer_t *w, const bap_status_t *s);
void bap_put_file_entry(bap_writer_t *w, const bap_file_entry_t *e);

/// `[kind 0x01][快照]`
size_t bap_msg_status(uint8_t *buf, size_t cap, const bap_status_t *s);
/// 回應開頭 `[0x02][opcode][req_id][result]`；成功時呼叫端再寫入內容。
void bap_resp_begin(bap_writer_t *w, uint8_t opcode, uint8_t req_id, bap_result_t result);
/// 只有開頭的回應（錯誤或沒有內容的成功）。
size_t bap_msg_resp_simple(uint8_t *buf, size_t cap, uint8_t opcode, uint8_t req_id, bap_result_t result);
void bap_put_info_body(bap_writer_t *w, uint16_t capabilities, const char *firmware);
size_t bap_msg_session_started(uint8_t *buf, size_t cap, uint32_t session, uint32_t start_unix, bap_source_t src);
size_t bap_msg_session_stopped(uint8_t *buf, size_t cap, uint32_t session, uint32_t frames, bap_stop_reason_t reason,
                               bap_source_t src);
size_t bap_msg_marker(uint8_t *buf, size_t cap, uint32_t session, uint32_t frame, uint16_t index, bap_source_t src);
size_t bap_msg_warning(uint8_t *buf, size_t cap, bap_warning_t code);

/// 一則回應最多放幾筆，才能塞進一個 notify（MTU − 3）。
int bap_max_file_entries(int mtu);
int bap_max_marker_frames(int mtu);

// ---------------------------------------------------------------- Audio / File

/// Audio 封包 header：`[session u32][seq u32][flags u8][count u8]`，之後用 bap_stream_add_frame 加 frame。
void bap_stream_begin(bap_writer_t *w, uint32_t session, uint32_t seq, uint8_t flags);
/// 加一個 `[len u8][frame]` 並把 count + 1。frame 長度 > 255 或放不下時回 false（不寫入）。
bool bap_stream_add_frame(bap_writer_t *w, const uint8_t *frame, size_t len);
/// File 分塊 header：`[session u32][offset u32]`，之後接 data。
void bap_file_chunk_begin(bap_writer_t *w, uint32_t session, uint32_t offset);

// ---------------------------------------------------------------- .baf 與 CRC32

typedef struct {
    uint32_t session;
    uint32_t start_unix;
    uint16_t sample_rate;  // 16000
    uint8_t channels;      // 1
    uint8_t frame_ms;      // 20
} bap_baf_header_t;

void bap_baf_header_default(bap_baf_header_t *h, uint32_t session, uint32_t start_unix);
void bap_baf_header_encode(const bap_baf_header_t *h, uint8_t out[BAP_BAF_HEADER_SIZE]);
bool bap_baf_header_decode(const uint8_t in[BAP_BAF_HEADER_SIZE], bap_baf_header_t *h);

/// IEEE 802.3（與 zlib crc32() 相同）；從 0 開始，可分段累加。
uint32_t bap_crc32_update(uint32_t crc, const void *data, size_t len);

#ifdef __cplusplus
}
#endif
