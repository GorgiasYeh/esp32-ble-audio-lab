#include "ble.h"

#include <string.h>

#include "bap_proto.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "host/ble_hs.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

static const char *TAG = "ble";

// UUID（ble-gatt.md）；BLE_UUID128_INIT 是 little-endian，由 uuid.UUID(...).bytes[::-1] 產生
static const ble_uuid128_t UUID_SERVICE = BLE_UUID128_INIT(0x29, 0x94, 0xB6, 0x3F, 0xE0, 0x9C, 0x0E, 0xA9, 0x5C, 0x4C, 0x73, 0x51, 0xDF, 0x54, 0x48, 0x1C);  // 1C4854DF-5173-4C5C-A90E-9CE03FB69429
static const ble_uuid128_t UUID_AUDIO = BLE_UUID128_INIT(0xAC, 0x13, 0xFE, 0x43, 0x34, 0xCB, 0xA1, 0x86, 0x02, 0x40, 0xE0, 0xCF, 0x5C, 0xC7, 0x1B, 0xE0);  // E01BC75C-CFE0-4002-86A1-CB3443FE13AC
static const ble_uuid128_t UUID_CONTROL = BLE_UUID128_INIT(0x73, 0xB1, 0xF1, 0xFC, 0x99, 0x2D, 0xF5, 0x94, 0x00, 0x43, 0x39, 0x85, 0x7A, 0x12, 0xD2, 0x3E);  // 3ED2127A-8539-4300-94F5-2D99FCF1B173
static const ble_uuid128_t UUID_STATUS = BLE_UUID128_INIT(0x25, 0x48, 0x6B, 0x72, 0x46, 0xFE, 0x1A, 0xB2, 0x99, 0x43, 0xC7, 0xBA, 0xBA, 0x06, 0xAA, 0x9A);  // 9AAA06BA-BAC7-4399-B21A-FE46726B4825
static const ble_uuid128_t UUID_FILE = BLE_UUID128_INIT(0x35, 0x4B, 0xA1, 0xC6, 0xB8, 0x27, 0x1A, 0x95, 0x34, 0x4E, 0xCC, 0xF3, 0x21, 0xC4, 0x33, 0x42);  // 4233C421-F3CC-4E34-951A-27B8C6A14B35

static ble_callbacks_t s_cb;
static const char *s_name;
static uint8_t s_addr_type;
static volatile uint16_t s_conn = BLE_HS_CONN_HANDLE_NONE;
static volatile uint16_t s_mtu = 23;
static uint16_t h_audio, h_status, h_file;
static bool s_status_subscribed;

static portMUX_TYPE s_status_lock = portMUX_INITIALIZER_UNLOCKED;
static uint8_t s_status_value[BAP_STATUS_SNAPSHOT_SIZE + 1];
static size_t s_status_len;

static void advertise(void);
static void advertise_slow(void);

// ---------------------------------------------------------------- GATT

static int access_cb(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *ctxt, void *arg) {
    (void)conn;
    (void)attr;
    uintptr_t which = (uintptr_t)arg;
    switch (ctxt->op) {
    case BLE_GATT_ACCESS_OP_WRITE_CHR: {
        if (which != 1) return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
        uint8_t buf[64];  // Control 指令最長 16 bytes
        uint16_t n = 0;
        if (ble_hs_mbuf_to_flat(ctxt->om, buf, sizeof buf, &n) != 0) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        s_cb.control(buf, n);
        return 0;
    }
    case BLE_GATT_ACCESS_OP_READ_CHR: {
        if (which != 2) return BLE_ATT_ERR_READ_NOT_PERMITTED;
        uint8_t buf[sizeof s_status_value];
        size_t n;
        taskENTER_CRITICAL(&s_status_lock);
        n = s_status_len;
        memcpy(buf, s_status_value, n);
        taskEXIT_CRITICAL(&s_status_lock);
        return os_mbuf_append(ctxt->om, buf, n) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    default: return BLE_ATT_ERR_UNLIKELY;
    }
}

static const struct ble_gatt_svc_def s_services[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &UUID_SERVICE.u,
        .characteristics =
            (struct ble_gatt_chr_def[]){
                {.uuid = &UUID_AUDIO.u, .access_cb = access_cb, .arg = (void *)0, .flags = BLE_GATT_CHR_F_NOTIFY,
                 .val_handle = &h_audio},
                // 一律 Write With Response（ble-gatt.md）
                {.uuid = &UUID_CONTROL.u, .access_cb = access_cb, .arg = (void *)1, .flags = BLE_GATT_CHR_F_WRITE},
                {.uuid = &UUID_STATUS.u, .access_cb = access_cb, .arg = (void *)2,
                 .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY, .val_handle = &h_status},
                {.uuid = &UUID_FILE.u, .access_cb = access_cb, .arg = (void *)3, .flags = BLE_GATT_CHR_F_NOTIFY,
                 .val_handle = &h_file},
                {0},
            },
    },
    {0},
};

// ---------------------------------------------------------------- notify

static int notify(uint16_t handle, const uint8_t *data, size_t len) {
    uint16_t conn = s_conn;
    if (conn == BLE_HS_CONN_HANDLE_NONE) return BLE_HS_ENOTCONN;
    struct os_mbuf *om = ble_hs_mbuf_from_flat(data, (uint16_t)len);
    if (!om) return BLE_HS_ENOMEM;
    return ble_gatts_notify_custom(conn, handle, om);  // om 由 NimBLE 釋放（成功或失敗都是）
}

bool ble_notify_audio(const uint8_t *data, size_t len) { return notify(h_audio, data, len) == 0; }
bool ble_notify_file(const uint8_t *data, size_t len) { return notify(h_file, data, len) == 0; }

void ble_notify_status(const uint8_t *data, size_t len) {
    for (int i = 0; i < 100; i++) {  // 最多約 200 ms
        int rc = notify(h_status, data, len);
        if (rc == 0 || rc == BLE_HS_ENOTCONN) return;
        vTaskDelay(pdMS_TO_TICKS(2));
    }
    ESP_LOGW(TAG, "Status notify 送不出去（kind 0x%02X）", data[0]);
}

void ble_set_status_value(const uint8_t *data, size_t len) {
    if (len > sizeof s_status_value) len = sizeof s_status_value;
    taskENTER_CRITICAL(&s_status_lock);
    memcpy(s_status_value, data, len);
    s_status_len = len;
    taskEXIT_CRITICAL(&s_status_lock);
}

uint16_t ble_mtu(void) { return s_mtu; }

// ---------------------------------------------------------------- GAP

static void set_subscribed(bool on) {
    if (s_status_subscribed == on) return;
    s_status_subscribed = on;
    s_cb.subscribed(on);
}

// 連線參數（單位 1.25 ms / 10 ms），都在 Apple Accessory Design Guidelines 的範圍內：
// 快速 15–30 ms、latency 0、timeout 4 s（錄音串流、傳檔）；
// 待機 100–125 ms、latency 4（裝置每 5 個事件才醒一次，約 0.6 s）、timeout 5 s。
static const struct ble_gap_upd_params FAST = {.itvl_min = 12, .itvl_max = 24, .latency = 0, .supervision_timeout = 400};
static const struct ble_gap_upd_params SLOW = {.itvl_min = 80, .itvl_max = 100, .latency = 4, .supervision_timeout = 500};
static volatile bool s_low_power;
static esp_timer_handle_t s_settle;

static void apply_conn_params(void) {
    if (s_conn == BLE_HS_CONN_HANDLE_NONE) return;
    struct ble_gap_upd_params p = s_low_power ? SLOW : FAST;
    int rc = ble_gap_update_params(s_conn, &p);
    if (rc != 0 && rc != BLE_HS_EALREADY) ESP_LOGW(TAG, "更新連線參數失敗 rc=%d", rc);
}

// 剛連上的 10 秒維持快速（服務探索、MTU、訂閱、清單同步），之後才看是否待機
static void settle_cb(void *arg) {
    (void)arg;
    if (s_low_power) apply_conn_params();
}

void ble_set_low_power(bool on) {
    if (s_low_power == on) return;
    s_low_power = on;
    if (!on || !esp_timer_is_active(s_settle)) apply_conn_params();
}

static int gap_event(struct ble_gap_event *ev, void *arg) {
    (void)arg;
    switch (ev->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (ev->connect.status != 0) {
            advertise();
            return 0;
        }
        s_conn = ev->connect.conn_handle;
        s_mtu = 23;
        ESP_LOGI(TAG, "已連線 handle=%d", s_conn);
        // E4 要量測的參數：Data Length 251、2M PHY、連線間隔 15–30 ms（iOS 會自己決定最後的值）
        ble_hs_hci_util_set_data_len(s_conn, 251, 2120);
        ble_gap_set_prefered_le_phy(s_conn, BLE_GAP_LE_PHY_2M_MASK, BLE_GAP_LE_PHY_2M_MASK, 0);
        {
            struct ble_gap_upd_params p = FAST;
            ble_gap_update_params(s_conn, &p);
            esp_timer_stop(s_settle);
            esp_timer_start_once(s_settle, 10 * 1000 * 1000);
        }
        return 0;
    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "斷線 reason=0x%x", ev->disconnect.reason);
        s_conn = BLE_HS_CONN_HANDLE_NONE;
        set_subscribed(false);
        advertise();
        return 0;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (ev->subscribe.attr_handle == h_status) set_subscribed(ev->subscribe.cur_notify);
        return 0;
    case BLE_GAP_EVENT_MTU:
        s_mtu = ev->mtu.value;
        ESP_LOGI(TAG, "MTU %d", s_mtu);
        s_cb.mtu(s_mtu);
        return 0;
    case BLE_GAP_EVENT_CONN_UPDATE: {
        struct ble_gap_conn_desc d;
        if (ble_gap_conn_find(ev->conn_update.conn_handle, &d) == 0)
            ESP_LOGI(TAG, "連線間隔 %.2f ms、latency %d、timeout %d ms", d.conn_itvl * 1.25, d.conn_latency,
                     d.supervision_timeout * 10);
        return 0;
    }
    case BLE_GAP_EVENT_PHY_UPDATE_COMPLETE:
        ESP_LOGI(TAG, "PHY tx=%d rx=%d", ev->phy_updated.tx_phy, ev->phy_updated.rx_phy);
        return 0;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        // 快速廣播 60 秒沒人連 → 改成約 1 秒一次（ADR 0011）
        if (ev->adv_complete.reason == BLE_HS_ETIMEOUT) advertise_slow();
        else if (s_conn == BLE_HS_CONN_HANDLE_NONE) advertise();
        return 0;
    default: return 0;
    }
}

static void start_adv(uint16_t itvl_min, uint16_t itvl_max, int32_t duration_ms) {
    struct ble_hs_adv_fields f = {0};
    f.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    f.uuids128 = (ble_uuid128_t *)&UUID_SERVICE;  // App 以 Service UUID 過濾
    f.num_uuids128 = 1;
    f.uuids128_is_complete = 1;
    int rc = ble_gap_adv_set_fields(&f);
    if (rc != 0) ESP_LOGE(TAG, "adv fields rc=%d", rc);
    struct ble_hs_adv_fields sr = {0};  // 名稱放 scan response（16 + 3 bytes 的 UUID 已占去大半廣播封包）
    sr.name = (const uint8_t *)s_name;
    sr.name_len = (uint8_t)strlen(s_name);
    sr.name_is_complete = 1;
    ble_gap_adv_rsp_set_fields(&sr);
    struct ble_gap_adv_params p = {.conn_mode = BLE_GAP_CONN_MODE_UND, .disc_mode = BLE_GAP_DISC_MODE_GEN,
                                   .itvl_min = itvl_min, .itvl_max = itvl_max};
    rc = ble_gap_adv_start(s_addr_type, NULL, duration_ms, &p, gap_event, NULL);
    if (rc != 0 && rc != BLE_HS_EALREADY) ESP_LOGE(TAG, "廣播失敗 rc=%d", rc);
}

/// 開機或斷線後：100–200 ms，持續 60 秒（手機在旁邊時很快就能重連）。
static void advertise(void) { start_adv(160, 320, 60 * 1000); }

/// 60 秒沒人連：1022.5 ms（Apple 建議的間隔之一），一直廣播。
static void advertise_slow(void) {
    ESP_LOGI(TAG, "60 秒沒有連線，廣播放慢到約 1 秒");
    start_adv(1636, 1636, BLE_HS_FOREVER);
}

static void on_sync(void) {
    ble_hs_util_ensure_addr(0);
    ble_hs_id_infer_auto(0, &s_addr_type);
    ESP_LOGI(TAG, "NimBLE 就緒，開始廣播「%s」", s_name);
    advertise();
}

static void on_reset(int reason) { ESP_LOGW(TAG, "NimBLE reset reason=%d", reason); }

static void host_task(void *param) {
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

void ble_start(const char *device_name, const ble_callbacks_t *cb) {
    s_cb = *cb;
    s_name = device_name;
    esp_timer_create_args_t ta = {.callback = settle_cb, .name = "ble_settle"};
    ESP_ERROR_CHECK(esp_timer_create(&ta, &s_settle));
    ESP_ERROR_CHECK(nimble_port_init());
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.reset_cb = on_reset;
    ble_svc_gap_init();
    ble_svc_gatt_init();
    ble_svc_gap_device_name_set(device_name);
    ESP_ERROR_CHECK(ble_gatts_count_cfg(s_services));
    ESP_ERROR_CHECK(ble_gatts_add_svcs(s_services));
    ble_att_set_preferred_mtu(BLE_ATT_MTU_MAX);
    nimble_port_freertos_init(host_task);
}
