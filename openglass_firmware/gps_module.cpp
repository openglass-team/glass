// ============================================================
// gps_module — GPS (移植自 gps 仓库 gps_handler.cpp + firmware.ino)
// 协议: 16 字节帧 (与 gps 仓库 BLE 包格式一致)
//   [0-1] uint16 frame_count
//   [2]   uint8  fix (1=有效)
//   [3]   uint8  satellites
//   [4-7] float32 latitude
//   [8-11] float32 longitude
//   [12-15] float32 speed (m/s)
// 传输: TCP 8085 独立端口推送 (App 连接后每 5 秒一帧)
// ============================================================
#include "gps_module.h"
#include "mode_manager.h"
#include "config.h"
#include "serial_log.h"
#include <Arduino.h>
#include <WiFi.h>
#include <string.h>
#include "TinyGPS++.h"

static TinyGPSPlus gps;
static uint16_t gps_frame_count = 0;
static uint32_t lastGpsUpdate = 0;

static WiFiServer s_gpsServer(TCP_PORT_GPS);
static WiFiClient s_gpsClient;

static void gps_init(void) {
    Serial2.begin(GPS_BAUD_RATE, SERIAL_8N1, GPS_RX_PIN, GPS_TX_PIN);
    pinMode(GPS_RX_PIN, INPUT);
    digitalWrite(GPS_RX_PIN, LOW);
    pinMode(GPS_TX_PIN, OUTPUT);
    s_gpsServer.begin();
    LOGF("[GPS] Serial2 ready (9600bps) | TCP :%d\n", TCP_PORT_GPS);
}

void gps_task(void* param) {
    (void)param;
    uint8_t id = MODULE_GPS;
    gps_init();

    for (;;) {
        EventBits_t bits = module_wait_event(id, pdMS_TO_TICKS(50));
        bool enabled = module_is_enabled(id);

        if ((bits & MOD_EVT_DISABLE) || !enabled) {
            if (bits & MOD_EVT_DISABLE) {
                module_set_state(id, MOD_STATE_STOPPED);
                LOGLN("[GPS] stopped");
            }
            vTaskDelay(pdMS_TO_TICKS(100));
            continue;
        }

        if (bits & MOD_EVT_ENABLE) {
            module_set_state(id, MOD_STATE_RUNNING);
            LOGLN("[GPS] started");
        }

        // ---- TCP 8085 客户端管理 ----
        if (!s_gpsClient || !s_gpsClient.connected()) {
            if (s_gpsClient) s_gpsClient.stop();
            WiFiClient c = s_gpsServer.available();
            if (c) {
                s_gpsClient = c;
                LOGLN("[GPS] TCP 8085 client connected");
            }
        }

        // ---- 解析 NMEA (gps 仓库逻辑) ----
        uint32_t now = millis();
        int count = 0;
        while (Serial2.available() && count < 50) {
            char c = (char)Serial2.read();
            gps.encode(c);
            count++;
        }

        // ---- TCP 推送 (每 5s, 仅客户端连接时) ----
        if (now - lastGpsUpdate >= GPS_NOTIFY_INTERVAL_MS) {
            lastGpsUpdate = now;
            if (!s_gpsClient || !s_gpsClient.connected()) continue;

            uint8_t gpsBuffer[16];
            gpsBuffer[0] = gps_frame_count & 0xFF;
            gpsBuffer[1] = (gps_frame_count >> 8) & 0xFF;

            if (gps.location.isValid()) {
                gpsBuffer[2] = 1;
                gpsBuffer[3] = (uint8_t)gps.satellites.value();
                double lat = gps.location.lat(), lng = gps.location.lng();
                double spd = gps.speed.mps();
                memcpy(&gpsBuffer[4], &lat, 4);
                memcpy(&gpsBuffer[8], &lng, 4);
                memcpy(&gpsBuffer[12], &spd, 4);
            } else {
                gpsBuffer[2] = 0;
                memset(&gpsBuffer[3], 0, 13);
            }

            s_gpsClient.write(gpsBuffer, sizeof(gpsBuffer));
            s_gpsClient.flush();
            gps_frame_count++;
        }

        vTaskDelay(pdMS_TO_TICKS(20));
    }
}

void gps_module_create_task(void) {
    module_t* m = module_get(MODULE_GPS);
    if (m) {
        m->stack_words = STACK_GPS;
        xTaskCreatePinnedToCore(gps_task, "gpsTask", STACK_GPS, NULL,
                                PRIO_GPS, &m->task, 1);
        LOGF("[GPS] task created (%uB)\n", STACK_GPS * 4);
    }
}
