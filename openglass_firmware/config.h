// ============================================================
// OpenGlass 四合一固件 — 集中配置
// 集成来源（仅使用四个仓库的代码）:
//   mem             → Qwen3.5 Realtime 直连 (WSS + PDM 麦克风)
//   AI-voice-chat   → 骨传导喇叭 + TCP 8082/8083 语音对话
//   gps             → TinyGPSPlus + BLE GPS
//   ai_camera_firmware → OV2640 拍照 + TCP 8080 推流
// 框架: Arduino (ESP32-S3) + 显式 FreeRTOS 多任务
// ============================================================
#pragma once

// ======================== WiFi (来自 gps / ai_camera_firmware 仓库) ========================
#define WIFI_SSID        "sion"        // 路由器 SSID
#define WIFI_PASS        "88888888"    // 路由器密码
#define WIFI_AP_SSID     "OpenGlass"   // 兜底 AP
#define WIFI_AP_PASS     "12345678"
#define WIFI_CONNECT_TIMEOUT_MS 15000

// ======================== DashScope Qwen Realtime (来自 mem 仓库) ========================
// API Key: 会议记录使用 (sk-ws- 格式, 用户确认 2026-08-06)
#define DASHSCOPE_HOST    "dashscope.aliyuncs.com"
#define DASHSCOPE_PORT    443
#define DASHSCOPE_PATH    "/api-ws/v1/realtime?model=qwen3.5-omni-plus-realtime"
#define DASHSCOPE_API_KEY "sk-ws-H.EIYRXRL.XGza.MEUCIQD5km_OeTxBhTgpHewEjtGOumvWfzjwkiQSjTZMeVoRugIgc2DVbbVxQ0MQWyh9QLVh8DMghV1lJDFfrYs0PUO7Gbw"

// ======================== PDM 麦克风 (来自 mem 仓库) ========================
#define PDM_CLK_PIN       42           // XIAO ESP32S3 Sense PDM CLK
#define PDM_DIN_PIN       41           // PDM DATA
#define SAMPLE_RATE       16000
#define FRAME_MS          20
#define FRAME_SAMPLES     (SAMPLE_RATE * FRAME_MS / 1000)   // 320
#define FRAME_BYTES       (FRAME_SAMPLES * 2)                // 640
#define PCM_GAIN          2             // 会议 ASR 上行增益 (mem 仓库原值)

// ======================== 骨传导喇叭 (来自 AI-voice-chat 仓库, I2S1) ========================
#define SPK_BCLK_PIN      4             // MAX98357A BCLK (D3)
#define SPK_LRC_PIN       6             // LRC (D5)
#define SPK_DIN_PIN       5             // DIN (D4)
#define SPK_SAMPLE_RATE   16000
#define SPK_BUFFER_COUNT  8             // DMA 缓冲数量
#define SPK_BUFFER_SAMPLES 512
#define AUDIO_RING_SIZE   16384         // 环形缓冲采样数 (16K = ~1s @16kHz)

// ======================== GPS (来自 gps 仓库) ========================
#define GPS_RX_PIN        1
#define GPS_TX_PIN        0
#define GPS_BAUD_RATE     9600
#define GPS_NOTIFY_INTERVAL_MS 5000     // BLE 推送周期 (gps 仓库原值)

// ======================== TCP 端口 ========================
#define TCP_PORT_PHOTO    8080          // 照片流 (ai_camera_firmware 仓库)
#define TCP_PORT_MEETING  8081          // 会议文字输出 (UTF-8 行)
#define TCP_PORT_MIC      8082          // 麦克风 PCM 上行 (AI-voice-chat 仓库)
#define TCP_PORT_SPK      8083          // TTS PCM 下行 (AI-voice-chat 仓库)
#define TCP_PORT_CMD      8090          // App 命令通道
#define TCP_PORT_GPS      8085          // GPS 数据帧推送 (App 独立连接)

// ======================== 模块 ID ========================
enum {
    MODULE_MEM    = 1,     // 会议记录 (mem 仓库: Qwen 实时译汉)
    MODULE_VOICE  = 2,     // AI 语音对话 (AI-voice-chat 仓库)
    MODULE_GPS    = 3,     // GPS 导航 (gps 仓库)
    MODULE_CAMERA = 4,     // 摄像头 (ai_camera_firmware 仓库)
    MODULE_ALL    = 0xFF,
    MODULE_COUNT  = 4,
};

// ======================== 命令协议 (帧: [0xAA][CMD][MODULE][PAYLOAD...][0x55]) ========================
#define FRAME_HEAD        0xAA
#define FRAME_TAIL        0x55
enum {
    CMD_SET_MODULE    = 0x01,   // 模块启停, payload[0] = 0 停 / 1 启
    CMD_QUERY_STATUS  = 0x02,   // 查询状态 → 固件回 CMD_STATUS_REPORT
    CMD_QUERY_INFO    = 0x03,   // 查询固件信息 → 回文本行
    CMD_STATUS_REPORT = 0x10,   // 固件 → App 状态帧
};

// ======================== FreeRTOS 任务栈大小 (单位: 字 = 4 字节) ========================
// 依据:
//   mem 仓库:   wsRxTask 8192 / i2sReadTask 4096 (TLS 解析深栈)
//   AI-voice-chat: audioTask 4096 (最高优先级)
//   ai_camera_firmware: photo_task 4096
//   gps 仓库:   loop 内联
#define STACK_APP_CTRL    4096    // 命令解析 + TCP accept
#define STACK_STACK_MON   2048    // 栈水位监控
#define STACK_MEM         8192    // 会议主循环 (I2S 读 + WSS 发送 + 重连)
#define STACK_MEM_WS_RX   8192    // WSS 接收/解析 (mem 仓库原值)
#define STACK_VOICE       8192    // 麦克风转发 + TCP 收流
#define STACK_AUDIO_OUT   4096    // 骨传导喇叭播放 (AI-voice-chat 原值)
#define STACK_GPS         4096    // GPS 解析
#define STACK_CAMERA      8192    // 拍照推流 (仓库 4096, 加余量防 esp_camera 深调用溢出)

// ======================== FreeRTOS 任务优先级 (数字越大越高) ========================
// 依据:
//   mem: i2sReadTask 8 / wsRxTask 5; AI-voice-chat: audioTask = configMAX_PRIORITIES-1
//   ai_camera_firmware: photo_task 2
#define PRIO_APP_CTRL     5
#define PRIO_STACK_MON    1
#define PRIO_MEM          4
#define PRIO_MEM_WS_RX    5
#define PRIO_MEM_WS_TX    3   // 音频发送 < 采样(memTask): 网络慢时采样优先, 不被发送抢占
#define PRIO_VOICE        4
#define PRIO_AUDIO_OUT    6
#define PRIO_GPS          2
#define PRIO_CAMERA       3

// ======================== 状态上报周期 ========================
#define STATUS_REPORT_PERIOD_MS 5000
#define STACK_MON_PERIOD_MS     5000
