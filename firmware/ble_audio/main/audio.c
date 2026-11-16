#include "audio.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "codec_board.h"
#include "codec_init.h"
#include "decoder/impl/esp_opus_dec.h"
#include "encoder/impl/esp_opus_enc.h"
#include "esp_codec_dev.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/stream_buffer.h"
#include "freertos/task.h"
#include "esp_heap_caps.h"
#include <sys/stat.h>

static const char *TAG = "audio";

#define SAMPLE_RATE 16000
#define FRAME_SAMPLES (SAMPLE_RATE / 50)  // 20 ms = 320 samples
// 官方 08_Audio_Test 以雙聲道開啟錄音；ES8311 只有一路 ADC，取左聲道。哪一聲道有訊號待 E2 確認。
#define CAPTURE_CHANNELS 2
#define OPUS_BITRATE 24000  // 預設；串口 `bitrate` 指令可改（E3 位元率比較），下一段錄音生效
#define OPUS_COMPLEXITY 5  // E3 量測 CPU 後再調
#define MIC_GAIN_DB 30.0f  // codec_board 預設值；E2 依實測調整
#define PLAY_VOLUME 80     // 0–100（100 = ES8311 DAC 0 dB）；配合 PLAY_GAIN，實測 80 合適
#define PLAY_GAIN 8        // 只用在試聽的數位增益（×8 ≈ +18 dB），超出 int16 就截斷；錄音不受影響
#define BAF_HEADER 16

static audio_frame_cb_t s_cb;
static esp_codec_dev_handle_t s_rec, s_play;
static audio_play_done_cb_t s_play_done;
static volatile bool s_play_req, s_play_stop, s_play_paused;
static uint32_t s_play_token;
static char s_play_path[96];
static uint32_t s_play_frames;
static void *s_enc;
static TaskHandle_t s_task;
static volatile bool s_capturing;
static uint32_t s_frames, s_max_us, s_overruns;
static uint64_t s_total_us;
static volatile int s_bitrate = OPUS_BITRATE;

// ---------------------------------------------------------------- WAV 錄音（E2：與 Opus 同時寫原始 PCM）
// 音訊 task 只把 PCM 丟進 PSRAM 的 stream buffer，寫 SD 交給另一個 task，SD 偶爾卡幾百 ms 也不會讓 I2S 溢位。
#define WAV_SB_BYTES (128 * 1024)  // 約 4 秒的 16 kHz / 16-bit 單聲道
#define WAV_EV_OPEN 1u
#define WAV_EV_CLOSE 2u
static StreamBufferHandle_t s_wav_sb;
static TaskHandle_t s_wav_task;
static volatile bool s_wav_enabled;
static char s_wav_path[64];
static volatile uint32_t s_wav_dropped;  // stream buffer 滿而丟掉的 bytes
static bool s_wav_active;              // 只在音訊 task 上讀寫：這段錄音有沒有寫 WAV

static void wav_header(uint8_t *h, uint32_t data_bytes) {
    const uint32_t rate = SAMPLE_RATE, byte_rate = SAMPLE_RATE * 2, riff = 36 + data_bytes, fmt_len = 16;
    const uint16_t pcm = 1, ch = 1, align = 2, bits = 16;
    memcpy(h, "RIFF", 4); memcpy(h + 4, &riff, 4); memcpy(h + 8, "WAVEfmt ", 8);
    memcpy(h + 16, &fmt_len, 4); memcpy(h + 20, &pcm, 2); memcpy(h + 22, &ch, 2); memcpy(h + 24, &rate, 4);
    memcpy(h + 28, &byte_rate, 4); memcpy(h + 32, &align, 2); memcpy(h + 34, &bits, 2);
    memcpy(h + 36, "data", 4); memcpy(h + 40, &data_bytes, 4);
}

static void wav_task(void *arg) {
    (void)arg;
    static uint8_t chunk[4096];
    FILE *f = NULL;
    uint32_t written = 0;
    for (;;) {
        uint32_t ev = 0;
        xTaskNotifyWait(0, UINT32_MAX, &ev, f ? pdMS_TO_TICKS(100) : portMAX_DELAY);
        if (ev & WAV_EV_OPEN) {
            if (f) fclose(f);
            mkdir("/sdcard/wav", 0777);
            f = fopen(s_wav_path, "wb");
            written = 0;
            s_wav_dropped = 0;
            uint8_t h[44];
            wav_header(h, 0);
            if (f) fwrite(h, 1, sizeof h, f);
            ESP_LOGI(TAG, "WAV 開始：%s%s", s_wav_path, f ? "" : "（開檔失敗）");
        }
        size_t n;
        while ((n = xStreamBufferReceive(s_wav_sb, chunk, sizeof chunk, 0)) > 0) {
            if (f && fwrite(chunk, 1, n, f) == n) written += n;
        }
        if ((ev & WAV_EV_CLOSE) && f) {
            uint8_t h[44];
            wav_header(h, written);
            fseek(f, 0, SEEK_SET);
            fwrite(h, 1, sizeof h, f);
            fclose(f);
            f = NULL;
            ESP_LOGI(TAG, "WAV 結束：%s，%u bytes（%.1f s），溢出丟掉 %u bytes", s_wav_path, (unsigned)written,
                     written / (SAMPLE_RATE * 2.0), (unsigned)s_wav_dropped);
        }
    }
}

void audio_set_wav(bool on) { s_wav_enabled = on; }
bool audio_wav_enabled(void) { return s_wav_enabled; }

void audio_set_next_session(uint32_t session) {
    snprintf(s_wav_path, sizeof s_wav_path, "/sdcard/wav/S%lu.wav", (unsigned long)session);
}

void audio_set_bitrate(int bps) { s_bitrate = bps; }
int audio_bitrate(void) { return s_bitrate; }

static bool open_encoder(void) {
    if (s_enc) {
        esp_opus_enc_close(s_enc);
        s_enc = NULL;
    }
    esp_opus_enc_config_t cfg = ESP_OPUS_ENC_CONFIG_DEFAULT();
    cfg.sample_rate = SAMPLE_RATE;
    cfg.channel = 1;
    cfg.bits_per_sample = 16;
    cfg.bitrate = s_bitrate;
    cfg.frame_duration = ESP_OPUS_ENC_FRAME_DURATION_20_MS;
    cfg.application_mode = ESP_OPUS_ENC_APPLICATION_VOIP;
    cfg.complexity = OPUS_COMPLEXITY;
    cfg.enable_fec = false;
    cfg.enable_dtx = false;  // DTX 會產生極短的 frame；協定要求每 20 ms 都有一個 frame
    cfg.enable_vbr = true;
    if (esp_opus_enc_open(&cfg, sizeof cfg, &s_enc) != ESP_AUDIO_ERR_OK) {
        ESP_LOGE(TAG, "Opus 編碼器開啟失敗");
        return false;
    }
    int in_size = 0, out_size = 0;
    esp_opus_enc_get_frame_size(s_enc, &in_size, &out_size);
    ESP_LOGI(TAG, "Opus：%d bps、輸入 %d bytes / frame，輸出上限 %d bytes", s_bitrate, in_size, out_size);
    return true;
}

// ---------------------------------------------------------------- 試聽（ADR 0010）

/// 在音訊 task 上執行，播完才回來。輸出照官方 08_Audio_Test：16 kHz 雙聲道（單聲道複製到左右）。
/// 功放（GPIO46）由 codec_board 的 pa 設定在 open / close 時開關。
static void play_file(void) {
    s_play_req = false;
    s_play_stop = false;
    s_play_paused = false;
    uint32_t token = s_play_token;
    static uint8_t frame[256];
    static int16_t mono[FRAME_SAMPLES * 3];  // 解碼輸出留餘裕
    static int16_t stereo[FRAME_SAMPLES * 3 * 2];
    void *dec = NULL;
    bool opened = false, finished = false;
    uint32_t played = 0, clipped = 0, total = 0;
    int peak = 0;  // 放大前的峰值，用來調 PLAY_GAIN

    FILE *f = fopen(s_play_path, "rb");
    esp_opus_dec_cfg_t dc = ESP_OPUS_DEC_CONFIG_DEFAULT();
    dc.sample_rate = SAMPLE_RATE;
    dc.channel = 1;
    dc.frame_duration = ESP_OPUS_DEC_FRAME_DURATION_20_MS;
    esp_codec_dev_sample_info_t fs = {.sample_rate = SAMPLE_RATE, .channel = 2, .bits_per_sample = 16};
    if (!f || fseek(f, BAF_HEADER, SEEK_SET) != 0 || esp_opus_dec_open(&dc, sizeof dc, &dec) != ESP_AUDIO_ERR_OK) {
        ESP_LOGE(TAG, "試聽：打不開 %s 或解碼器", s_play_path);
        goto done;
    }
    if (esp_codec_dev_open(s_play, &fs) != ESP_CODEC_DEV_OK) {
        ESP_LOGE(TAG, "試聽：開啟播放失敗");
        goto done;
    }
    opened = true;
    esp_codec_dev_set_out_vol(s_play, PLAY_VOLUME);
    ESP_LOGI(TAG, "試聽開始：%s（%u frames）", s_play_path, (unsigned)s_play_frames);

    while (!s_play_stop && !s_play_req && !s_capturing && played < s_play_frames) {  // 新的請求取代舊的
        if (s_play_paused) {
            memset(stereo, 0, FRAME_SAMPLES * 2 * sizeof(int16_t));
            esp_codec_dev_write(s_play, stereo, FRAME_SAMPLES * 2 * sizeof(int16_t));  // 20 ms 靜音，也當作等待
            continue;
        }
        int len = fgetc(f);
        if (len == EOF || fread(frame, 1, (size_t)len, f) != (size_t)len) break;
        esp_audio_dec_in_raw_t in = {.buffer = frame, .len = (uint32_t)len};
        esp_audio_dec_out_frame_t o = {.buffer = (uint8_t *)mono, .len = sizeof mono};
        esp_audio_dec_info_t info;
        if (esp_opus_dec_decode(dec, &in, &o, &info) != ESP_AUDIO_ERR_OK) {
            ESP_LOGW(TAG, "試聽：frame %u 解碼失敗", (unsigned)played);
            break;
        }
        uint32_t n = o.decoded_size / sizeof(int16_t);
        for (uint32_t i = 0; i < n; i++) {
            int v = mono[i];
            if (abs(v) > peak) peak = abs(v);
            v *= PLAY_GAIN;
            if (v > INT16_MAX) v = INT16_MAX, clipped++;
            else if (v < INT16_MIN) v = INT16_MIN, clipped++;
            stereo[2 * i] = stereo[2 * i + 1] = (int16_t)v;
        }
        total += n;
        esp_codec_dev_write(s_play, stereo, (int)(n * 2 * sizeof(int16_t)));  // 會等 I2S 有空間，自然以 20 ms 節奏前進
        played++;
    }
    finished = !s_play_stop && !s_play_req;
    ESP_LOGI(TAG, "試聽%s：%u / %u frames；原始峰值 %d（%.1f dBFS），增益 ×%d，截斷 %u / %u 個樣本", finished ? "結束" : "停止",
             (unsigned)played, (unsigned)s_play_frames, peak, peak ? 20.0 * log10(peak / 32768.0) : -99.0, PLAY_GAIN,
             (unsigned)clipped, (unsigned)total);
done:
    if (opened) esp_codec_dev_close(s_play);
    if (dec) esp_opus_dec_close(dec);
    if (f) fclose(f);
    // 播完或失敗都要讓裝置回待機；被停止或被新的請求取代則不通知
    if (!s_play_stop && !s_play_req && s_play_done) s_play_done(token);
}

void audio_set_play_done(audio_play_done_cb_t cb) { s_play_done = cb; }

bool audio_play_start(const char *path, uint32_t frames, uint32_t token) {
    if (s_capturing || !s_play || strlen(path) >= sizeof s_play_path) return false;
    // 舊的那段還在播：s_play_req 讓它的迴圈結束，play_file 回來後 audio task 會看到新的請求
    s_play_req = false;
    strcpy(s_play_path, path);
    s_play_frames = frames;
    s_play_token = token;
    s_play_stop = false;
    s_play_req = true;
    xTaskNotifyGive(s_task);
    return true;
}

void audio_play_stop(void) {
    s_play_req = false;
    s_play_stop = true;
}

void audio_play_pause(bool paused) { s_play_paused = paused; }

// ---------------------------------------------------------------- 收音

static void audio_task(void *arg) {
    (void)arg;
    static int16_t raw[FRAME_SAMPLES * CAPTURE_CHANNELS];
    static int16_t mono[FRAME_SAMPLES];
    static uint8_t out[512];
    bool rec_open = false;
    for (;;) {
        if (!s_capturing && rec_open) {
            // 停止：不論停止旗標是在讀取中還是編碼中被設的，都在這裡統一收尾（之前只在讀完後檢查，
            // 停止剛好落在 7.5 ms 的編碼期間就會跳過關檔，WAV 沒有結束；2026-11-15 實測）
            esp_codec_dev_close(s_rec);
            if (s_wav_active) xTaskNotify(s_wav_task, WAV_EV_CLOSE, eSetBits);
            s_wav_active = false;
            rec_open = false;
            ESP_LOGI(TAG, "停止擷取");
        }
        if (!s_capturing) {
            if (!s_play_req) ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
            if (s_play_req && !s_capturing) {
                play_file();
                continue;
            }
            if (!s_capturing) continue;
            esp_codec_dev_sample_info_t fs = {.sample_rate = SAMPLE_RATE, .channel = CAPTURE_CHANNELS,
                                              .bits_per_sample = 16};
            if (esp_codec_dev_open(s_rec, &fs) != ESP_CODEC_DEV_OK || !open_encoder()) {
                ESP_LOGE(TAG, "開始擷取失敗");
                s_capturing = false;
                continue;
            }
            esp_codec_dev_set_in_gain(s_rec, MIC_GAIN_DB);
            rec_open = true;
            s_wav_active = s_wav_enabled && s_wav_sb && s_wav_path[0];
            if (s_wav_active) {
                xStreamBufferReset(s_wav_sb);
                xTaskNotify(s_wav_task, WAV_EV_OPEN, eSetBits);
            }
            ESP_LOGI(TAG, "開始擷取%s", s_wav_active ? "（同時寫 WAV）" : "");
        }
        // 讀 20 ms（esp_codec_dev_read 會等到資料齊）
        if (esp_codec_dev_read(s_rec, raw, sizeof raw) != ESP_CODEC_DEV_OK) {
            s_overruns++;
            continue;
        }
        if (!s_capturing) continue;  // 停止後讀到的這 20 ms 不要；回到迴圈開頭收尾
        for (int i = 0; i < FRAME_SAMPLES; i++) mono[i] = raw[i * CAPTURE_CHANNELS];
        if (s_wav_active) {
            size_t put = xStreamBufferSend(s_wav_sb, mono, sizeof mono, 0);
            if (put < sizeof mono) s_wav_dropped += sizeof mono - put;
        }
        esp_audio_enc_in_frame_t in = {.buffer = (uint8_t *)mono, .len = sizeof mono};
        esp_audio_enc_out_frame_t o = {.buffer = out, .len = sizeof out};
        int64_t t0 = esp_timer_get_time();
        esp_audio_err_t err = esp_opus_enc_process(s_enc, &in, &o);
        uint32_t us = (uint32_t)(esp_timer_get_time() - t0);
        if (err != ESP_AUDIO_ERR_OK || o.encoded_bytes == 0 || o.encoded_bytes > 255) {
            ESP_LOGW(TAG, "編碼失敗 err=%d bytes=%u", err, (unsigned)o.encoded_bytes);
            continue;
        }
        s_frames++;
        s_total_us += us;
        if (us > s_max_us) s_max_us = us;
        s_cb(out, o.encoded_bytes);
    }
}

bool audio_init(audio_frame_cb_t cb) {
    s_cb = cb;
    // 與官方 08_Audio_Test/components/audio_bsp/audio_bsp.c 相同：腳位來自 codec_board/board_cfg.txt
    set_codec_board_type("S3_ePaper_1_54");
    codec_init_cfg_t cfg = {
        .in_mode = CODEC_I2S_MODE_STD,
        .out_mode = CODEC_I2S_MODE_STD,
        .in_use_tdm = false,
        .reuse_dev = false,
    };
    if (init_codec(&cfg) != 0 || !(s_rec = get_record_handle()) || !(s_play = get_playback_handle())) {
        ESP_LOGE(TAG, "ES8311 初始化失敗（PA_EN 有沒有先拉低？）");
        return false;
    }
    s_wav_sb = xStreamBufferCreateWithCaps(WAV_SB_BYTES, 1, MALLOC_CAP_SPIRAM);
    if (!s_wav_sb || xTaskCreatePinnedToCore(wav_task, "wav", 4096, NULL, 4, &s_wav_task, 0) != pdPASS) {
        ESP_LOGE(TAG, "WAV 寫檔 task 建立失敗（WAV 模式不可用）");
        s_wav_sb = NULL;
    }
    // Opus 編碼需要較大的 stack；放在 core 1，BLE 在 core 0
    return xTaskCreatePinnedToCore(audio_task, "audio", 32 * 1024, NULL, 6, &s_task, 1) == pdPASS;
}

void audio_set_capturing(bool on) {
    s_capturing = on;
    if (on && s_task) xTaskNotifyGive(s_task);
}

void audio_stats(uint32_t *frames, uint32_t *max_us, uint32_t *avg_us, uint32_t *overruns) {
    *frames = s_frames;
    *max_us = s_max_us;
    *avg_us = s_frames ? (uint32_t)(s_total_us / s_frames) : 0;
    *overruns = s_overruns;
}
