// 收音：ES8311（官方 codec_board 元件）→ 16 kHz 單聲道 → Opus 20 ms frame（esp_audio_codec）。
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
void audio_stats(uint32_t *frames, uint32_t *max_us, uint32_t *avg_us, uint32_t *overruns);
