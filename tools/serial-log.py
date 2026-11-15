#!/usr/bin/env python3
"""讀 ESP32 USB Serial/JTAG 的 log 寫到檔案，並把 FIFO 收到的每一行轉送給板子（串口測試指令，ADR 0013）。

用法：python3 -I tools/serial-log.py --port /dev/cu.usbmodem101 --log recordings/x.log [--fifo /tmp/x.cmd] [--seconds N]
      之後 echo "rec start" > /tmp/x.cmd
開埠時不改 DTR / RTS（維持預設兩個都 assert）。先把 DTR 放掉、RTS 還在的瞬間 = USB Serial/JTAG 的重置訊號，
板子會重開機（2026-11-15 實測：設 dtr=False、rts=False 再開埠，每次都 USB_UART_CHIP_RESET）。板子 deep sleep 或重開時埠會消失，會自動重連。
"""
import argparse, os, sys, time, select
import serial

ap = argparse.ArgumentParser()
ap.add_argument("--port", required=True)
ap.add_argument("--log", required=True)
ap.add_argument("--fifo")
ap.add_argument("--seconds", type=float, default=0)
a = ap.parse_args()

if a.fifo and not os.path.exists(a.fifo):
    os.mkfifo(a.fifo)
fifo = os.open(a.fifo, os.O_RDONLY | os.O_NONBLOCK) if a.fifo else None
out = open(a.log, "a", buffering=1)
end = time.time() + a.seconds if a.seconds else None
ser, buf, pending = None, b"", b""

def stamp(line):
    out.write(time.strftime("%H:%M:%S ") + line + "\n")

while end is None or time.time() < end:
    if ser is None:
        try:
            ser = serial.Serial()
            ser.port, ser.baudrate, ser.timeout = a.port, 115200, 0.05
            ser.open()
            stamp("## 已連上 " + a.port)
        except Exception:
            ser = None
            time.sleep(0.5)
            continue
    try:
        data = ser.read(4096)
    except Exception:
        stamp("## 埠消失")
        ser = None
        continue
    buf += data
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        stamp(line.decode("utf-8", "replace").rstrip("\r"))
    if fifo is not None:
        try:
            chunk = os.read(fifo, 1024)
        except BlockingIOError:
            chunk = b""
        if chunk:
            pending += chunk
        elif chunk == b"" and pending == b"":
            pass
        while b"\n" in pending:
            cmd, pending = pending.split(b"\n", 1)
            stamp(">> " + cmd.decode())
            try:
                ser.write(cmd + b"\n")
            except Exception:
                stamp("## 送不出去")
out.close()
