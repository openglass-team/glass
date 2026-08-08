# OpenGlass 四合一固件 (FreeRTOS 多任务集成)

基于 **openglass-team 四个仓库**的代码集成，运行在 **XIAO ESP32S3 Sense**：

| 模块 | 来源仓库 | 功能 |
|---|---|---|
| 会议记录 (mem) | `openglass-team/mem` | PDM 麦克风 → WSS 直连 DashScope Qwen3.5 Realtime，十国语言实时译汉 |
| AI 语音对话 (voice) | `openglass-team/AI-voice-chat` | ESP32 麦克风 → TCP 8082 → App(Qwen) → TCP 8083 → 骨传导喇叭 (MAX98357A) |
| GPS 导航 (gps) | `openglass-team/gps` | GT-U8 → TinyGPSPlus → BLE 19B10003 推送坐标 |
| 摄像头 (camera) | `openglass-team/ai_camera_firmware` | OV2640 → TCP 8080 照片流 (JPEG, ~5FPS) |

## 架构

```
openglass_firmware.ino   主入口: 硬件初始化 + 创建全部 FreeRTOS 任务
config.h                 集中配置: WiFi/API Key/引脚/端口/栈大小/优先级/协议
mode_manager             模块状态机 + 事件组启停 + mem/voice 麦克风互斥仲裁
app_control              命令帧解析 + TCP 8090 + 状态上报 + 栈水位监控
ble_comm                 BLE 服务: GPS/IP/命令/状态 特征
mem_module               会议任务 (memTask + wsRxTask)
voice_module             语音任务 (voiceTask + audioOutTask)
gps_module               GPS 任务 (gpsTask)
camera_module            摄像头任务 (cameraTask)
bone_speaker             I2S1 骨传导喇叭驱动 (来自 AI-voice-chat)
camera_pins              OV2640 引脚 (来自 ai_camera_firmware)
TinyGPSPlus/             GPS 解析库 (来自 gps 仓库)
```

## FreeRTOS 任务与栈配置 (config.h)

| 任务 | 优先级 | 栈大小 (字) | 核心 | 启停方式 |
|---|---|---|---|---|
| appCtrl | 5 | 4096 | 1 | 常驻 (命令处理) |
| stackMon | 1 | 2048 | 0 | 常驻 (栈水位监控) |
| memTask | 4 | 8192 | 0 | 事件组 |
| memWsRx | 5 | 8192 | 0 | 事件组 (WSS 解析) |
| voiceTask | 4 | 8192 | 0 | 事件组 |
| audioOut | 6 | 4096 | 1 | 事件组 (喇叭播放) |
| gpsTask | 2 | 4096 | 1 | 事件组 |
| camTask | 3 | 8192 | 1 | 事件组 |

### 堆栈溢出防护
- 所有栈大小在 `config.h` 显式配置，附依据注释（TLS 任务 8K+、esp_camera 深调用 8K）
- `vApplicationStackOverflowHook`（主入口）：检测到溢出 → 打印任务名 → 停用全部模块进入安全态
- `stackMonTask` 每 5s 读取 `uxTaskGetStackHighWaterMark`，剩余 <10% 串口告警，并经状态帧上报 App

### 代码功能隔离
- 每模块独立 `.cpp` + 独立任务 + 独立事件组；启停时模块自行初始化/清理资源
- **互斥规则**：I2S0 PDM 麦克风被 mem/voice 共享 → `mode_manager` 仲裁，启用其一自动停用另一个
- I2S0 驱动由主入口一次性安装（mem 仓库配置），避免反复 install/uninstall
- 停用即释放：mem 断 WSS、voice 关 TCP + `speaker.end()`、camera `esp_camera_deinit()`

## 命令协议 (App ↔ 固件)

帧格式: `[0xAA][CMD][MODULE][PAYLOAD...][0x55]`

| CMD | 名称 | 说明 |
|---|---|---|
| 0x01 | 模块启停 | MODULE=1..4/0xFF, PAYLOAD[0]=0停/1启 |
| 0x02 | 查询状态 | 固件回 0x10 状态帧 |
| 0x03 | 查询固件信息 | 回文本行 |
| 0x10 | 状态上报 | `[0xAA][0x10][0xFF]` + 4×(id,state,栈剩余%) + freeHeap(4B LE) + `[0x55]` |

通道: **TCP 8090**（命令/状态）/ **串口**（`1`-`4` 切换模块，`s` 状态）

模块 ID: 1=会议 2=语音对话 3=GPS 4=摄像头

## 数据端口

| 端口 | 方向 | 协议 | 模块 |
|---|---|---|---|
| 8080 | ESP32→App | [4B 长度 LE][JPEG] | camera |
| 8081 | ESP32→App | UTF-8 文字行 `[mm:ss] 原文/中文: ...` | mem |
| 8082 | ESP32→App | PCM 16kHz/16bit | voice |
| 8083 | App→ESP32 | PCM 16kHz/16bit → 骨传导喇叭 | voice |
| 8085 | ESP32→App | GPS 16B 帧（5s 周期，gps 仓库协议） | gps |
| 8090 | 双向 | 命令帧 | 控制 |

## 硬件接线 (XIAO ESP32S3 Sense)

| 外设 | 引脚 |
|---|---|
| PDM 麦克风 (板载) | DATA=41, CLK=42 |
| OV2640 (板载) | 见 camera_pins.h |
| GPS GT-U8 | RX=1, TX=0, 9600bps |
| MAX98357A + HC-13MM 骨传导喇叭 | BCLK=4, LRC=6, DIN=5 |

## 构建与烧录 (Arduino IDE)

1. Arduino IDE 安装 **ESP32 开发板包 2.0.17**（中国镜像 arduino-cn）
2. 打开 `openglass_firmware.ino`
3. 开发板选择 **Seeed XIAO ESP32S3**，PSRAM 选 **OPI PSRAM**
4. 修改 `config.h` 顶部: WiFi 账号密码、`DASHSCOPE_API_KEY`（必改！）
5. 上传并打开串口监视器 (115200)

> 无第三方库依赖（WiFiClientSecure/esp_camera 均为 Arduino-ESP32 核心自带；
> TinyGPSPlus 已内置在 `TinyGPSPlus/src/`）。

## 使用

1. 手机 App（`openglass_app`）启动后**自动 TCP 连接** 192.168.96.140（8090 命令 + 8085 GPS）
2. 「模块」页开关四个功能模块（会议/对话/GPS/摄像头）
3. 「会议」页连接 8081 看实时转写；「照片」页连接 8080 看画面；
   「GPS」页看坐标（含 GCJ-02 转换）；「对话」页按住说话（需配 DashScope Key）

## 与四仓库的差异（仅为集成所需的适配）

- 会议文字新增 TCP 8081 输出（原 mem 仓库仅串口打印）
- 命令/状态通道 TCP 8090、GPS 独立 TCP 8085 为集成新增
- **BLE 已彻底移除**（全部走 TCP）
- OneNET MQTT 未包含（依赖未安装的 PubSubClient 库，需要时按 gps 仓库自行添加）
- mem/voice 共享的 I2S0 由主入口统一初始化（原各仓库各自初始化）
