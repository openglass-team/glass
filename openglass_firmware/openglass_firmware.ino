// ============================================================
// OpenGlass 四合一固件 — FreeRTOS 多任务集成
// 集成来源 (仅使用四个仓库的代码):
//   mem (会议记录)       → mem_module: Qwen3.5 Realtime WSS 直连十国译汉
//   AI-voice-chat (对话) → voice_module: 骨传导喇叭 + TCP 8082/8083
//   gps (导航)           → gps_module: TinyGPSPlus + TCP 8085 GPS 帧
//   ai_camera_firmware   → camera_module: OV2640 + TCP 8080 照片流
//
// 模块隔离: 每模块 = 独立 FreeRTOS 任务 + 事件组启停 (mode_manager)
// 互斥:     I2S0 麦克风被 mem/voice 共享, 同一时刻仅允许其一激活
// 栈防护:   所有栈大小显式配置 (config.h), stack_monitor_task 周期
//           上报高水位, vApplicationStackOverflowHook 进入安全态
// 控制:     App → TCP 8090 / 串口 切换模块
// ============================================================
#include <Arduino.h>
#include <WiFi.h>
#include <time.h>
#include "config.h"
#include "serial_log.h"
#include "mode_manager.h"
#include "app_control.h"
#include "mem_module.h"
#include "voice_module.h"
#include "gps_module.h"
#include "camera_module.h"

// ======================== 全局串口锁 ========================
SemaphoreHandle_t g_serialLock = NULL;

// ======================== WiFi (DHCP, 网段自适应) ========================
static void wifi_init(void) {
    WiFi.mode(WIFI_AP_STA);
    // DHCP 自动获取 IP: 热点/路由器网段全自适应 (不设静态 IP),
    // App 通过扫描本机所在网段自动发现 ESP32 的当前 IP
    WiFi.begin(WIFI_SSID, WIFI_PASS);
    Serial.print("[WiFi] Connecting");
    uint32_t t0 = millis();
    while (WiFi.status() != WL_CONNECTED && (millis() - t0) < WIFI_CONNECT_TIMEOUT_MS) {
        delay(500);
        Serial.print(".");
    }
    if (WiFi.status() == WL_CONNECTED) {
        Serial.printf("\n[WiFi] STA OK: %s\n", WiFi.localIP().toString().c_str());
    } else {
        Serial.println("\n[WiFi] STA failed");
    }
    // 兜底 AP (无路由器时可直连调试)
    WiFi.softAP(WIFI_AP_SSID, WIFI_AP_PASS);
    Serial.printf("[WiFi] AP: %s\n", WiFi.softAPIP().toString().c_str());
}

// ======================== SNTP (mem 仓库: TLS 握手需要) ========================
static void sntp_init(void) {
    Serial.println("[Net] Syncing time...");
    configTime(8 * 3600, 0, "ntp.aliyun.com", "pool.ntp.org", "time.nist.gov");
    time_t now = time(nullptr);
    int ntpTry = 0;
    while (now < 1700000000 && ntpTry < 10) {
        delay(500);
        now = time(nullptr);
        ntpTry++;
    }
    Serial.println(ntpTry < 10 ? "[Net] Time synced" : "[Net] Time sync fail");
}

// ======================== 栈溢出钩子 (安全态: 停用全部模块) ========================
// 注意: ISR 上下文, 禁止使用串口互斥锁 (serial_log.h 宏), 保持原生 Serial.printf
extern "C" void vApplicationStackOverflowHook(TaskHandle_t xTask, char* pcTaskName) {
    Serial.printf("\n!!! STACK OVERFLOW in task: %s !!!\n", pcTaskName);
    // 进入安全态: 停用所有模块, 避免系统进一步崩溃
    module_set_enabled(MODULE_ALL, false);
    Serial.println("All modules stopped (safe mode). Please reboot.");
    for (;;) vTaskDelay(pdMS_TO_TICKS(1000));
}

// ======================== Setup ========================
void setup() {
    Serial.begin(115200);
    delay(300);
    serialLogInit();   // 串口互斥锁 (必须在创建任务前初始化)
    LOGLN("\n===========================================");
    LOGLN("  OpenGlass FreeRTOS 四合一固件 v1.0.1");
    LOGLN("  mem | voice-chat | gps | camera");
    LOGLN("===========================================");

    // 1. 模式管理器 (事件组)
    mode_manager_init();

    // 2. 公共硬件: I2S0 PDM 麦克风 (mem 仓库配置, mem/voice 共享)
    i2s_pdm_init();

    // 3. WiFi (AP+STA)
    wifi_init();

    // 4. SNTP (mem 仓库 TLS 所需)
    sntp_init();

    // 5. 命令通道 TCP 8090
    app_control_init();

    // 6. 创建模块任务
    LOGLN("=== Creating FreeRTOS Tasks ===");
    mem_module_create_task();
    voice_module_create_task();
    gps_module_create_task();
    camera_module_create_task();

    // 7. 系统任务
    xTaskCreatePinnedToCore(app_control_task, "appCtrl", STACK_APP_CTRL, NULL,
                            PRIO_APP_CTRL, NULL, 1);
    xTaskCreatePinnedToCore(stack_monitor_task, "stackMon", STACK_STACK_MON, NULL,
                            PRIO_STACK_MON, NULL, 0);
    LOGF("  appCtrl (%uB), stackMon (%uB)\n",
         STACK_APP_CTRL * 4, STACK_STACK_MON * 4);

    // 8. 就绪
    LOGLN("=== Ready ===");
    LOGLN("App: TCP 8090 (命令) | 串口: 1-4 切换模块, s 状态");
    LOGLN("端口: 8080照片 8081会议 8082/8083语音 8085GPS 8090命令");
    LOGLN("模块: 1=会议 2=对话 3=GPS 4=摄像头");
}

// ======================== Loop (空闲) ========================
void loop() {
    vTaskDelay(pdMS_TO_TICKS(1000));
}
