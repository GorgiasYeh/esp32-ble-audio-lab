// NimBLE GATT server：協定 v0.2 的 Audio / Control / Status / File（docs/research/ble-gatt.md）。
// 收到的東西都轉成回呼（在 NimBLE host task 上），由 main.c 丟進裝置 task 的佇列。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    void (*control)(const uint8_t *data, size_t len);
    /// App 訂閱 / 取消訂閱 Status（App 連上後三個 characteristic 都會訂閱；以 Status 為準）。
    void (*subscribed)(bool on);
    void (*mtu)(uint16_t mtu);
    /// 數字比對配對（ADR 0012）：顯示 6 位數，之後必須呼叫 ble_pairing_reply() 一次。
    void (*pairing_request)(uint32_t code);
    /// 配對結束（成功 = 已加密且經過 MITM 認證）。只在有 pairing_request 之後才會呼叫。
    void (*pairing_done)(bool ok);
    /// 綁定在 BLE 層改變了（unpair 完成）：裝置邏輯要重新讀 ble_bond_count()。
    void (*bonds_changed)(void);
} ble_callbacks_t;

/// device_name：完整名稱（含短 ID，例如 BLEAudio-6A75）；short_id 目前只用在名稱（廣播不帶 manufacturer data，ADR 0012）。
void ble_start(const char *device_name, uint16_t short_id, const ble_callbacks_t *cb);
/// notify；傳送佇列（mbuf）不夠時回 false（背壓）。
bool ble_notify_audio(const uint8_t *data, size_t len);
bool ble_notify_file(const uint8_t *data, size_t len);
/// Status 必須送達：mbuf 不夠時重試一小段時間。
void ble_notify_status(const uint8_t *data, size_t len);
/// Status 的 Read 值（裝置 task 更新快照）。
void ble_set_status_value(const uint8_t *data, size_t len);
uint16_t ble_mtu(void);
/// 待機省電（ADR 0011）：放慢連線間隔（加 latency）；離開待機時換回快速。可在任何 task 呼叫。
void ble_set_low_power(bool on);
/// 回覆數字比對（使用者在裝置上確認 / 取消）。可在任何 task 呼叫。
void ble_pairing_reply(bool accept);
/// 已綁定的手機數。
int ble_bond_count(void);
/// 在 log 列出已綁定的手機（identity address）。
void ble_bonds_log(void);
/// 清除全部綁定（重置）；目前的連線會斷開。
void ble_bonds_clear(void);
/// unpair 指令：約 0.3 s 後（讓回應先送出）刪除使用中手機的綁定並斷線，完成後呼叫 bonds_changed。
void ble_unpair_current(void);
/// 是否接受新的配對（出廠或配對模式），以及是否已有綁定（廣播旗標）。
void ble_set_pairable(bool pairable, bool has_bonds);
