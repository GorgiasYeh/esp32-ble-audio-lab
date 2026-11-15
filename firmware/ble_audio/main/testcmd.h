// 串口測試指令（ADR 0013）：從 USB Serial/JTAG 讀一行一行的文字指令，讓測試不用人按鍵。
// 只有接著 USB 才收得到（電池供電時沒有人會送）；指令的解析與執行在 main.c 的 device task 上。
#pragma once

typedef void (*testcmd_line_cb_t)(const char *line);

/// 建立讀取 task。每收到一行（去掉 \r\n、最長 63 字）呼叫一次 cb（在讀取 task 上）。
void testcmd_start(testcmd_line_cb_t cb);
