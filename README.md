# OpenGlass 智能眼镜

openglass-team 智能眼镜项目 —— Flutter App + ESP32S3 固件（四仓库集成版）。

## 仓库结构

- `openglass_app/` — Flutter 客户端（Android APK）
  - 会议记录（Qwen Realtime WSS 直连，实时转写 + 中文翻译，本地保存）
  - AI 语音对话（语音 + 骨传导喇叭）
  - 拍照（OV2640）+ 摄像头 AI 分析（qwen-vl）
  - GPS 定位（GCJ02 纠偏）
  - 纯 TCP 通信（无 BLE）
- `openglass_firmware/` — ESP32S3 固件（Arduino + FreeRTOS）
  - mem_module：会议（Qwen Realtime WSS）
  - voice_module：语音对话 + 骨传导喇叭（I2S1）
  - gps_module / camera_module / mode_manager / app_control

## 通信协议（App ↔ 固件，TCP）

| 端口 | 用途 |
|---|---|
| 8080 | 照片（4B 长度 + JPEG） |
| 8081 | 会议文字行（UTF-8：`[mm:ss] 原文/中文: ...`） |
| 8082 | 麦克风 PCM 上行（16kHz 16bit） |
| 8083 | TTS PCM 下行（16kHz 16bit） |
| 8085 | GPS 16B 帧（5s） |
| 8090 | 命令（0xAA CMD MODULE PAYLOAD 0x55）+ 状态帧（定长 20B） |

## 构建

- 固件：Arduino IDE 2.x，板型 XIAO ESP32S3 + OPI PSRAM，串口 115200
- App：`cd openglass_app && flutter build apk --release`
  - Android 构建需阿里云镜像（settings.gradle.kts 已配）
  - 依赖：`permission_handler ^11.4.0`（新版需 compileSdk 37）

## 注意

- `config.h` 与 `voice_config.dart` / `vision_service.dart` 中硬编码了 DashScope API key 与 WiFi 凭据（团队成员可见），请勿公开转发。
