#include "app_control.h"
#include "mode_manager.h"
#include "serial_log.h"
#include <Arduino.h>
#include <WiFi.h>
#include <string.h>

// ======================== 帧解析 ========================
#define RX_BUF_MAX 64
static uint8_t s_rx_buf[RX_BUF_MAX];
static size_t   s_rx_len = 0;

// 模块状态快照 (供状态帧; 栈监控任务写入, AppCtrl 任务读取)
volatile uint8_t  s_mod_state[MODULE_COUNT];
volatile uint16_t s_mod_hw_pct[MODULE_COUNT];

// ======================== TCP 8090 ========================
static WiFiServer s_cmdServer(TCP_PORT_CMD);
static WiFiClient s_cmdClient;
static bool       s_cmdClientConnected = false;

// ======================== 初始化 ========================

void app_control_init(void) {
    s_cmdServer.begin();
    LOGF("[Cmd] TCP :%d started\n", TCP_PORT_CMD);
}

// ======================== 命令处理 ========================

static void handle_frame(const uint8_t* f, size_t len) {
    // f[0]=HEAD f[1]=CMD f[2]=MODULE, payload f[3..len-2], f[len-1]=TAIL
    if (len < 4) return;
    uint8_t cmd    = f[1];
    uint8_t module = f[2];
    const uint8_t* payload = f + 3;
    size_t plen = len - 4;

    switch (cmd) {
    case CMD_SET_MODULE: {
        if (plen < 1) return;
        bool enable = (payload[0] != 0);
        bool ok = module_set_enabled(module, enable);
        LOGF("[Cmd] set module=%s enable=%d ok=%d\n",
             module_name(module), enable ? 1 : 0, ok ? 1 : 0);
        // 立即回一次状态帧, 让 App 快速刷新
        app_control_report_status();
        break;
    }
    case CMD_QUERY_STATUS:
        app_control_report_status();
        break;
    case CMD_QUERY_INFO: {
        char line[96];
        snprintf(line, sizeof(line),
                 "OpenGlass-FW v1.0.0 modules=mem,voice,gps,camera");
        app_control_send_text(line);
        break;
    }
    default:
        LOGF("[Cmd] unknown cmd 0x%02X\n", cmd);
        break;
    }
}

void app_control_handle_bytes(const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        uint8_t b = data[i];

        if (b == FRAME_HEAD && s_rx_len == 0) {
            s_rx_buf[s_rx_len++] = b;          // 开始新帧
            continue;
        }
        if (s_rx_len == 0) continue;           // 丢弃帧外字节

        if (s_rx_len >= RX_BUF_MAX) {          // 超长 → 丢弃整帧
            s_rx_len = 0;
            continue;
        }
        s_rx_buf[s_rx_len++] = b;

        if (b == FRAME_TAIL) {                 // 帧尾
            handle_frame(s_rx_buf, s_rx_len);
            s_rx_len = 0;
        }
    }
}

// ======================== 状态上报 ========================

void app_control_report_status(void) {
    uint8_t frame[3 + MODULE_COUNT * 3 + 4 + 1];
    size_t  n = 0;
    frame[n++] = FRAME_HEAD;
    frame[n++] = CMD_STATUS_REPORT;
    frame[n++] = MODULE_ALL;

    for (int i = 0; i < MODULE_COUNT; i++) {
        frame[n++] = (uint8_t)(MODULE_MEM + i);
        // 直接读实时模块状态 (module_set_state 即时写入), 不依赖
        // stackMon 的 5s 周期同步 — 否则模块启停后状态帧仍报旧值
        frame[n++] = (uint8_t)g_modules[i].state;
        uint16_t hw = s_mod_hw_pct[i];
        if (hw > 100) hw = 100;
        frame[n++] = (uint8_t)hw;
    }

    uint32_t heap = ESP.getFreeHeap();
    frame[n++] = heap & 0xFF;
    frame[n++] = (heap >> 8) & 0xFF;
    frame[n++] = (heap >> 16) & 0xFF;
    frame[n++] = (heap >> 24) & 0xFF;
    frame[n++] = FRAME_TAIL;

    if (s_cmdClientConnected && s_cmdClient && s_cmdClient.connected()) {
        s_cmdClient.write(frame, n);
        s_cmdClient.flush();
        LOGF("[Cmd] status frame sent (%uB)\n", (unsigned)n);
    } else {
        LOGLN("[Cmd] status frame NOT sent (no client)");
    }
}

void app_control_send_text(const char* line) {
    if (s_cmdClientConnected && s_cmdClient && s_cmdClient.connected()) {
        s_cmdClient.print(line);
        s_cmdClient.print("\n");
        s_cmdClient.flush();
    }
}

// ======================== AppCtrl 任务 ========================

void app_control_task(void* param) {
    (void)param;
    for (;;) {
        // 1) TCP 8090 客户端管理
        if (!s_cmdClientConnected) {
            WiFiClient c = s_cmdServer.available();
            if (c) {
                s_cmdClient = c;
                s_cmdClientConnected = true;
                LOGLN("[Cmd] TCP client connected (8090)");
                app_control_report_status();
            }
        } else {
            if (!s_cmdClient || !s_cmdClient.connected()) {
                s_cmdClient.stop();
                s_cmdClientConnected = false;
                LOGLN("[Cmd] TCP client disconnected");
            } else {
                while (s_cmdClient.available() > 0) {
                    uint8_t buf[32];
                    int r = s_cmdClient.read(buf, sizeof(buf));
                    if (r > 0) app_control_handle_bytes(buf, (size_t)r);
                }
            }
        }

        // 2) 周期状态上报
        static uint32_t lastReport = 0;
        uint32_t now = millis();
        if (now - lastReport >= STATUS_REPORT_PERIOD_MS) {
            lastReport = now;
            app_control_report_status();
        }

        // 3) 串口命令 (调试)
        if (Serial.available()) {
            char c = (char)Serial.read();
            if (c >= '1' && c <= '4') {
                uint8_t id = (uint8_t)(c - '0');
                bool en = !module_is_enabled(id);
                LOGF("[Cmd] Serial toggle %s -> %s\n",
                     module_name(id), en ? "ON" : "OFF");
                module_set_enabled(id, en);
            } else if (c == 's' || c == 'S') {
                app_control_report_status();
            }
        }

        vTaskDelay(pdMS_TO_TICKS(10));
    }
}

// ======================== 栈监控任务 ========================

void stack_monitor_task(void* param) {
    (void)param;
    // 首次填充状态快照
    for (int i = 0; i < MODULE_COUNT; i++) {
        s_mod_state[i] = (uint8_t)g_modules[i].state;
        s_mod_hw_pct[i] = 0;
    }
    for (;;) {
        for (int i = 0; i < MODULE_COUNT; i++) {
            s_mod_state[i] = (uint8_t)g_modules[i].state;
            uint16_t hw = module_stack_high_water((uint8_t)(MODULE_MEM + i));
            uint32_t words = g_modules[i].stack_words;
            s_mod_hw_pct[i] = (words > 0) ? (uint16_t)(hw * 100UL / words) : 0;

            // 栈告警: 剩余 < 10% 提示
            if (s_mod_hw_pct[i] < 10 && words > 0 && g_modules[i].task != NULL) {
                LOGF("[StackMon] ⚠ %s low stack: %u/%u words free\n",
                     g_modules[i].name, hw, words);
            }
        }
        vTaskDelay(pdMS_TO_TICKS(STACK_MON_PERIOD_MS));
    }
}
