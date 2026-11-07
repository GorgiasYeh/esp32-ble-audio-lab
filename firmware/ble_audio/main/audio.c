#include "audio.h"

#include <string.h>

#include "codec_board.h"
#include "codec_init.h"
#include "encoder/impl/esp_opus_enc.h"
#include "esp_codec_dev.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TAG = "audio";

#define SAMPLE_RATE 16000
#define FRAME_SAMPLES (SAMPLE_RATE / 50)  // 20 ms = 320 samples
// 官方 08_Audio_Test 以雙聲道開啟錄音；ES8311 只有一路 ADC，取左聲道。哪一聲道有訊號待 E2 確認。
#define CAPTURE_CHANNELS 2
#define OPUS_BITRATE 24000
#define OPUS_COMPLEXITY 5  // E3 量測 CPU 後再調
#define MIC_GAIN_DB 30.0f  // codec_board 預設值；E2 依實測調整

static audio_frame_cb_t s_cb;
static esp_codec_dev_handle_t s_rec;
static void *s_enc;
static TaskHandle_t s_task;
static volatile bool s_capturing;
static uint32_t s_frames, s_max_us, s_overruns;
static uint64_t s_total_us;

static bool open_encoder(void) {
    if (s_enc) {
        esp_opus_enc_close(s_enc);
        s_enc = NULL;
    }
    esp_opus_enc_config_t cfg = ESP_OPUS_ENC_CONFIG_DEFAULT();
    cfg.sample_rate = SAMPLE_RATE;
    cfg.channel = 1;
    cfg.bits_per_sample = 16;
    cfg.bitrate = OPUS_BITRATE;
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
    ESP_LOGI(TAG, "Opus：輸入 %d bytes / frame，輸出上限 %d bytes", in_size, out_size);
    return true;
}

static void audio_task(void *arg) {
    (void)arg;
    static int16_t raw[FRAME_SAMPLES * CAPTURE_CHANNELS];
    static int16_t mono[FRAME_SAMPLES];
    static uint8_t out[512];
    for (;;) {
        if (!s_capturing) {
            ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
            if (!s_capturing) continue;
            esp_codec_dev_sample_info_t fs = {.sample_rate = SAMPLE_RATE, .channel = CAPTURE_CHANNELS,
                                              .bits_per_sample = 16};
            if (esp_codec_dev_open(s_rec, &fs) != ESP_CODEC_DEV_OK || !open_encoder()) {
                ESP_LOGE(TAG, "開始擷取失敗");
                s_capturing = false;
                continue;
            }
            esp_codec_dev_set_in_gain(s_rec, MIC_GAIN_DB);
            ESP_LOGI(TAG, "開始擷取");
        }
        // 讀 20 ms（esp_codec_dev_read 會等到資料齊）
        if (esp_codec_dev_read(s_rec, raw, sizeof raw) != ESP_CODEC_DEV_OK) {
            s_overruns++;
            continue;
        }
        if (!s_capturing) {
            esp_codec_dev_close(s_rec);
            ESP_LOGI(TAG, "停止擷取");
            continue;
        }
        for (int i = 0; i < FRAME_SAMPLES; i++) mono[i] = raw[i * CAPTURE_CHANNELS];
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
    if (init_codec(&cfg) != 0 || !(s_rec = get_record_handle())) {
        ESP_LOGE(TAG, "ES8311 初始化失敗（PA_EN 有沒有先拉低？）");
        return false;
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
