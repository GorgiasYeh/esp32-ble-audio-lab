#include "ble.h"

#include <stdio.h>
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
#include "sdkconfig.h"

void ble_store_config_init(void);  // NimBLE 沒有提供標頭（官方範例 bleprph 同樣自行宣告）

static const char *TAG = "ble";

// UUID（ble-gatt.md）；BLE_UUID128_INIT 是 little-endian，由 uuid.UUID(...).bytes[::-1] 產生
static const ble_uuid128_t UUID_SERVICE = BLE_UUID128_INIT(0x29, 0x94, 0xB6, 0x3F, 0xE0, 0x9C, 0x0E, 0xA9, 0x5C, 0x4C, 0x73, 0x51, 0xDF, 0x54, 0x48, 0x1C);  // 1C4854DF-5173-4C5C-A90E-9CE03FB69429
static const ble_uuid128_t UUID_AUDIO = BLE_UUID128_INIT(0xAC, 0x13, 0xFE, 0x43, 0x34, 0xCB, 0xA1, 0x86, 0x02, 0x40, 0xE0, 0xCF, 0x5C, 0xC7, 0x1B, 0xE0);  // E01BC75C-CFE0-4002-86A1-CB3443FE13AC
static const ble_uuid128_t UUID_CONTROL = BLE_UUID128_INIT(0x73, 0xB1, 0xF1, 0xFC, 0x99, 0x2D, 0xF5, 0x94, 0x00, 0x43, 0x39, 0x85, 0x7A, 0x12, 0xD2, 0x3E);  // 3ED2127A-8539-4300-94F5-2D99FCF1B173
static const ble_uuid128_t UUID_STATUS = BLE_UUID128_INIT(0x25, 0x48, 0x6B, 0x72, 0x46, 0xFE, 0x1A, 0xB2, 0x99, 0x43, 0xC7, 0xBA, 0xBA, 0x06, 0xAA, 0x9A);  // 9AAA06BA-BAC7-4399-B21A-FE46726B4825
static const ble_uuid128_t UUID_FILE = BLE_UUID128_INIT(0x35, 0x4B, 0xA1, 0xC6, 0xB8, 0x27, 0x1A, 0x95, 0x34, 0x4E, 0xCC, 0xF3, 0x21, 0xC4, 0x33, 0x42);  // 4233C421-F3CC-4E34-951A-27B8C6A14B35

// ADR 0012：Control / Status 要求加密且經過 MITM 認證（數字比對）。iOS 收到 Insufficient Authentication
// 會自動配對或加密。Audio / File 只有 notify，NimBLE 沒有對應的旗標 → 由 notify() 檢查 s_secure。
#if CONFIG_BAP_BLE_SECURITY
#define SEC_READ (BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_READ_AUTHEN)
#define SEC_WRITE (BLE_GATT_CHR_F_WRITE_ENC | BLE_GATT_CHR_F_WRITE_AUTHEN)
#else
#define SEC_READ 0
#define SEC_WRITE 0
#endif

static ble_callbacks_t s_cb;
static char s_name[32];
static uint8_t s_addr_type;
static uint16_t h_audio, h_status, h_file;

// 連線名額 2（ADR 0012）：一條「使用中」（已加密、資料只送這條），另一條留給配對中或正在檢查的連線。
#define SLOTS CONFIG_BT_NIMBLE_MAX_CONNECTIONS
typedef struct {
    uint16_t handle;  // BLE_HS_CONN_HANDLE_NONE = 空
    uint16_t mtu;
    bool cccd;        // App 寫了 Status 的 CCCD（不論是否已加密）
    bool secure;      // 已加密且經過認證（關閉安全機制時連上就算）
    esp_timer_handle_t kick;
    esp_timer_handle_t secreq; // 延遲送 Security Request（已綁定的 iPhone 通常自己先加密）
} slot_t;
static slot_t s_slots[SLOTS];

static volatile uint16_t s_conn = BLE_HS_CONN_HANDLE_NONE;  // 使用中的連線
static volatile uint16_t s_mtu = 23;
static volatile bool s_secure;  // 使用中的連線已加密（notify 的閘門）
static bool s_status_subscribed;
static volatile bool s_pairing;  // 已送出 pairing_request、還沒有結果
static volatile uint16_t s_pair_conn = BLE_HS_CONN_HANDLE_NONE;
static volatile bool s_pairable = true;  // 接受新的配對（出廠或配對模式）；由 bap_device 決定
static volatile bool s_has_bonds;
static bool s_synced;

static portMUX_TYPE s_status_lock = portMUX_INITIALIZER_UNLOCKED;
static uint8_t s_status_value[BAP_STATUS_SNAPSHOT_SIZE + 1];
static size_t s_status_len;

static void advertise(void);
static void advertise_slow(void);
static int gap_event(struct ble_gap_event *ev, void *arg);

// ---------------------------------------------------------------- GATT

static int access_cb(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *ctxt, void *arg) {
    (void)attr;
    uintptr_t which = (uintptr_t)arg;
    // 只有使用中的連線能讀寫（第二條已加密的連線會被斷開，這裡先擋住）
    if (conn != s_conn) return BLE_ATT_ERR_INSUFFICIENT_AUTHEN;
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
                {.uuid = &UUID_CONTROL.u, .access_cb = access_cb, .arg = (void *)1, .flags = BLE_GATT_CHR_F_WRITE | SEC_WRITE},
                {.uuid = &UUID_STATUS.u, .access_cb = access_cb, .arg = (void *)2,
                 .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY | SEC_READ, .val_handle = &h_status},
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
    if (conn == BLE_HS_CONN_HANDLE_NONE || !s_secure) return BLE_HS_ENOTCONN;  // 未加密不送任何資料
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

// ---------------------------------------------------------------- 連線名額

#define KICK_MS 10000  // 未加密的連線最多留多久（ADR 0012 寫 5 s；iPhone 跳出配對前的金鑰交換要 1–2 s，留餘裕）

static slot_t *slot_of(uint16_t handle) {
    for (int i = 0; i < SLOTS; i++)
        if (s_slots[i].handle == handle && handle != BLE_HS_CONN_HANDLE_NONE) return &s_slots[i];
    return NULL;
}

static int conn_count(void) {
    int n = 0;
    for (int i = 0; i < SLOTS; i++) n += s_slots[i].handle != BLE_HS_CONN_HANDLE_NONE;
    return n;
}

static void set_subscribed(bool on) {
    if (s_status_subscribed == on) return;
    s_status_subscribed = on;
    s_cb.subscribed(on);
}

/// 對 bap_device 而言「已訂閱」= 使用中的連線寫了 CCCD（未加密前的訂閱先記著）。
static void update_subscribed(void) {
    slot_t *a = slot_of(s_conn);
    set_subscribed(a && a->cccd && a->secure);
}

static bool check_secure(uint16_t handle) {
#if CONFIG_BAP_BLE_SECURITY
    struct ble_gap_conn_desc d;
    if (ble_gap_conn_find(handle, &d) != 0) return false;
    bool ok = d.sec_state.encrypted && d.sec_state.authenticated && d.sec_state.key_size == 16;
    if (d.sec_state.encrypted)
        ESP_LOGI(TAG, "加密 handle=%d：%s、認證 %d、綁定 %d、金鑰 %d bytes", handle, ok ? "可用" : "等級不足",
                 d.sec_state.authenticated, d.sec_state.bonded, d.sec_state.key_size);
    return ok;
#else
    (void)handle;
    return true;
#endif
}

// 連線參數（單位 1.25 ms / 10 ms），都在 Apple Accessory Design Guidelines 的範圍內：
// 快速 15–30 ms、latency 0、timeout 4 s（錄音串流、傳檔、配對）；
// 待機 100–125 ms、latency 4（裝置每 5 個事件才醒一次，約 0.6 s）、timeout 5 s。
static const struct ble_gap_upd_params FAST = {.itvl_min = 12, .itvl_max = 24, .latency = 0, .supervision_timeout = 400};
static const struct ble_gap_upd_params SLOW = {.itvl_min = 80, .itvl_max = 100, .latency = 4, .supervision_timeout = 500};
static volatile bool s_low_power;
static volatile bool s_params_pending;  // 上一次更新還沒完成時被拒絕（EALREADY），等它完成再送
static esp_timer_handle_t s_settle;

/// 停止錄音的瞬間是待機（送 SLOW），約 0.1 s 後傳檔開始又要 FAST；SLOW 還在進行時 FAST 會被拒絕（EALREADY）。
/// 以前直接忽略，結果整段傳檔都在 125 ms 間隔（約 7 KB/s，30 分鐘的錄音同步要 7 分鐘；2026-12-17 從 log 發現）。
static void apply_conn_params(void) {
    if (s_conn == BLE_HS_CONN_HANDLE_NONE) return;
    struct ble_gap_upd_params p = s_low_power ? SLOW : FAST;
    int rc = ble_gap_update_params(s_conn, &p);
    s_params_pending = rc == BLE_HS_EALREADY;
    if (rc != 0 && rc != BLE_HS_EALREADY) ESP_LOGW(TAG, "更新連線參數失敗 rc=%d", rc);
}

// 成為使用中的 10 秒內維持快速（服務探索、MTU、訂閱、清單同步），之後才看是否待機
static void settle_cb(void *arg) {
    (void)arg;
    if (s_low_power) apply_conn_params();
}

void ble_set_low_power(bool on) {
    if (s_low_power == on) return;
    s_low_power = on;
    if (!on || !esp_timer_is_active(s_settle)) apply_conn_params();
}

/// E4 要量測的參數：Data Length 251、2M PHY、連線間隔 15–30 ms（iOS 會自己決定最後的值）。
/// 加密完成後才送：Samsung（Android 15）配對時自己會改連線間隔，跟裝置一連上就送的更新撞在一起，
/// 控制器 assert（llc_con_upd.c 299），之後加密失敗、配對不成功（2026-12-17 Galaxy A36 實測）。iPhone 不會這麼早改，所以之前沒遇到。
static void tune_link(uint16_t h) {
    ble_hs_hci_util_set_data_len(h, 251, 2120);
    ble_gap_set_prefered_le_phy(h, BLE_GAP_LE_PHY_2M_MASK, BLE_GAP_LE_PHY_2M_MASK, 0);
    struct ble_gap_upd_params p = FAST;
    ble_gap_update_params(h, &p);
}

/// 連線完成加密：沒有使用中的連線就成為使用中；已經有了就斷開這條（同一時間只服務一支手機）。
static void became_secure(slot_t *sl) {
    sl->secure = true;
    esp_timer_stop(sl->kick);
    esp_timer_stop(sl->secreq);
    if (s_conn == BLE_HS_CONN_HANDLE_NONE) {
        s_conn = sl->handle;
        s_mtu = sl->mtu;
        s_secure = true;
        ESP_LOGI(TAG, "使用中的連線 handle=%d", sl->handle);
        tune_link(sl->handle);
        s_cb.mtu(s_mtu);
        esp_timer_stop(s_settle);
        esp_timer_start_once(s_settle, 10 * 1000 * 1000);
        update_subscribed();
    } else if (s_conn != sl->handle) {
        ESP_LOGW(TAG, "已有使用中的手機（handle=%d），斷開 handle=%d", s_conn, sl->handle);
        ble_gap_terminate(sl->handle, BLE_ERR_RD_CONN_TERM_RESRCS);
    }
}

/// 連上 SECREQ_MS 後還沒加密才送 Security Request。
/// 已綁定的 iPhone 連上後約 1 ms 就自己用舊金鑰加密；這時再送 Security Request 會等不到回應，
/// 30 s 後 SMP 逾時（實測 ENC_CHANGE status=13），之後這條連線不能再做 SMP。
#define SECREQ_MS 1500
static void secreq_cb(void *arg) {
    slot_t *sl = arg;
    uint16_t h = sl->handle;
    if (h == BLE_HS_CONN_HANDLE_NONE || sl->secure) return;
    struct ble_gap_conn_desc d;
    if (ble_gap_conn_find(h, &d) == 0 && d.sec_state.encrypted) return;  // 正在 / 已經加密
    int rc = ble_gap_security_initiate(h);
    if (rc != 0) ESP_LOGW(TAG, "security_initiate rc=%d", rc);
}

/// 一般模式：連線 KICK_MS 內沒有用已綁定的金鑰加密就斷開，陌生手機佔不住名額。配對中的連線等配對結束。
static void kick_cb(void *arg) {
    slot_t *sl = arg;
    uint16_t h = sl->handle;
    if (h == BLE_HS_CONN_HANDLE_NONE || sl->secure) return;
    if (s_pairing && s_pair_conn == h) {
        esp_timer_start_once(sl->kick, 5 * 1000 * 1000);  // 等使用者比對（SMP 自己 30 s 逾時）
        return;
    }
    ESP_LOGW(TAG, "handle=%d %d 秒內沒有加密，斷開", h, KICK_MS / 1000);
    ble_gap_terminate(h, BLE_ERR_AUTH_FAIL);
}

// ---------------------------------------------------------------- 配對

static void finish_pairing(bool ok) {
    if (!s_pairing) return;
    s_pairing = false;
    s_pair_conn = BLE_HS_CONN_HANDLE_NONE;
    s_cb.pairing_done(ok);
}

void ble_pairing_reply(bool accept) {
    uint16_t conn = s_pair_conn;
    if (conn == BLE_HS_CONN_HANDLE_NONE) return;
    struct ble_sm_io io = {.action = BLE_SM_IOACT_NUMCMP, .numcmp_accept = accept};
    int rc = ble_sm_inject_io(conn, &io);
    ESP_LOGI(TAG, "數字比對%s（rc=%d）", accept ? "確認" : "拒絕", rc);
}

int ble_bond_count(void) {
    // NimBLE 還沒就緒（bap_device_create 在 ble_start 之前就會問）：store 的鎖還沒建立，呼叫會當機。
    // 先回報「有綁定」= 不可配對（安全的預設），就緒後 on_sync 會通知 bonds_changed 重新讀。
    if (!s_synced) return 1;
    ble_addr_t peers[CONFIG_BT_NIMBLE_MAX_BONDS];
    int n = 0;
    if (ble_store_util_bonded_peers(peers, &n, CONFIG_BT_NIMBLE_MAX_BONDS) != 0) return 0;
    return n;
}

void ble_bonds_log(void) {
    ble_addr_t peers[CONFIG_BT_NIMBLE_MAX_BONDS];
    int n = 0;
    ble_store_util_bonded_peers(peers, &n, CONFIG_BT_NIMBLE_MAX_BONDS);
    ESP_LOGI(TAG, "已綁定 %d / %d 支手機", n, CONFIG_BT_NIMBLE_MAX_BONDS);
    for (int i = 0; i < n; i++) {
        const uint8_t *a = peers[i].val;
        ESP_LOGI(TAG, "  %d. %02X:%02X:%02X:%02X:%02X:%02X（type %d）", i + 1, a[5], a[4], a[3], a[2], a[1], a[0],
                 peers[i].type);
    }
}

void ble_bonds_clear(void) {
    for (int i = 0; i < SLOTS; i++)
        if (s_slots[i].handle != BLE_HS_CONN_HANDLE_NONE) ble_gap_terminate(s_slots[i].handle, BLE_ERR_REM_USER_CONN_TERM);
    int rc = ble_store_clear();
    ESP_LOGW(TAG, "清除全部綁定 rc=%d", rc);
}

static esp_timer_handle_t s_unpair_timer;

/// unpair 的回應已排進 notify：等一下讓它送出去，再刪綁定並斷線（ble_gap_unpair 兩件事都做）。
static void unpair_cb(void *arg) {
    (void)arg;
    struct ble_gap_conn_desc d;
    uint16_t h = s_conn;
    if (h != BLE_HS_CONN_HANDLE_NONE && ble_gap_conn_find(h, &d) == 0) {
        int rc = ble_gap_unpair(&d.peer_id_addr);
        ESP_LOGI(TAG, "解除配對 handle=%d rc=%d", h, rc);
    }
    s_cb.bonds_changed();
}

void ble_unpair_current(void) {
    esp_timer_stop(s_unpair_timer);
    esp_timer_start_once(s_unpair_timer, 300 * 1000);
}

void ble_set_pairable(bool pairable, bool has_bonds) {
    bool changed = pairable != s_pairable || has_bonds != s_has_bonds;
    s_pairable = pairable;
    s_has_bonds = has_bonds;
    ESP_LOGI(TAG, "%s（%s）", pairable ? "接受新配對" : "只接受已綁定的手機", has_bonds ? "有綁定" : "出廠");
    // 廣播內容不帶狀態（見 start_adv）；可配對時重新快速廣播，讓選擇器很快找到
    if (changed && pairable && s_synced && conn_count() < SLOTS) advertise();
}

// ---------------------------------------------------------------- GAP

static int gap_event(struct ble_gap_event *ev, void *arg) {
    (void)arg;
    switch (ev->type) {
    case BLE_GAP_EVENT_CONNECT: {
        if (ev->connect.status != 0) {
            advertise();
            return 0;
        }
        uint16_t h = ev->connect.conn_handle;
        slot_t *sl = NULL;
        for (int i = 0; i < SLOTS; i++)
            if (s_slots[i].handle == BLE_HS_CONN_HANDLE_NONE) {
                sl = &s_slots[i];
                break;
            }
        if (!sl) {  // 不應發生（控制器最多 SLOTS 條）
            ble_gap_terminate(h, BLE_ERR_RD_CONN_TERM_RESRCS);
            return 0;
        }
        sl->handle = h;
        sl->mtu = 23;
        sl->cccd = false;
        sl->secure = false;
        ESP_LOGI(TAG, "已連線 handle=%d（%d / %d 條）", h, conn_count(), SLOTS);
        // 連線調整（Data Length、PHY、連線間隔）等加密完成才做，見 tune_link()
        if (check_secure(h)) {
            became_secure(sl);  // 關閉安全機制時
        } else {
            // 沒有自己加密的才主動送 Security Request（沒綁定的手機會開始配對）
            esp_timer_start_once(sl->secreq, SECREQ_MS * 1000);
            esp_timer_start_once(sl->kick, KICK_MS * 1000);
        }
        if (conn_count() < SLOTS) advertise();  // 還有空位：繼續廣播
        return 0;
    }
    case BLE_GAP_EVENT_DISCONNECT: {
        uint16_t h = ev->disconnect.conn.conn_handle;
        ESP_LOGI(TAG, "斷線 handle=%d reason=0x%x", h, ev->disconnect.reason);
        slot_t *sl = slot_of(h);
        if (sl) {
            esp_timer_stop(sl->kick);
            esp_timer_stop(sl->secreq);
            sl->handle = BLE_HS_CONN_HANDLE_NONE;
            sl->secure = sl->cccd = false;
        }
        if (s_pair_conn == h) finish_pairing(false);
        if (s_conn == h) {
            s_conn = BLE_HS_CONN_HANDLE_NONE;
            s_secure = false;
            s_mtu = 23;
            set_subscribed(false);
        }
        advertise();
        return 0;
    }
    case BLE_GAP_EVENT_SUBSCRIBE: {
        slot_t *sl = slot_of(ev->subscribe.conn_handle);
        if (sl && ev->subscribe.attr_handle == h_status) {
            sl->cccd = ev->subscribe.cur_notify;
            update_subscribed();
        }
        return 0;
    }
    case BLE_GAP_EVENT_ENC_CHANGE: {
        // 配對完成、或已綁定的手機用舊金鑰重新加密（後者不經過 pairing_request）
        uint16_t h = ev->enc_change.conn_handle;
        bool ok = ev->enc_change.status == 0 && check_secure(h);
        if (ev->enc_change.status != 0) ESP_LOGW(TAG, "加密失敗 handle=%d status=%d", h, ev->enc_change.status);
        if (s_pair_conn == h) finish_pairing(ok);
        slot_t *sl = slot_of(h);
        if (sl && ok) became_secure(sl);
        else if (sl && !sl->secure) esp_timer_start_once(sl->kick, 2 * 1000 * 1000);  // 失敗：很快斷開
        return 0;
    }
    case BLE_GAP_EVENT_PASSKEY_ACTION: {
        uint16_t h = ev->passkey.conn_handle;
        if (ev->passkey.params.action != BLE_SM_IOACT_NUMCMP) {
            // DisplayYesNo 對 iPhone 一定是數字比對；其他方式（輸入 passkey）不支援
            ESP_LOGW(TAG, "不支援的配對方式 action=%d，斷線", ev->passkey.params.action);
            ble_gap_terminate(h, BLE_ERR_AUTH_FAIL);
            return 0;
        }
        if (!s_pairable || s_pairing) {
            // 一般模式（或另一支正在配對）：直接拒絕，裝置上不出現配對畫面
            ESP_LOGW(TAG, "拒絕配對 handle=%d（%s）", h, s_pairing ? "另一支手機正在配對" : "不在配對模式");
            struct ble_sm_io io = {.action = BLE_SM_IOACT_NUMCMP, .numcmp_accept = 0};
            ble_sm_inject_io(h, &io);
            return 0;
        }
        s_pair_conn = h;
        s_pairing = true;
        ESP_LOGI(TAG, "數字比對 %06u", (unsigned)ev->passkey.params.numcmp);
        s_cb.pairing_request(ev->passkey.params.numcmp);
        return 0;
    }
    case BLE_GAP_EVENT_REPEAT_PAIRING: {
        // 手機忘了裝置、裝置還留著舊綁定：只在可配對時刪掉舊的重新配對
        if (!s_pairable) {
            ESP_LOGW(TAG, "手機要求重新配對，但不在配對模式：忽略");
            return BLE_GAP_REPEAT_PAIRING_IGNORE;
        }
        struct ble_gap_conn_desc d;
        if (ble_gap_conn_find(ev->repeat_pairing.conn_handle, &d) == 0) ble_store_util_delete_peer(&d.peer_id_addr);
        ESP_LOGI(TAG, "手機要求重新配對：刪除舊綁定");
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    }
    case BLE_GAP_EVENT_MTU: {
        slot_t *sl = slot_of(ev->mtu.conn_handle);
        if (sl) sl->mtu = ev->mtu.value;
        ESP_LOGI(TAG, "MTU %d（handle=%d）", ev->mtu.value, ev->mtu.conn_handle);
        if (ev->mtu.conn_handle == s_conn) {
            s_mtu = ev->mtu.value;
            s_cb.mtu(s_mtu);
        }
        return 0;
    }
    case BLE_GAP_EVENT_CONN_UPDATE: {
        struct ble_gap_conn_desc d;
        if (ble_gap_conn_find(ev->conn_update.conn_handle, &d) == 0)
            ESP_LOGI(TAG, "連線間隔 %.2f ms、latency %d、timeout %d ms", d.conn_itvl * 1.25, d.conn_latency,
                     d.supervision_timeout * 10);
        if (s_params_pending && ev->conn_update.conn_handle == s_conn) {
            ESP_LOGI(TAG, "補送被擋下的連線參數（%s）", s_low_power ? "待機" : "快速");
            apply_conn_params();
        }
        return 0;
    }
    case BLE_GAP_EVENT_PHY_UPDATE_COMPLETE:
        ESP_LOGI(TAG, "PHY tx=%d rx=%d", ev->phy_updated.tx_phy, ev->phy_updated.rx_phy);
        return 0;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        // 快速廣播 60 秒沒人連 → 改成約 1 秒一次（ADR 0011）
        if (ev->adv_complete.reason == BLE_HS_ETIMEOUT) advertise_slow();
        else if (conn_count() < SLOTS) advertise();
        return 0;
    default: return 0;
    }
}

// ---------------------------------------------------------------- 廣播

static void start_adv(uint16_t itvl_min, uint16_t itvl_max, int32_t duration_ms) {
    struct ble_hs_adv_fields f = {0};
    f.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    f.uuids128 = (ble_uuid128_t *)&UUID_SERVICE;  // App 以 Service UUID 過濾
    f.num_uuids128 = 1;
    f.uuids128_is_complete = 1;
    // 不帶 manufacturer data：帶 company 0xFFFF（SIG 保留的測試 ID）時 iOS AccessorySetupKit 的選擇器
    // 完全找不到板子（2026-11-16 實機：拿掉後立刻找到，ADR 0012）。short_id 改由名稱 BLEAudio-XXXX 帶。
    int rc = ble_gap_adv_set_fields(&f);
    if (rc != 0) ESP_LOGE(TAG, "adv fields rc=%d", rc);
    struct ble_hs_adv_fields sr = {0};  // 名稱放 scan response（flags + 128-bit UUID 已占 21 / 31 bytes，名稱放不下）
    sr.name = (const uint8_t *)s_name;
    sr.name_len = (uint8_t)strlen(s_name);
    sr.name_is_complete = 1;
    ble_gap_adv_rsp_set_fields(&sr);
    struct ble_gap_adv_params p = {.conn_mode = BLE_GAP_CONN_MODE_UND, .disc_mode = BLE_GAP_DISC_MODE_GEN,
                                   .itvl_min = itvl_min, .itvl_max = itvl_max};
    rc = ble_gap_adv_start(s_addr_type, NULL, duration_ms, &p, gap_event, NULL);
    if (rc != 0 && rc != BLE_HS_EALREADY) ESP_LOGE(TAG, "廣播失敗 rc=%d", rc);
}

/// 開機、斷線、旗標改變後：100–200 ms，持續 60 秒（手機在旁邊時很快就能重連）。
static void advertise(void) {
    if (ble_gap_adv_active()) ble_gap_adv_stop();  // 慢速廣播中也換回快速
    start_adv(160, 320, 60 * 1000);
}

/// 60 秒沒人連：1022.5 ms（Apple 建議的間隔之一），一直廣播。
static void advertise_slow(void) {
    ESP_LOGI(TAG, "60 秒沒有新連線，廣播放慢到約 1 秒");
    start_adv(1636, 1636, BLE_HS_FOREVER);
}

static void on_sync(void) {
    ble_hs_util_ensure_addr(0);
    ble_hs_id_infer_auto(0, &s_addr_type);
    s_synced = true;
    ESP_LOGI(TAG, "NimBLE 就緒，開始廣播「%s」", s_name);
    ble_bonds_log();
    if (s_cb.bonds_changed) s_cb.bonds_changed();  // 讓 bap_device 用實際的綁定數更新可配對狀態與廣播旗標
    advertise();
}

static void on_reset(int reason) { ESP_LOGW(TAG, "NimBLE reset reason=%d", reason); }

static void host_task(void *param) {
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

void ble_start(const char *device_name, uint16_t short_id, const ble_callbacks_t *cb) {
    s_cb = *cb;
    snprintf(s_name, sizeof s_name, "%s", device_name);
    (void)short_id;  // 名稱已含 short_id（廣播不再帶 manufacturer data）
    esp_timer_create_args_t ta = {.callback = settle_cb, .name = "ble_settle"};
    ESP_ERROR_CHECK(esp_timer_create(&ta, &s_settle));
    esp_timer_create_args_t ua = {.callback = unpair_cb, .name = "ble_unpair"};
    ESP_ERROR_CHECK(esp_timer_create(&ua, &s_unpair_timer));
    for (int i = 0; i < SLOTS; i++) {
        s_slots[i].handle = BLE_HS_CONN_HANDLE_NONE;
        esp_timer_create_args_t ka = {.callback = kick_cb, .arg = &s_slots[i], .name = "ble_kick"};
        ESP_ERROR_CHECK(esp_timer_create(&ka, &s_slots[i].kick));
        esp_timer_create_args_t sa = {.callback = secreq_cb, .arg = &s_slots[i], .name = "ble_secreq"};
        ESP_ERROR_CHECK(esp_timer_create(&sa, &s_slots[i].secreq));
    }
    ESP_ERROR_CHECK(nimble_port_init());
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.reset_cb = on_reset;
#if CONFIG_BAP_BLE_SECURITY
    // ADR 0012：LE Secure Connections only、數字比對（DisplayYesNo）、bonding；雙方都交換 ENC + ID 金鑰
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_DISPLAY_YESNO;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_sc_only = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
#else
    ESP_LOGW(TAG, "BAP_BLE_SECURITY 關閉：不配對、不加密（只供測試）");
#endif
    // 綁定滿了（CONFIG_BT_NIMBLE_MAX_BONDS）就刪最舊的那支
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_store_config_init();
    ble_svc_gap_init();
    ble_svc_gatt_init();
    ble_svc_gap_device_name_set(s_name);
    ESP_ERROR_CHECK(ble_gatts_count_cfg(s_services));
    ESP_ERROR_CHECK(ble_gatts_add_svcs(s_services));
    ble_att_set_preferred_mtu(BLE_ATT_MTU_MAX);
    nimble_port_freertos_init(host_task);
}
