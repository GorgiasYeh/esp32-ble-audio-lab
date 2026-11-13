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
} ble_callbacks_t;

void ble_start(const char *device_name, const ble_callbacks_t *cb);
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
