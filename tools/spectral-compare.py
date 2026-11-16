#!/usr/bin/env python3
"""參考 WAV（板子 SD 的原始 PCM）vs. Opus 解碼 WAV：對齊後算對數頻譜距離（LSD，dB，越小越接近）。
16 kHz 的 Opus 主要走 SILK（保留聽感、不保留波形），波形 SNR 參考價值低，所以改看頻譜。
用法：python3 tools/spectral-compare.py 參考.wav 待測.wav（需要 numpy）
"""
import sys
import numpy as np

def load(p):
    b = open(p, "rb").read()
    i = 12
    while i + 8 <= len(b):
        n = int.from_bytes(b[i + 4:i + 8], "little")
        if b[i:i + 4] == b"data":
            d = b[i + 8:(i + 8 + n) if n else len(b)]
            return np.frombuffer(d[:len(d) // 2 * 2], dtype="<i2").astype(np.float64) / 32768
        i += 8 + n
    raise SystemExit("no data chunk: " + p)

a, b = load(sys.argv[1]), load(sys.argv[2])
w0, wn = 16000 * 20, 16000 * 10
lags = range(-4000, 4001)
lag = max(lags, key=lambda L: float(np.dot(a[w0:w0 + wn], b[w0 + L:w0 + L + wn])) if w0 + L >= 0 else -1e9)
s, e = max(0, -lag), min(len(a), len(b) - lag)
ra, rb = a[s:e], b[s + lag:e + lag]
N, H = 512, 320
win = np.hanning(N)
fr = (len(ra) - N) // H
A = np.array([np.abs(np.fft.rfft(win * ra[i * H:i * H + N])) ** 2 for i in range(fr)]) + 1e-10
B = np.array([np.abs(np.fft.rfft(win * rb[i * H:i * H + N])) ** 2 for i in range(fr)]) + 1e-10
energy = 10 * np.log10(A.sum(1))
voiced = energy > energy.max() - 40  # 最大值往下 40 dB 內才算有聲
D = 10 * np.log10(A[voiced]) - 10 * np.log10(B[voiced])
f = np.fft.rfftfreq(N, 1 / 16000)
lo, hi = f < 4000, (f >= 4000) & (f < 7800)
lsd = lambda m: float(np.mean(np.sqrt(np.mean(D[:, m] ** 2, axis=1))))
print(f"延遲 {lag} samples、{voiced.sum()} / {fr} 段有聲、LSD 全頻 {lsd(f < 7800):.2f} dB、"
      f"0–4 kHz {lsd(lo):.2f} dB、4–7.8 kHz {lsd(hi):.2f} dB、"
      f"4–7.8 kHz 能量差 {10*np.log10(B[voiced][:, hi].sum()/A[voiced][:, hi].sum()):+.1f} dB")
