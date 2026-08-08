// ============================================================
// camera_module — 摄像头 (移植自 ai_camera_firmware 仓库)
// 保持仓库实现: configure_camera + capture_and_send_photo + photo_task,
// 加入模块事件组启停 (激活时 esp_camera_init, 停用时 deinit)。
// ============================================================
#include "camera_module.h"
#include "mode_manager.h"
#include "config.h"
#include "serial_log.h"
#include <Arduino.h>
#include <WiFi.h>

// 选择摄像头型号 (ai_camera_firmware 仓库 firmware.ino 顶部原样):
// 必须在 include esp_camera.h/camera_pins.h 之前定义
#define CAMERA_MODEL_XIAO_ESP32S3
#include "esp_camera.h"
#include "camera_pins.h"

static WiFiServer s_tcpServer(TCP_PORT_PHOTO);
static WiFiClient s_tcpClient;

// 拍照统计 (ai_camera_firmware 仓库)
static unsigned long photo_count = 0;
static unsigned long photo_bytes_total = 0;

// ======================== 相机初始化 (ai_camera_firmware 原样) ========================
static esp_err_t configure_camera(void) {
    camera_config_t config;
    config.ledc_channel = LEDC_CHANNEL_0;
    config.ledc_timer = LEDC_TIMER_0;
    config.pin_d0 = Y2_GPIO_NUM;
    config.pin_d1 = Y3_GPIO_NUM;
    config.pin_d2 = Y4_GPIO_NUM;
    config.pin_d3 = Y5_GPIO_NUM;
    config.pin_d4 = Y6_GPIO_NUM;
    config.pin_d5 = Y7_GPIO_NUM;
    config.pin_d6 = Y8_GPIO_NUM;
    config.pin_d7 = Y9_GPIO_NUM;
    config.pin_xclk = XCLK_GPIO_NUM;
    config.pin_pclk = PCLK_GPIO_NUM;
    config.pin_vsync = VSYNC_GPIO_NUM;
    config.pin_href = HREF_GPIO_NUM;
    config.pin_sccb_sda = SIOD_GPIO_NUM;
    config.pin_sccb_scl = SIOC_GPIO_NUM;
    config.pin_pwdn = PWDN_GPIO_NUM;
    config.pin_reset = RESET_GPIO_NUM;
    config.xclk_freq_hz = 20000000;
    config.pixel_format = PIXFORMAT_JPEG;    // JPEG 硬件编码
    config.frame_size = FRAMESIZE_SVGA;      // 800x600
    config.jpeg_quality = 8;                 // 0-63, 越小越清晰
    config.fb_count = 2;                     // 双缓冲
    config.grab_mode = CAMERA_GRAB_LATEST;   // 取最新帧
    config.fb_location = CAMERA_FB_IN_PSRAM; // 帧缓冲在 PSRAM

    esp_err_t err = esp_camera_init(&config);
    if (err != ESP_OK) {
        LOGF("[CAM] init fail: 0x%x\n", err);
        return err;
    }
    LOGLN("[CAM] Camera OK");
    return ESP_OK;
}

// ======================== 拍照发送 (ai_camera_firmware 原样) ========================
static bool capture_and_send_photo(void) {
    camera_fb_t* fb = esp_camera_fb_get();
    if (!fb) {
        LOGLN("[CAM] fb_get failed");
        return false;
    }

    if (fb->len == 0 || fb->len > 200000) {
        LOGF("[CAM] bad frame len=%u\n", (unsigned)fb->len);
        esp_camera_fb_return(fb);
        return false;
    }

    uint32_t len = fb->len;
    s_tcpClient.write((uint8_t*)&len, 4);
    s_tcpClient.write(fb->buf, fb->len);
    s_tcpClient.flush();

    esp_camera_fb_return(fb);

    photo_count++;
    photo_bytes_total += len;
    if (photo_count % 25 == 0) {
        LOGF("[CAM] #%lu sent, avg %.1f KB\n",
             photo_count, (double)photo_bytes_total / photo_count / 1024.0);
    }
    return true;
}

// ======================== 摄像头任务 (photo_task + 启停) ========================

void camera_task(void* param) {
    (void)param;
    uint8_t id = MODULE_CAMERA;
    bool camInit = false;

    for (;;) {
        EventBits_t bits = module_wait_event(id, pdMS_TO_TICKS(50));
        bool enabled = module_is_enabled(id);

        // ---- 停用 ----
        if ((bits & MOD_EVT_DISABLE) || !enabled) {
            if (camInit) {
                esp_camera_deinit();
                camInit = false;
                LOGLN("[CAM] deinit");
            }
            if (s_tcpClient) s_tcpClient.stop();
            s_tcpServer.stop();
            module_set_state(id, MOD_STATE_STOPPED);
            vTaskDelay(pdMS_TO_TICKS(50));
            continue;
        }

        // ---- 激活 ----
        if (bits & MOD_EVT_ENABLE) {
            if (!camInit) {
                if (configure_camera() == ESP_OK) {
                    camInit = true;
                    s_tcpServer.begin();
                    LOGF("[CAM] TCP :%d started\n", TCP_PORT_PHOTO);
                    module_set_state(id, MOD_STATE_RUNNING);
                } else {
                    module_set_state(id, MOD_STATE_ERROR);
                    LOGLN("[CAM] init failed, retry on next enable");
                }
            }
        }

        if (!camInit) {
            vTaskDelay(pdMS_TO_TICKS(200));
            continue;
        }

        // ---- 等待 TCP 客户端 (ai_camera_firmware photo_task 逻辑) ----
        if (!s_tcpClient || !s_tcpClient.connected()) {
            s_tcpClient = s_tcpServer.available();
            vTaskDelay(pdMS_TO_TICKS(50));
            continue;
        }

        // ---- 拍照并发送 (~5 FPS) ----
        capture_and_send_photo();
        vTaskDelay(pdMS_TO_TICKS(200));
    }
}

// ======================== 创建任务 ========================

void camera_module_create_task(void) {
    module_t* m = module_get(MODULE_CAMERA);
    if (m) {
        m->stack_words = STACK_CAMERA;
        xTaskCreatePinnedToCore(camera_task, "camTask", STACK_CAMERA, NULL,
                                PRIO_CAMERA, &m->task, 1);
        LOGF("[CAM] task created (%uB)\n", STACK_CAMERA * 4);
    }
}
