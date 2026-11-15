// 收音：ES8311（官方 codec_board 元件）→ 16 kHz 單聲道 → Opus 20 ms frame（esp_audio_codec）。
// 試聽（ADR 0010）：.baf → Opus 解碼 → ES8311 → 喇叭。收音與試聽不會同時進行（bap_device 保證）。
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// 每編好一個 Opus frame 呼叫一次（在音訊 task 上；len 1–255）。
typedef void (*audio_frame_cb_t)(const uint8_t *frame, size_t len);

bool audio_init(audio_frame_cb_t cb);
/// 開始 / 停止擷取。開始時重設編碼器，讓每段錄音從乾淨的狀態開始。
void audio_set_capturing(bool on);
/// 統計（E3 量測用）：已編碼 frame 數、編碼耗時的最大值與平均（µs）、讀取逾時次數。
/// 試聽播完（讀到檔尾或解碼錯誤；被 audio_play_stop 停掉不會呼叫）。在音訊 task 上呼叫。
/// token 是 audio_play_start 傳入的值，讓呼叫端分辨是哪一次播放播完（換段時舊的可能剛好也播完）。
typedef void (*audio_play_done_cb_t)(uint32_t token);
void audio_set_play_done(audio_play_done_cb_t cb);
/// 開始試聽 path（.baf）的前 frames 個 frame。只複製路徑、交給音訊 task；收音中回 false。
/// 播放中再呼叫 = 換段（舊的立刻停、不回報播完）。
bool audio_play_start(const char *path, uint32_t frames, uint32_t token);
void audio_play_stop(void);
/// 暫停時持續送靜音（I2S 沒資料會重複最後一個 DMA buffer，喇叭會嗡嗡響）。
void audio_play_pause(bool paused);
void audio_stats(uint32_t *frames, uint32_t *max_us, uint32_t *avg_us, uint32_t *overruns);

/// 串口測試指令用（只影響下一段錄音）：Opus 位元率（bps）。
void audio_set_bitrate(int bps);
int audio_bitrate(void);
/// E2 WAV 模式：開著時每段錄音另外寫 /sdcard/wav/S<session>.wav（16 kHz / 16-bit / 單聲道，未壓縮）。
void audio_set_wav(bool on);
bool audio_wav_enabled(void);
/// 開始擷取前告訴音訊層這段的 session 編號（WAV 檔名用）。
void audio_set_next_session(uint32_t session);
