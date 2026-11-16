#include "testcmd.h"

#include <string.h>

#include "driver/usb_serial_jtag.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "hal/usb_serial_jtag_ll.h"

// 不安裝 usb_serial_jtag 驅動：log 走 secondary console 直接寫 TX FIFO，裝驅動會搶 FIFO / 中斷。
// RX 這邊沒有人用，直接輪詢 RX FIFO（64 bytes）就夠打短指令。
// 接 USB 時每 20 ms 看一次；沒接 USB 時每 1 s 看一次，不妨礙電池供電的輕睡眠。

static testcmd_line_cb_t s_cb;

static void testcmd_task(void *arg) {
    (void)arg;
    char line[64];
    size_t n = 0;
    uint8_t buf[64];
    for (;;) {
        vTaskDelay(pdMS_TO_TICKS(usb_serial_jtag_is_connected() ? 20 : 1000));
        while (usb_serial_jtag_ll_rxfifo_data_available()) {
            uint32_t got = usb_serial_jtag_ll_read_rxfifo(buf, sizeof buf);
            for (uint32_t i = 0; i < got; i++) {
                char c = (char)buf[i];
                if (c == '\r' || c == '\n') {
                    if (n) {
                        line[n] = 0;
                        s_cb(line);
                        n = 0;
                    }
                } else if (n < sizeof line - 1) {
                    line[n++] = c;
                }
            }
        }
    }
}

void testcmd_start(testcmd_line_cb_t cb) {
    s_cb = cb;
    xTaskCreatePinnedToCore(testcmd_task, "testcmd", 3072, NULL, 3, NULL, 0);
}
