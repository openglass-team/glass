// ============================================================
// voice_module — AI 语音对话 (移植自 AI-voice-chat 仓库)
// 保持仓库原实现: audio_pipeline.ino (环形缓冲 + audioTask) +
// mic_forward.ino (I2S0 麦克风转发 TCP 8082) + bone_speaker (I2S1)
// ============================================================
#include "voice_module.h"
#include "mode_manager.h"
#include "config.h"
#include "bone_speaker.h"
#include "serial_log.h"
#include <Arduino.h>
#include <WiFi.h>
#include "driver/i2s.h"
#include <stdlib.h>
#include <string.h>

// ======================== TCP 服务器 (AI-voice-chat 端口) ========================
static WiFiServer micServer(TCP_PORT_MIC);   // ESP32 → App: 麦克风 PCM 上行
static WiFiServer spkServer(TCP_PORT_SPK);   // App → ESP32: TTS PCM 下行
static WiFiClient micClient;
static WiFiClient spkClient;
static uint32_t s_micTxFrames = 0;   // 8082 推流帧数 (5s 统计, 预期 50 f/s)

// ======================== 环形缓冲 (PSRAM, AI-voice-chat 原设计) ========================
static int16_t* s_buf = nullptr;
static volatile size_t s_w = 0;
static volatile size_t s_r = 0;
static volatile size_t s_underrun = 0;
static volatile size_t s_overflow = 0;

static size_t buf_avail_read(void) {
    if (s_w >= s_r) return s_w - s_r;
    return AUDIO_RING_SIZE - s_r + s_w;
}

static void audio_push(const uint8_t* data, size_t len) {
    size_t samples = len / 2;
    const int16_t* in = (const int16_t*)data;
    for (size_t i = 0; i < samples; i++) {
        size_t next = (s_w + 1) % AUDIO_RING_SIZE;
        if (next == s_r) { s_overflow++; break; }
        s_buf[s_w] = in[i];
        s_w = next;
    }
}

static size_t audio_pop(int16_t* out, size_t max_count) {
    size_t n = 0;
    while (n < max_count && s_r != s_w) {
        out[n++] = s_buf[s_r];
        s_r = (s_r + 1) % AUDIO_RING_SIZE;
    }
    if (n == 0) s_underrun++;
    return n;
}

static BoneSpeaker s_speaker;

// ======================== 喇叭播放任务 (AI-voice-chat audioTask) ========================

void audio_out_task(void* param) {
    (void)param;
    const int chunk_samples = 512;
    int16_t* chunk = (int16_t*)malloc(chunk_samples * sizeof(int16_t));
    if (!chunk) { vTaskDelete(NULL); return; }

    for (;;) {
        if (!module_is_enabled(MODULE_VOICE) || !s_speaker.ready()) {
            vTaskDelay(pdMS_TO_TICKS(20));
            continue;
        }
        size_t n = audio_pop(chunk, chunk_samples);
        if (n < (size_t)chunk_samples)
            memset(chunk + n, 0, (chunk_samples - n) * sizeof(int16_t));
        s_speaker.write(chunk, chunk_samples);
        // 无数据时短暂让出, 避免空转占满 CPU
        if (n == 0) vTaskDelay(pdMS_TO_TICKS(2));
    }
}

// ======================== 麦克风上行增益 (mem 仓库 applyGain 风格, 2x) ========================
static void mic_boost(int16_t* buf, size_t samples) {
    if (PCM_GAIN == 1) return;
    for (size_t i = 0; i < samples; i++) {
        int32_t v = (int32_t)buf[i] * PCM_GAIN;
        if (v > 32767) v = 32767;
        else if (v < -32768) v = -32768;
        buf[i] = (int16_t)v;
    }
}

// ======================== 语音任务 ========================

void voice_task(void* param) {
    (void)param;
    uint8_t id = MODULE_VOICE;

    // 环形缓冲 (PSRAM)
    s_buf = (int16_t*)ps_malloc(AUDIO_RING_SIZE * sizeof(int16_t));
    if (!s_buf) {
        LOGLN("[VOICE] ring buffer PSRAM alloc FAIL");
        module_set_state(id, MOD_STATE_ERROR);
        for (;;) vTaskDelay(pdMS_TO_TICKS(1000));   // 资源缺失, 任务停摆
    }
    memset((void*)s_buf, 0, AUDIO_RING_SIZE * sizeof(int16_t));

    for (;;) {
        // 非阻塞事件检查: 原 50ms 阻塞会把推流节奏拖成 ~55ms/帧
        // (实测 mic tx 仅 19 f/s, 预期 50) — 采样节奏由 i2s_read 决定
        EventBits_t bits = module_wait_event(id, 0);
        bool enabled = module_is_enabled(id);

        // ---- 停用: 清理 TCP + 喇叭 ----
        if ((bits & MOD_EVT_DISABLE) || !enabled) {
            if (micClient) micClient.stop();
            if (spkClient) spkClient.stop();
            micServer.stop();
            spkServer.stop();
            if (s_speaker.ready()) {
                s_speaker.mute();
                s_speaker.end();
            }
            s_w = s_r = 0;
            module_set_state(id, MOD_STATE_STOPPED);
            vTaskDelay(pdMS_TO_TICKS(50));
            continue;
        }

        // ---- 激活: 初始化喇叭 + TCP 服务器 ----
        if (bits & MOD_EVT_ENABLE) {
            // 提前清 I2S0 DMA 残留(会议刚停时可能有最后几十 ms 音频),
            // 放在所有初始化之前, 排除对后续 TCP begin 的干扰
            i2s_zero_dma_buffer(I2S_NUM_0);
            LOGLN("[VOICE] init speaker...");
            BoneSpeaker::Config spk_cfg;
            spk_cfg.bclk_pin       = SPK_BCLK_PIN;
            spk_cfg.lrc_pin        = SPK_LRC_PIN;
            spk_cfg.din_pin        = SPK_DIN_PIN;
            spk_cfg.sample_rate    = SPK_SAMPLE_RATE;
            spk_cfg.bits_per_sample = 16;
            spk_cfg.buffer_count   = SPK_BUFFER_COUNT;
            spk_cfg.buffer_samples = SPK_BUFFER_SAMPLES;

            if (s_speaker.begin(spk_cfg)) {
                s_speaker.unmute();
                s_speaker.tone(1000, 100);
                LOGLN("[VOICE] Speaker OK (I2S1)");
            } else {
                LOGLN("[VOICE] Speaker FAIL");
            }
            LOGLN("[VOICE] begin servers 8082/8083...");
            micServer.begin();
            spkServer.begin();
            LOGLN("[VOICE] TCP mic :8082 | spk :8083 started");
            module_set_state(id, MOD_STATE_RUNNING);
        }

        // ---- TCP 8082 麦克风上行 (mic_forward.ino 逻辑) ----
        if (!micClient || !micClient.connected()) {
            if (micClient) micClient.stop();
            WiFiClient c = micServer.available();
            if (c) {
                micClient = c;
                LOGLN("[VOICE] mic client connected (8082)");
            }
        } else {
            static int16_t buf[FRAME_SAMPLES];
            size_t bytes_read = 0;
            // 20ms 读, 超时 50ms 更稳 (采样节奏由 i2s_read 决定)
            esp_err_t err = i2s_read(I2S_NUM_0, (void*)buf, FRAME_BYTES,
                                     &bytes_read, pdMS_TO_TICKS(50));
            if (err == ESP_OK && bytes_read > 0) {
                mic_boost(buf, bytes_read / sizeof(int16_t));
                micClient.write((uint8_t*)buf, bytes_read);
                s_micTxFrames++;
            }
        }

        // ---- 8082 推流统计 (5s, 预期 50 f/s) ----
        static uint32_t lastMicStat = 0;
        uint32_t now = millis();
        if (now - lastMicStat >= 5000) {
            lastMicStat = now;
            LOGF("[VOICE] mic tx %u f/s\n", s_micTxFrames / 5);
            s_micTxFrames = 0;
        }

        // ---- TCP 8083 喇叭下行 (audio_pipeline.ino 逻辑) ----
        if (!spkClient || !spkClient.connected()) {
            if (spkClient) spkClient.stop();
            WiFiClient c = spkServer.available();
            if (c) {
                spkClient = c;
                LOGLN("[VOICE] speaker client connected (8083)");
            }
        } else {
            int avail = spkClient.available();
            if (avail > 0) {
                uint8_t buf[640];
                if ((size_t)avail > sizeof(buf)) avail = sizeof(buf);
                int r = spkClient.read(buf, avail);
                if (r > 0) audio_push(buf, (size_t)r);
            }
        }

        // 循环尾部无 delay: 采样节奏由 i2s_read 决定 (20ms/帧 → 50 f/s)
        // 停用分支已有 50ms delay 防空转
    }
}

// ======================== 创建任务 ========================

void voice_module_create_task(void) {
    module_t* m = module_get(MODULE_VOICE);
    if (m) {
        m->stack_words = STACK_VOICE;
        xTaskCreatePinnedToCore(voice_task, "voiceTask", STACK_VOICE, NULL,
                                PRIO_VOICE, &m->task, 0);
        xTaskCreatePinnedToCore(audio_out_task, "audioOut", STACK_AUDIO_OUT, NULL,
                                PRIO_AUDIO_OUT, NULL, 1);
        LOGF("[VOICE] tasks created (main %uB, audioOut %uB)\n",
             STACK_VOICE * 4, STACK_AUDIO_OUT * 4);
    }
}
