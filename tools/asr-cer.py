#!/usr/bin/env python3
"""用本機 whisper.cpp 辨識，算字錯率（CER）。不呼叫任何雲端服務。

用法：python3 -I tools/asr-cer.py 參考稿.txt 音檔1.wav [音檔2.wav ...]
  第二個以後的參數是 .txt 時，當作別的辨識器已經產生的結果（例如 notes-cli 的 *.apple.txt），只算 CER、不跑 whisper。
  參考稿可以是 Markdown（只取「## 正文」以下），或一般文字檔（例如原始音檔的辨識結果）。
  每個音檔先用 ffmpeg 的 dynaudnorm 拉音量（板子錄音約 -43 dBFS，太小聲 whisper 會產生幻覺），
  不加 --prompt（實測加「繁體中文逐字稿」的 prompt 在音質差時反而整段幻覺）。
環境變數 WHISPER_MODEL 可換模型（預設 ggml-large-v3-turbo.bin）。
"""
import os, re, subprocess, sys, tempfile, unicodedata

MODEL = os.environ.get("WHISPER_MODEL", os.path.expanduser("~/Developer/tools/models/whisper/ggml-large-v3-turbo.bin"))

def norm(t):
    t = unicodedata.normalize("NFKC", t).lower()
    return "".join(c for c in t if c.isalnum())  # 去掉標點、空白

def ref_text(p):
    t = open(p, encoding="utf-8").read()
    if "## 正文" in t:
        t = t.split("## 正文", 1)[1]
    return norm(t)

def edit(a, b):
    """回傳 (替換, 刪除, 插入)：a = 參考、b = 辨識結果。"""
    n, m = len(a), len(b)
    prev = [(j, 0, 0, j) for j in range(m + 1)]  # (距離, S, D, I)
    for i in range(1, n + 1):
        cur = [(i, 0, i, 0)]
        for j in range(1, m + 1):
            if a[i - 1] == b[j - 1]:
                cur.append(prev[j - 1])
                continue
            s, d, ins = prev[j - 1], prev[j], cur[j - 1]
            best = min((s[0], 0), (d[0], 1), (ins[0], 2))
            if best[1] == 0: cur.append((s[0] + 1, s[1] + 1, s[2], s[3]))
            elif best[1] == 1: cur.append((d[0] + 1, d[1], d[2] + 1, d[3]))
            else: cur.append((ins[0] + 1, ins[1], ins[2], ins[3] + 1))
        prev = cur
    return prev[m][1:]

def transcribe(wav, tmp):
    base = os.path.join(tmp, os.path.basename(wav) + ".norm")
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", wav, "-af", "dynaudnorm", "-ar", "16000", "-ac", "1",
                    base + ".wav"], check=True)
    subprocess.run(["whisper-cli", "-m", MODEL, "-l", "zh", "-nt", "-otxt", "-of", base, "-f", base + ".wav"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return open(base + ".txt", encoding="utf-8").read()

ref = ref_text(sys.argv[1])
with tempfile.TemporaryDirectory() as tmp:
    for wav in sys.argv[2:]:
        if wav.endswith(".txt"):
            hyp_raw, out = open(wav, encoding="utf-8").read(), wav
        else:
            hyp_raw = transcribe(wav, tmp)
            out = os.path.splitext(wav)[0] + ".asr.txt"
            open(out, "w", encoding="utf-8").write(hyp_raw)
        hyp = norm(hyp_raw)
        S, D, I = edit(ref, hyp)
        print(f"{os.path.basename(wav)}：CER {(S + D + I) / max(1, len(ref)) * 100:.1f}%"
              f"（參考 {len(ref)} 字、辨識 {len(hyp)} 字；替換 {S}、刪除 {D}、插入 {I}）→ {os.path.basename(out)}")
