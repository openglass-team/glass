// ============================================================
// mem_module — 会议记录 (移植自 mem 仓库 qwen_realtime_arduino.ino)
// 保持原仓库架构: WSS 直连 + 队列 + 互斥锁; 仅将 setup/loop
// 改造为 FreeRTOS 任务 + 模块事件组启停。
// ============================================================
#include "mem_module.h"
#include "mode_manager.h"
#include "app_control.h"
#include "config.h"
#include "serial_log.h"
#include <Arduino.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include "driver/i2s.h"
#include "mbedtls/base64.h"
#include <string.h>

// ======================== 全局状态 (mem 仓库原样) ========================
static WiFiClientSecure wss;
static volatile bool wsConnected  = false;   // 跨任务共享 (memTask/wsRxTask/wsConnTask)
static bool sessionReady = false;
static QueueHandle_t resultQueue = NULL;
static SemaphoreHandle_t wssMutex = NULL;

enum {
    RESULT_ASR_DELTA = 0,
    RESULT_ASR_FINAL = 1,
    RESULT_TRANS_DELTA = 2,
    RESULT_TRANS_FINAL = 3,
};
typedef struct { char text[256]; uint8_t type; } asrResult_t;

static i2s_port_t i2sNum = I2S_NUM_0;

// ======================== 会议文字输出 ========================
static WiFiServer meetServer(TCP_PORT_MEETING);
static WiFiClient meetClient;
static uint32_t meetingStartMs = 0;

// ======================== delta 累积缓冲 (串口实时预览) ========================
// Qwen 流式 delta 可能按任意字节边界切块 (中文多字节字符会被切开),
// 逐块直接打印会导致一行内多个 [TRANS] 前缀、UTF-8 乱码。
// 策略: delta 只打印预览文本 (首次打前缀), final 到达时输出完整行。
static char asrDeltaBuf[512];
static size_t asrDeltaLen = 0;
static char transDeltaBuf[512];
static size_t transDeltaLen = 0;

// ======================== 音频发送队列 (采样/发送分离) ========================
// memTask 只负责 I2S 采样入队; 发送由独立 wsTxTask 完成。
// 旧实现采样与 WSS 发送同任务, 网络阻塞时会拖慢采样循环,
// DMA 缓冲溢出丢帧 → VAD 误判静音提前切段 → 识别卡顿/只识别出一句。
#define AUDIO_Q_LEN 8            // 8 帧 = 160ms 缓冲
static QueueHandle_t audioQueue = NULL;
static uint32_t s_audioSent = 0;    // 已发送帧数 (5s 统计)
static uint32_t s_audioSampled = 0; // 已采样帧数 (5s 统计)
static uint32_t s_audioDropped = 0; // 丢弃帧数 (5s 统计)

static void printDelta(const char* tag, char* buf, size_t* len, const char* text) {
    size_t tl = strlen(text);
    if (tl == 0) return;
    if (*len + tl >= 512) *len = 0;   // 缓冲溢出重置, 下一块重新打前缀
    LOG_BEGIN();
    if (*len == 0) Serial.print(tag);
    Serial.print(text);
    LOG_END();
    memcpy(buf + *len, text, tl);
    *len += tl;
}

static void meeting_time_str(char* out, size_t n) {
    uint32_t elapsed = (millis() - meetingStartMs) / 1000;
    snprintf(out, n, "%02u:%02u", (unsigned)(elapsed / 60), (unsigned)(elapsed % 60));
}

static void add_record(const char* prefix, const char* text) {
    char ts[16], line[320];
    meeting_time_str(ts, sizeof(ts));
    snprintf(line, sizeof(line), "[%s] %s%s", ts, prefix, text);
    // TCP 8081 (App 会议页) + 串口
    if (meetClient && meetClient.connected()) {
        meetClient.print(line);
        meetClient.print("\n");
        meetClient.flush();
    }
    LOGLN(line);
}

// ======================== 工具函数 (mem 仓库原样) ========================

static int b64Encode(const uint8_t* src, size_t slen, char* dst, size_t dlen) {
    size_t olen = 0;
    int ret = mbedtls_base64_encode((unsigned char*)dst, dlen, &olen, src, slen);
    return (ret == 0) ? (int)olen : -1;
}

static void applyGain(uint8_t* data, int len) {
    if (PCM_GAIN == 1 || len < 2) return;
    int16_t* s = (int16_t*)data;
    int n = len / 2;
    for (int i = 0; i < n; i++) {
        int32_t v = (int32_t)s[i] * PCM_GAIN;
        if (v > 32767) v = 32767;
        else if (v < -32768) v = -32768;
        s[i] = (int16_t)v;
    }
}

static const char* jsonVal(const char* j, const char* k, int* ol) {
    char p[64];
    int kl = snprintf(p, sizeof(p), "\"%s\":\"", k);
    if (kl <= 0 || kl >= (int)sizeof(p)) return NULL;
    const char* s = strstr(j, p);
    if (!s) return NULL;
    s += kl;
    const char* e = strchr(s, '"');
    if (!e) return NULL;
    *ol = (int)(e - s);
    return s;
}

static int readByteLocked(unsigned long timeoutMs) {
    unsigned long t0 = millis();
    while (millis() - t0 < timeoutMs) {
        if (wss.available()) return wss.read();
        delay(1);
    }
    return -1;
}

// ======================== WebSocket (mem 仓库原样) ========================

static bool wsConnect() {
    LOGLN("[WSS] Connecting (TLS)...");
    wss.stop();
    wss.setInsecure();
    wss.setTimeout(2000);   // 缩短超时, 避免阻塞任务过久 (启停响应快)
    if (!wss.connect(DASHSCOPE_HOST, DASHSCOPE_PORT)) {
        LOGLN("[WSS] TLS connect failed");
        return false;
    }
    uint8_t keyBytes[16];
    for (int i = 0; i < 16; i++) keyBytes[i] = (uint8_t)random(0, 256);
    char wsKey[32] = {0};
    size_t klen = 0;
    mbedtls_base64_encode((unsigned char*)wsKey, sizeof(wsKey), &klen, keyBytes, 16);

    char req[512];
    int rlen = snprintf(req, sizeof(req),
        "GET %s HTTP/1.1\r\n"
        "Host: %s\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: %s\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "Authorization: Bearer %s\r\n"
        "\r\n",
        DASHSCOPE_PATH, DASHSCOPE_HOST, wsKey, DASHSCOPE_API_KEY);
    if (wss.write((const uint8_t*)req, rlen) != rlen) {
        LOGLN("[WSS] write request failed");
        return false;
    }
    String statusLine = wss.readStringUntil('\n');
    if (statusLine.indexOf("101") < 0) {
        LOGF("[WSS] Upgrade failed: %s\n", statusLine.c_str());
        wss.stop();
        return false;
    }
    while (wss.connected()) {
        String h = wss.readStringUntil('\n');
        if (h.length() <= 2) break;
    }
    LOGLN("[WSS] WebSocket connected (101)");
    return true;
}

static void wsSendText(const char* text) {
    size_t len = strlen(text);
    uint8_t header[14];
    int hlen = 0;
    header[hlen++] = 0x81;
    if (len < 126) {
        header[hlen++] = 0x80 | (uint8_t)len;
    } else if (len < 65536) {
        header[hlen++] = 0x80 | 126;
        header[hlen++] = (len >> 8) & 0xFF;
        header[hlen++] = len & 0xFF;
    } else {
        header[hlen++] = 0x80 | 127;
        uint64_t l = len;
        for (int i = 7; i >= 0; i--) header[hlen++] = (l >> (i * 8)) & 0xFF;
    }
    uint8_t mask[4];
    for (int i = 0; i < 4; i++) mask[i] = (uint8_t)random(0, 256);
    for (int i = 0; i < 4; i++) header[hlen++] = mask[i];

    wss.write(header, hlen);
    const uint8_t* src = (const uint8_t*)text;
    uint8_t buf[512];
    size_t sent = 0;
    while (sent < len) {
        size_t chunk = len - sent;
        if (chunk > sizeof(buf)) chunk = sizeof(buf);
        for (size_t i = 0; i < chunk; i++)
            buf[i] = src[sent + i] ^ mask[(sent + i) % 4];
        wss.write(buf, chunk);
        sent += chunk;
    }
}

static void sendSessionUpdate() {
    const char* json =
        "{"
        "\"type\":\"session.update\","
        "\"session\":{"
        "\"modalities\":[\"text\"],"
        "\"input_audio_format\":\"pcm\","
        "\"instructions\":\"You are a real-time speech translation service. The user may speak Chinese, English, Japanese, Korean, French, German, Russian, Spanish, Arabic, or Portuguese. Translate everything into Simplified Chinese (简体中文). If the user speaks Chinese, output as-is. Output only the Chinese text, no explanations.\","
        "\"input_audio_transcription\":{\"model\":\"qwen3-asr-flash-realtime\"},"
        "\"turn_detection\":{"
        "\"type\":\"server_vad\","
        "\"threshold\":0.5,"
        "\"silence_duration_ms\":800,"
        "\"create_response\":true"
        "}"
        "}"
        "}";
    wsSendText(json);
    LOGLN("[WSS] session.update sent (十国语言译汉)");
}

// ======================== WSS 接收任务 (mem 仓库原样) ========================

void ws_rx_task(void* pv) {
    (void)pv;
    while (1) {
        if (!wsConnected) { delay(50); continue; }

        xSemaphoreTake(wssMutex, portMAX_DELAY);
        int avail = wss.available();
        bool conn = wss.connected();
        xSemaphoreGive(wssMutex);

        if (avail <= 0) {
            if (!conn) {
                LOGLN("[WSS] Rx: disconnected");
                wsConnected = false;
                sessionReady = false;
            }
            delay(2);
            continue;
        }

        xSemaphoreTake(wssMutex, portMAX_DELAY);
        int b0 = wss.read();
        int b1 = readByteLocked(3000);
        if (b1 < 0) { xSemaphoreGive(wssMutex); continue; }

        int opcode = b0 & 0x0F;
        bool masked = (b1 & 0x80) != 0;
        size_t len = b1 & 0x7F;
        if (len == 126) {
            int h = readByteLocked(2000);
            int l = readByteLocked(2000);
            if (h < 0 || l < 0) { xSemaphoreGive(wssMutex); continue; }
            len = ((size_t)h << 8) | l;
        } else if (len == 127) {
            len = 0;
            bool ok = true;
            for (int i = 0; i < 8; i++) {
                int b = readByteLocked(2000);
                if (b < 0) { ok = false; break; }
                len = (len << 8) | b;
            }
            if (!ok) { xSemaphoreGive(wssMutex); continue; }
        }

        uint8_t mask[4] = {0};
        if (masked) {
            for (int i = 0; i < 4; i++) {
                int b = readByteLocked(2000);
                if (b >= 0) mask[i] = (uint8_t)b;
            }
        }

        String payload;
        bool ok = true;
        if (len > 0 && len < 8192) {
            payload.reserve(len + 1);
            for (size_t i = 0; i < len; i++) {
                int b = readByteLocked(3000);
                if (b < 0) { ok = false; break; }
                if (masked) b ^= mask[i % 4];
                payload += (char)b;
            }
        } else if (len >= 8192) {
            for (size_t i = 0; i < len; i++) readByteLocked(1000);
            ok = false;
        }
        xSemaphoreGive(wssMutex);

        if (!ok) continue;

        if (opcode == 0x8) {
            LOGLN("[WSS] Server closed");
            wsConnected = false;
            sessionReady = false;
            wss.stop();
            continue;
        }
        if (opcode == 0x9) continue;
        if (opcode != 0x1) continue;

        const char* raw = payload.c_str();
        if (strstr(raw, "session.updated")) {
            sessionReady = true;
            LOGLN("[WSS] Session ready — audio streaming enabled");
        }
        else if (strstr(raw, "input_audio_buffer.speech_started")) {
            LOGLN("[WSS] speech started");
        }
        else if (strstr(raw, "input_audio_buffer.speech_stopped")) {
            LOGLN("[WSS] speech stopped");
        }
        else if (strstr(raw, "input_audio_transcription.delta")) {
            int tl = 0;
            const char* t = jsonVal(raw, "delta", &tl);
            if (t && tl > 0 && tl < 256) {
                asrResult_t r;
                r.type = RESULT_ASR_DELTA;
                memcpy(r.text, t, tl); r.text[tl] = 0;
                xQueueSend(resultQueue, &r, 0);
            }
        }
        else if (strstr(raw, "input_audio_transcription.completed")) {
            int tl = 0;
            const char* t = jsonVal(raw, "transcript", &tl);
            if (t && tl > 0 && tl < 256) {
                asrResult_t r;
                r.type = RESULT_ASR_FINAL;
                memcpy(r.text, t, tl); r.text[tl] = 0;
                xQueueSend(resultQueue, &r, 0);
            }
        }
        else if (strstr(raw, "response.text.delta")) {
            int tl = 0;
            const char* t = jsonVal(raw, "delta", &tl);
            if (t && tl > 0 && tl < 256) {
                asrResult_t r;
                r.type = RESULT_TRANS_DELTA;
                memcpy(r.text, t, tl); r.text[tl] = 0;
                xQueueSend(resultQueue, &r, 0);
            }
        }
        else if (strstr(raw, "response.text.done")) {
            int tl = 0;
            const char* t = jsonVal(raw, "text", &tl);
            if (t && tl > 0 && tl < 256) {
                asrResult_t r;
                r.type = RESULT_TRANS_FINAL;
                memcpy(r.text, t, tl); r.text[tl] = 0;
                xQueueSend(resultQueue, &r, 0);
            }
        }
        else if (strstr(raw, "\"error\"")) {
            LOGF("[WSS] Error: %.300s\n", raw);
        }
    }
}

// ======================== I2S0 PDM 麦克风 (mem 仓库配置, 公共初始化) ========================
// 注意: I2S0 同时被 voice 模块使用 → 由主入口 setup 一次性安装,
//        mem/voice 通过 mode_manager 互斥仲裁保证不会同时读取。
void i2s_pdm_init(void) {
    i2s_config_t i2sCfg = {
        .mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_RX | I2S_MODE_PDM),
        .sample_rate = SAMPLE_RATE,
        .bits_per_sample = I2S_BITS_PER_SAMPLE_16BIT,
        .channel_format = I2S_CHANNEL_FMT_ONLY_LEFT,
        .communication_format = I2S_COMM_FORMAT_STAND_I2S,
        .intr_alloc_flags = ESP_INTR_FLAG_LEVEL1,
        .dma_buf_count = 8,
        .dma_buf_len = 512,
        .use_apll = false,
    };
    i2s_pin_config_t pinCfg = {
        .bck_io_num = I2S_PIN_NO_CHANGE,
        .ws_io_num = PDM_CLK_PIN,
        .data_out_num = I2S_PIN_NO_CHANGE,
        .data_in_num = PDM_DIN_PIN,
    };
    if (i2s_driver_install(i2sNum, &i2sCfg, 0, NULL) != ESP_OK) {
        LOGLN("[I2S] driver_install failed!");
        return;
    }
    i2s_set_pin(i2sNum, &pinCfg);
    i2s_zero_dma_buffer(i2sNum);
    LOGLN("[I2S] PDM mic started (16kHz mono, DMA 512x8)");
}

// ======================== 会议任务 ========================

// WSS 连接/重连事件 (独立 wsConnTask 处理, 不阻塞 memTask)
#define WS_EVT_CONNECT (1 << 0)
static EventGroupHandle_t s_wsEvents = NULL;

void mem_task(void* param) {
    (void)param;
    uint8_t id = MODULE_MEM;
    meetServer.begin();

    for (;;) {
        // 非阻塞事件检查: 原 50ms 阻塞等待会把采样循环拖成 60ms/帧
        // (实测仅 16 f/s, 预期 50 f/s) — 采样节奏必须由 i2s_read 决定
        EventBits_t bits = module_wait_event(id, 0);
        bool enabled = module_is_enabled(id);

        // ---- 停用处理 ----
        if ((bits & MOD_EVT_DISABLE) || !enabled) {
            if (wsConnected || sessionReady) {
                wsConnected = false;
                sessionReady = false;
                // 中断 wsConnTask 中可能阻塞的 connect
                xSemaphoreTake(wssMutex, portMAX_DELAY);
                wss.stop();
                xSemaphoreGive(wssMutex);
                LOGLN("[MEM] WSS stopped");
            }
            if (meetClient && meetClient.connected()) { meetClient.stop(); }
            // 清空残留音频帧, 防止下次激活时发出旧音频
            if (audioQueue) xQueueReset(audioQueue);
            s_audioSent = 0;
            s_audioSampled = 0;
            s_audioDropped = 0;
            module_set_state(id, MOD_STATE_STOPPED);
            vTaskDelay(pdMS_TO_TICKS(50));
            continue;
        }

        // ---- 激活: 先亮状态, 连接交给 wsConnTask (不阻塞) ----
        if (bits & MOD_EVT_ENABLE) {
            module_set_state(id, MOD_STATE_RUNNING);   // 立即上报, App 开关马上亮
            meetingStartMs = millis();
            wsConnected = false;
            sessionReady = false;
            i2s_zero_dma_buffer(i2sNum);
            LOGLN("[MEM] Meeting started — connecting Qwen...");
            if (s_wsEvents) xEventGroupSetBits(s_wsEvents, WS_EVT_CONNECT);
        }

        // ---- TCP 8081 客户端管理 ----
        if (!meetClient || !meetClient.connected()) {
            if (meetClient) {
                meetClient.stop();
                LOGLN("[MEM] 8081 client disconnected");
            }
            WiFiClient c = meetServer.available();
            if (c) {
                meetClient = c;
                LOGLN("[MEM] TCP 8081 client connected");
            }
        }

        // ---- WSS 断线重连已移入 wsConnTask (见 ws_conn_task) ----

        // ---- 采样音频帧 (仅 session ready) ----
        // 采样与发送分离: 只入队, 发送由 wsTxTask 完成 (防网络阻塞丢帧)
        // 就绪时循环尾部不 delay, 采样节奏由 i2s_read 决定 (20ms/帧 → 50 f/s)
        if (wsConnected && sessionReady) {
            static uint8_t pcmFrame[FRAME_BYTES];
            static int16_t frameBuf[FRAME_SAMPLES];
            size_t rbytes = 0;

            esp_err_t err = i2s_read(i2sNum, (void*)frameBuf, FRAME_BYTES,
                                     &rbytes, pdMS_TO_TICKS(50));
            if (err == ESP_OK && rbytes > 0) {
                memcpy(pcmFrame, frameBuf, rbytes);
                applyGain(pcmFrame, (int)rbytes);
                s_audioSampled++;
                // 队列满: 丢弃最旧一帧, 保证实时性 (发送慢时优先保新音频)
                if (xQueueSend(audioQueue, pcmFrame, 0) != pdTRUE) {
                    uint8_t old[FRAME_BYTES];
                    if (xQueueReceive(audioQueue, old, 0) == pdTRUE) {
                        s_audioDropped++;
                        xQueueSend(audioQueue, pcmFrame, 0);
                    }
                }
            }
        } else {
            vTaskDelay(pdMS_TO_TICKS(20));   // 未就绪: 空转降频, 不烧 CPU
        }

        // ---- 结果分发 ----
        asrResult_t r;
        while (xQueueReceive(resultQueue, &r, 0) == pdTRUE) {
            switch (r.type) {
            case RESULT_ASR_DELTA:
                printDelta("[ASR] ", asrDeltaBuf, &asrDeltaLen, r.text);
                break;
            case RESULT_TRANS_DELTA:
                printDelta("[TRANS] ", transDeltaBuf, &transDeltaLen, r.text);
                break;
            case RESULT_ASR_FINAL:
                if (asrDeltaLen > 0) LOGLN();   // 结束实时预览行
                asrDeltaLen = 0;
                add_record("原文: ", r.text);
                break;
            case RESULT_TRANS_FINAL:
                if (transDeltaLen > 0) LOGLN(); // 结束实时预览行
                transDeltaLen = 0;
                add_record("中文: ", r.text);
                break;
            }
        }

        // 就绪时尾部不 delay: 采样节奏由 i2s_read 决定;
        // 未就绪分支已有 vTaskDelay(20ms) 防空转
    }
}

// ======================== WSS 音频发送任务 (独立, 不阻塞采样) ========================

static void audioStatReport(uint32_t* lastMs) {
    uint32_t now = millis();
    if (now - *lastMs >= 5000) {
        *lastMs = now;
        // 预期 50 f/s (20ms/帧); 明显低于 50 说明采样或发送链路异常
        LOGF("[MEM] audio sampled %u f/s, sent %u f/s, dropped %u\n",
             s_audioSampled / 5, s_audioSent / 5, s_audioDropped);
        s_audioSampled = 0;
        s_audioSent = 0;
        s_audioDropped = 0;
    }
}

void ws_tx_task(void* param) {
    (void)param;
    static char b64Buf[1024];
    static char jsonBuf[1100];
    uint8_t pcm[FRAME_BYTES];
    uint32_t lastStatMs = 0;

    for (;;) {
        if (xQueueReceive(audioQueue, pcm, pdMS_TO_TICKS(100)) != pdTRUE) {
            audioStatReport(&lastStatMs);   // 空闲也周期报统计
            continue;
        }

        int b64Len = b64Encode(pcm, FRAME_BYTES, b64Buf, sizeof(b64Buf));
        if (b64Len < 0) continue;
        int jlen = snprintf(jsonBuf, sizeof(jsonBuf),
            "{\"type\":\"input_audio_buffer.append\",\"audio\":\"%s\"}", b64Buf);
        if (jlen <= 0 || jlen >= (int)sizeof(jsonBuf)) continue;

        xSemaphoreTake(wssMutex, portMAX_DELAY);
        if (wsConnected && wss.connected()) wsSendText(jsonBuf);
        xSemaphoreGive(wssMutex);
        s_audioSent++;

        audioStatReport(&lastStatMs);
    }
}

// ======================== WSS 连接任务 (独立, 不阻塞 memTask) ========================

void ws_conn_task(void* param) {
    (void)param;
    for (;;) {
        // 等待连接信号 (memTask 激活时发送)
        xEventGroupWaitBits(s_wsEvents, WS_EVT_CONNECT, pdTRUE, pdFALSE,
                            portMAX_DELAY);

        // 连接 + 断线自动重连, 直到成功或模块停用
        while (module_is_enabled(MODULE_MEM) && !wsConnected) {
            if (wsConnect()) {
                wsConnected = true;
                sessionReady = false;
                delay(200);
                xSemaphoreTake(wssMutex, portMAX_DELAY);
                sendSessionUpdate();
                xSemaphoreGive(wssMutex);
                break;
            }
            LOGLN("[WSS] connect fail, retry in 5s");
            vTaskDelay(pdMS_TO_TICKS(5000));
        }
    }
}

// ======================== 创建任务 ========================

void mem_module_create_task(void) {
    resultQueue = xQueueCreate(32, sizeof(asrResult_t));
    audioQueue  = xQueueCreate(AUDIO_Q_LEN, FRAME_BYTES);
    wssMutex    = xSemaphoreCreateMutex();
    s_wsEvents  = xEventGroupCreate();
    if (!resultQueue || !audioQueue || !wssMutex || !s_wsEvents) {
        LOGLN("[MEM] Queue/Mutex create failed!");
        return;
    }

    module_t* m = module_get(MODULE_MEM);
    if (m) {
        m->stack_words = STACK_MEM;
        xTaskCreatePinnedToCore(mem_task, "memTask", STACK_MEM, NULL,
                                PRIO_MEM, &m->task, 0);
        xTaskCreatePinnedToCore(ws_rx_task, "memWsRx", STACK_MEM_WS_RX, NULL,
                                PRIO_MEM_WS_RX, NULL, 0);
        xTaskCreatePinnedToCore(ws_tx_task, "memWsTx", STACK_MEM_WS_RX, NULL,
                                PRIO_MEM_WS_TX, NULL, 0);
        xTaskCreatePinnedToCore(ws_conn_task, "memWsConn", STACK_MEM_WS_RX, NULL,
                                PRIO_MEM_WS_RX, NULL, 0);
        LOGF("[MEM] tasks created (main %uB, ws_rx/tx/conn %uB each)\n",
             STACK_MEM * 4, STACK_MEM_WS_RX * 4);
    }
}
