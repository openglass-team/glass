# OpenGlass 智能眼镜项目 — 技术总结与面试指南

> 本文档覆盖项目全部技术点、架构设计、通信协议、踩坑记录与面试高频问题，用于简历准备与全面了解项目。
> 项目代码：App `openglass_app/`（Flutter）+ 固件 `openglass_firmware/`（ESP32S3 Arduino + FreeRTOS）

---

## 1. 项目概述

OpenGlass 是一款**智能眼镜**，将四套独立硬件能力集成到一副眼镜形态的设备上，通过手机 App 控制与展示：

| 功能 | 硬件 | 说明 |
|---|---|---|
| 会议记录 | PDM 麦克风 + Wi-Fi | 实时语音转写（ASR）+ 多语言翻译成中文，本地保存 |
| AI 语音对话 | PDM 麦克风 + 骨传导喇叭 | 与云端大模型实时语音对话（边说边答） |
| GPS 定位 | GT-U8 GPS 模块 | 实时定位 + 地图显示 + 轨迹记录导出 |
| 拍照/AI 分析 | OV2640 摄像头 | 拍照 + 云端视觉大模型图像理解 |

**形态**：ESP32S3 开发板（XIAO ESP32S3 Sense）→ 眼镜框架；手机 App 通过 **Wi-Fi TCP** 与眼镜通信（无 BLE）。

**我的角色**：从四个独立开源仓库（mem / AI-voice-chat / gps / ai_camera_firmware）出发，完成固件多任务集成、App 从零实现（Flutter）、全链路联调与大量线上 bug 修复。

---

## 2. 系统架构

```
┌───────────────────────── 手机 (Flutter App) ─────────────────────────┐
│ 会议页 │ 语音页 │ GPS页 │ 拍照页 │ 设置/连接管理                        │
│    └── IndexedStack 保持各页 State 常驻，切 Tab 不中断数据流           │
│ 设备服务 DeviceService（TCP 客户端，自动连接/重连）                    │
└───────────────┬──────────────────────────────────────────────────────┘
                │ Wi-Fi（手机热点/路由器局域网）
┌───────────────▼──────────────────────────────────────────────────────┐
│ ESP32S3 固件（Arduino + FreeRTOS 多任务，双核 240MHz，8MB PSRAM）     │
│ ┌───────────┐ ┌────────────┐ ┌──────────┐ ┌────────────┐            │
│ │ memTask   │ │ voiceTask  │ │ gpsTask  │ │ cameraTask │            │
│ │ wsRxTask  │ │ audioOut   │ │          │ │            │            │
│ │ wsConnTask│ │ (核1)      │ │ (核1)    │ │            │            │
│ └─────┬─────┘ └─────┬──────┘ └────┬─────┘ └─────┬──────┘            │
│       └─────────────┴──────┬──────┴─────────────┘                    │
│                     mode_manager（事件组 + active 标志）              │
│                     app_control（TCP 8090 命令 + 状态帧）             │
│                     serial_log（全局串口互斥锁）                      │
└──────────────────────────────────────────────────────────────────────┘
```

### 2.1 固件端（ESP32S3）

- **框架**：Arduino（ESP32 core）+ 显式 FreeRTOS API（`xTaskCreatePinnedToCore` / `xEventGroup` / `xSemaphore` / `xQueue`）
- **双核分配**：音频任务（voiceTask/audioOut）绑核 0，GPS/摄像头绑核 1，音频与重活隔离
- **模块化**：`mode_manager` 统一管理 4 个模块（会议/语音/GPS/摄像头）的启停、状态机、事件分发
- **麦克风互斥**：会议与语音共用同一个 PDM 麦克风（I2S0），同一时刻只允许一个模块使用

### 2.2 App 端（Flutter）

- **纯 TCP**：无 BLE、无蓝牙权限问题；Android 15 的 BLE 权限弹窗在部分国产 ROM（iQOO）不出现是弃用 BLE 的直接原因
- **自动连接**：固定 IP 尝试 → 扫描本机网段（NetworkInterface）→ 常见网段回退，全程自动
- **页面常驻**：`IndexedStack` 保持 5 个 Tab 的 State，切页不销毁 socket 连接
- **模块开关**：乐观更新 + 状态帧回读校准（避免开关闪烁）

---

## 3. 技术栈总览（简历用）

**嵌入式**：ESP32-S3（Xtensa LX7 双核 240MHz）、FreeRTOS（任务/事件组/互斥锁/队列）、Arduino-ESP32、I2S（PDM 麦克风 + DAC 喇叭）、Wi-Fi（STA 模式）、TCP Server、WebSocket Client（WSS）、TinyGPSPlus、OV2640（DVP/JPEG）

**App**：Flutter/Dart、TCP Socket、WebSocket（wss）、JSON、base64、RepaintBoundary 截图、GPX/PNG 导出、OpenStreetMap/高德瓦片渲染（flutter_map）、GCJ-02 坐标转换、Android 构建（Gradle、阿里云镜像、权限管理）

**云端**：阿里云 DashScope（通义千问）Realtime API（WebSocket）、qwen-vl 视觉模型、兼容 OpenAI 协议

---

## 4. 通信协议（面试必问）

### 4.1 端口规划（App ↔ 固件，均为 TCP）

| 端口 | 方向 | 内容 | 来源仓库 |
|---|---|---|---|
| 8080 | 固件→App | 照片流（4B 长度前缀 + JPEG） | ai_camera_firmware |
| 8081 | 固件→App | 会议文字行（UTF-8：`[mm:ss] 原文/中文: ...`） | mem |
| 8082 | App→固件 | 麦克风 PCM 上行（16kHz 16bit mono） | AI-voice-chat |
| 8083 | 固件→App | TTS PCM 下行（16kHz 16bit mono） | AI-voice-chat |
| 8085 | 固件→App | GPS 帧（16B 定长，每 5s） | gps |
| 8090 | 双向 | 命令帧 + 状态帧 | 集成层（自研） |

### 4.2 命令帧 `[0xAA][CMD][MODULE][PAYLOAD...][0x55]`

- `CMD 0x01` 启停、`0x02` 查状态、`0x03` 信息、`0x10` 状态上报
- 模块 ID：1=会议 2=语音 3=GPS 4=摄像头

### 4.3 状态帧（20B 定长）`[0xAA][0x10][0xFF] + 4×3B 模块状态 + 4B heap(LE) + [0x55]`

- 每 3B：模块 id + state + 栈使用率%
- **关键经验**：按**位置**解析而不是搜索 0xAA/0x55——payload 中可能恰好出现这两个字节，搜索会导致帧错乱（曾踩坑，见 §7.4）

### 4.4 GPS 帧（16B 定长）

`[0-1] frame_count`、`[2] fix`、`[3] sats`、`[4-7] lat`(float32)、`[8-11] lng`(float32)、`[12-15] speed`(float32)

### 4.5 会议文字行协议

- 固件解析 WSS 返回的 ASR 增量/完整结果与翻译结果
- **增量（delta）**：实时预览；**完整（final）**：带 `[mm:ss]` 时间戳成行输出
- App 按行读取 UTF-8，追加显示并写入本地 `meeting_history.txt`

---

## 5. 核心功能模块详解

### 5.1 会议记录（mem_module）

**架构**：固件**直连**阿里云 DashScope Realtime WSS（`qwen3.5-omni-plus-realtime`，支持 16 种语言转写 + 翻译成中文），App 只接收文字流，不参与音频转发。

```
PDM麦 → I2S0 → memTask(20ms/帧 320样本) → 队列 → WSS 上行(base64)
WSS 下行 → wsRxTask(解析事件) → resultQueue → memTask(分发/打印/TCP 8081)
WSS 连接 → wsConnTask(独立任务, 避免阻塞音频)
```

**三个任务各司其职**（面试重点）：
- `memTask`：采样、打包、发送、结果分发
- `wsRxTask`：专用接收任务（WSS 有大量下行事件，不能与采样共用任务）
- `wsConnTask`：断线自动重连（5s 重试），不阻塞主流程

**WSS 事件流**：`input_audio_buffer.append`（上行）→ `conversation.item.input_audio_transcription.completed`（我的转写）→ `response.text.delta/done`（AI 翻译）。

### 5.2 AI 语音对话（voice_module）

**架构**：与会议不同——**App 中转**：App 连 DashScope Realtime WSS，固件只做音频管道（麦克风→8082、8083→喇叭）。

```
ESP32 麦 → 8082 → App → WSS(输入 pcm 16k) → DashScope
DashScope → WSS(输出 pcm 24k) → App(重采样16k) → 8083 → ESP32 I2S1 → 骨传导喇叭
```

**关键点**：
- **输入格式** `pcm`（16kHz 16bit）；**输出格式** `pcm`（官方固定 24kHz）→ App 需 24k→16k 线性重采样再发喇叭（否则播放速度变慢 0.67 倍）
- **server_vad**：服务端语音端点检测，用户直接说话即可，无需按键
- **暂停策略（血泪教训）**：AI 回答期间若继续转发麦克风，会把 AI 的声音当用户输入（回声）；正确做法是 `response.text.delta` 时暂停转发、`response.done` 时恢复；**不要**在 `speech_stopped` 时暂停（实测导致喇叭永久无声，见 §7.9）

### 5.3 GPS 定位与轨迹（gps_module + GPS 页）

- 固件：TinyGPSPlus 解析 NMEA（Serial2 9600），每 5s 推 16B 帧
- App：解析 → **WGS-84 → GCJ-02 坐标转换**（国测局偏移，否则高德地图偏移 ~500m）→ 高德瓦片地图（flutter_map）
- **轨迹**：每收到一帧采样一个点（静止 1m 去重），与上一点连线；超 600 点自动抽稀
- **导出**：RepaintBoundary 截地图 PNG（3x 高清）+ GPX 标准轨迹文件（含时间戳，两步路/Google Earth 可用）

### 5.4 拍照与 AI 分析（camera_module + 拍照页）

- OV2640 → JPEG → TCP 8080（4B 长度前缀，解决粘包）
- App 显示照片 → 可选调用 DashScope `qwen-vl`（HTTP 兼容 OpenAI 协议）做图像理解，返回文字描述

---

## 6. 关键设计与难点（面试重点展开）

### 6.1 多任务并发与同步（FreeRTOS）

- **事件组**（`xEventGroup`）：模块启停事件；**注意**：`xEventGroupWaitBits` 会**清除事件位**，若用事件位判断"是否启用"会导致状态判断错误——**用独立的 active 标志位 + 事件只做通知**（§7.1）
- **互斥锁**（`xSemaphoreCreateMutex`）：保护共享资源（WSS 对象、串口）
- **队列**（`xQueue`）：任务间传递音频帧/结果
- **任务栈**：每个任务显式指定栈大小（如 STACK_MEM 等），并有 **stackMon 监控**（栈使用率随状态帧上报 App）

### 6.2 音频链路（I2S + DMA）

- PDM 麦克风 16kHz 16bit mono，20ms/帧 = 320 样本 = 640B；理论帧率 **50 f/s**
- **采样节奏由 `i2s_read` 阻塞超时决定**，任务循环中不能有额外 delay 拖慢节奏（曾因 50ms 事件等待导致实测帧率只有 19~24 f/s，改为非阻塞事件检查后恢复 50 f/s，见 §7.8）
- 环形缓冲（1s）解耦 8083 接收与喇叭播放

### 6.3 串口调试（多任务打印）

- 多任务并发 `Serial.print` **无锁** → 输出字节交错/截断/UTF-8 乱码（`[WSS] sessio`、`[MEM] TC`）
- 解决：**全局串口互斥锁** `serial_log.h`（LOGLN/LOGF 宏），所有模块统一走锁；ISR 钩子除外（不能取锁）
- **转写 delta 打印**：增量分片逐块打印会切碎中文（UTF-8 多字节）；改为**累积缓冲 + 首片打前缀 + 完整结果换行输出**

### 6.4 坐标与地图（GCJ-02）

- GPS 输出 WGS-84，高德瓦片是 GCJ-02 加密坐标系，必须转换（火星坐标偏移约 500m）
- 高德瓦片公开端点（webrd0{0-3}.is.autonavi.com）无需 key；`fallbackUrl`（wprd 系列）做容灾；`maxZoom=18`（高德街道图最高 18 级，19 级请求 404 显示灰块）

### 6.5 Flutter 状态与连接

- **IndexedStack**：切 Tab 不销毁页面 State（否则 socket 被 dispose，回到页面要重连）
- **乐观更新 + 回读校准**：点击开关先本地置位（即时反馈），收到固件状态帧后校准真实状态
- **自动重连**：设备连接前页面轮询等待；断线 3s 重试（手动断开除外）

### 6.6 Android 构建环境

- 国内访问 maven.google.com 超时 → Gradle 配阿里云镜像
- `permission_handler` 必须锁 `^11.4.0`（新版要求 compileSdk 37，旧环境编译不过）

---

## 7. 踩坑记录（Bug 与解决方案）——面试最有价值的部分

### 7.1 模块永不激活（事件位被清除）
- **现象**：开启模块后任务不启动
- **根因**：`xEventGroupWaitBits` 返回时清除事件位，后续 `module_is_enabled` 用事件位判断恒为 false
- **解决**：事件只做"通知"，启用状态用独立 `active` 标志位

### 7.2 无限刷屏（指针恒真）
- **现象**：停用分支条件 `|| s_wsEvents`（指针永远非空）→ WSS stopped 无限打印
- **解决**：去掉恒真条件

### 7.3 WSS 连接阻塞任务
- **现象**：WSS 握手/重连阻塞音频采样，开关操作卡顿
- **解决**：独立 `wsConnTask` 专管连接与重连（5s 重试）

### 7.4 状态帧解析错乱
- **现象**：App 用 `indexOf` 找 0xAA/0x55 边界，heap 字节恰好等于 0xAA 时整帧错位
- **解决**：改**定长 20B 按位置解析**，不做搜索

### 7.5 模块重复激活重复连接
- **现象**：重复点击开关 → 重复创建连接/任务
- **解决**：`module_set_enabled` 幂等（已启用则忽略）

### 7.6 串口日志交错/乱码
- **现象**：`[WSS] sessio`、`[MEM] TC` 截断、`[TRANS] 坏[TRANS] 蛋。`、`[00:25] 原�` 乱码
- **根因**：多任务并发 `Serial.print` 无锁，字节级交错；UTF-8 多字节字符被切碎
- **解决**：`serial_log.h` 全局互斥锁宏；delta 累积打印（§6.3）

### 7.7 会议转写一行内多个前缀/时间戳穿插
- **现象**：一行文本被拆成 `[00:12] 中` + 多个 `[TRANS]` 前缀
- **根因**：增量分片逐块打印，且每块都打前缀
- **解决**：`printDelta` 累积式——首片打前缀、续片拼接、final 完整输出

### 7.8 麦克风推流帧率不足
- **现象**：`mic tx 19 f/s`（预期 50）
- **根因**：任务循环 `xEventGroupWaitBits(50ms)` 阻塞 + 2ms delay，把 20ms 采样节奏拖成 55ms
- **解决**：事件检查改非阻塞（超时 0），采样节奏由 `i2s_read` 阻塞超时（50ms）决定；循环尾去掉 delay（停用分支保留 50ms 防空转）

### 7.9 语音喇叭无声（三次版本回退）
- **现象**：AI 有文字回复但喇叭无声
- **排查**：A/B 测试定位到 `speech_stopped` 暂停转发逻辑——环境音误触发 `speech_stopped` 后 `_recording` 永久卡死，后续音频全丢；另外服务端音频事件字段/格式（`pcm16` vs `pcm`、24kHz 输出）也要逐一核对
- **解决**：回退到 1.0.19+20 行为（`text.delta` 暂停 + `response.done` 恢复），喇叭恢复正常——**基准版本意识**（每个版本记录行为基线，回归时快速二分定位）

### 7.10 语音按住说话"没反应"
- **现象**：按住说话，AI 无任何输入
- **根因**：`await for` 订阅麦克风流是**一次性**的，`commitAndRespond` 里 `_recording=false` 后循环 break，流永久中断
- **解决**：改为单次 `listen` 订阅 + `_recording` 门控转发（订阅常驻，开关只控制转发标志）

### 7.11 地图瓦片灰块
- **现象**：地图部分区域灰色块
- **根因**：`maxZoom=19` 超过高德街道图上限（18 级）→ 404；单瓦片源故障无容灾
- **解决**：`maxZoom=18`；`fallbackUrl` 备用源（wprd）；失败瓦片 `evictErrorTileStrategy.dispose` 移除

### 7.12 地图缩放卡顿
- **解决**：瓦片立即显示（`TileDisplay.instantaneous` 无淡入）、限制层级范围、轨迹超 600 点抽稀、静止时坐标变化 <5m 不移动地图（避免每 5s 无谓重绘）

### 7.13 Android 构建环境坑
- maven 超时 → 阿里云镜像；`permission_handler` 版本锁；Gradle wrapper 证书问题 → 复用本地 `.gradle` 缓存

---

## 8. 面试模拟问答（Q&A）

**Q1：为什么传输层用 TCP 而不是 BLE？**
A：① 音频实时性——BLE 4.x 理论 2Mbps 实际吞吐约 100-200KB/s，且固定 MTU 分片、延迟抖动大，无法稳定承载 32KB/s 的双向 PCM 流；② Android 15 对 BLE 权限收紧，国产 ROM（iQOO）权限弹窗不出现导致无法授权；③ 手机与眼镜同处一个热点/局域网，TCP 更简单可靠；④ 支持同时 6 条独立数据流（照片/文字/音频×2/GPS/命令）。

**Q2：为什么会议模式固件直连 WSS，而语音模式 App 中转？两种架构的取舍？**
A：会议场景 App 可能切后台/息屏，固件直连保证记录不中断；语音场景需要 App 参与 UI 交互与音频转发，且复用原仓库架构。固件直连的代价是固件要承担 TLS 握手和 WS 协议解析（内存/栈开销），App 中转则多一跳 TCP（局域网内延迟可忽略）。

**Q3：ESP32 双核怎么用？任务怎么分配？**
A：`xTaskCreatePinnedToCore` 显式绑核：音频采样与 TTS 播放（实时性要求高）绑核 0，GPS 解析与摄像头绑核 1，避免音频被非实时任务抢占；连接管理（WSS）单独任务避免阻塞。

**Q4：多任务之间怎么同步？遇到过什么问题？**
A：事件组（启停通知）+ 互斥锁（共享对象）+ 队列（数据传递）。坑：事件组 wait 会清位，不能拿事件位当状态判断，要用独立标志位（§7.1）。

**Q5：音频流实时性怎么保证？帧率怎么调？**
A：I2S DMA 硬件缓冲，任务按 20ms 节奏 `i2s_read` 阻塞读取 640B；关键是采样节奏由读取调用决定，任务循环里不能有额外的阻塞/delay（曾因 50ms 事件等待导致帧率掉到 19f/s，§7.8）。推流统计（f/s、dropped）打日志监控。

**Q6：多任务下串口日志乱码怎么排查/解决？**
A：多任务并发写串口无锁 → 字节交错 + UTF-8 被切碎。全局互斥锁宏统一所有日志输出；增量文本累积到完整结果再打印（§7.6）。

**Q7：为什么坐标要转换？WGS-84 和 GCJ-02 区别？**
A：GPS 卫星给 WGS-84 经纬度；中国法规要求地图数据加密（GCJ-02，俗称火星坐标），高德等国内地图瓦片是 GCJ-02。不转换偏差约 500m。实现：查表/迭代法偏移转换。

**Q8：断线重连怎么设计？**
A：分层——固件侧 WSS 独立连接任务 5s 重试；App 侧 TCP 断线 3s 自动重连（手动断开除外）；页面在设备未连接时轮询等待，连接后自动订阅数据流。

**Q9：Flutter 页面切 Tab 数据不中断怎么实现？**
A：`IndexedStack` 同时挂载所有页面，切 Tab 只切换显示，State 与 socket 订阅保持存活；代价是所有页面常驻内存（本项目页面轻量可接受）。

**Q10：如何保证模块开关状态显示准确？**
A：乐观更新（点击立即反馈）+ 固件状态帧回读校准（每 5s 或状态变化时上报），App 以回读为准修正本地状态。

**Q11：项目如何调试嵌入式端？**
A：串口日志（带时间戳、模块前缀、互斥锁防交错）；每 5s 状态帧上报栈使用率/堆内存到 App（stackMon）；推流帧率统计；A/B 版本对比定位回归（如喇叭无声问题）。

**Q12：说一个你印象最深的 bug。**
A：语音喇叭无声。现象是 AI 有文字回复但喇叭不响，经历了三个版本才定位——先怀疑事件字段格式（pcm16/pcm），再怀疑 server_vad 事件，最后通过**版本 A/B 回退**定位到 `speech_stopped` 处理逻辑：环境音误触发后 `_recording` 卡死导致后续音频全丢。解决后建立"行为基准版本"概念，后续回归有明确对照。

---

## 9. 简历亮点提炼（可直接使用）

- **嵌入式**：ESP32-S3 + FreeRTOS 多任务架构，实现 4 模块并发（音频实时推流 50f/s 稳定、WSS 长连接容灾重连）；自研串口日志互斥锁解决多任务日志错乱
- **AI 应用**：对接阿里云 DashScope Realtime API（WebSocket），实现会议实时转写+多语言翻译、语音对话（VAD + TTS 重采样 24k→16k）
- **App**：Flutter 全栈——TCP 多路复用协议设计（6 端口/定长帧/粘包处理）、自动发现与重连、地图渲染与轨迹导出（GCJ-02、PNG/GPX）
- **工程**：完整闭环——设计→实现→联调→上线，大量线上问题定位与修复（13 类典型 bug），版本管理与行为基准回归

---

## 10. 待办与可扩展方向（面试可聊）

- GPS 室外实测轨迹（当前室内无法定位）
- 语音模式尝试服务端 VAD 自适应降噪（当前回声抑制靠暂停转发，体验一般）
- 会议记录 App 端语音合成回放
- 轨迹历史持久化与多日回看
- 电池/功耗优化（当前未做低功耗策略）
- 多设备接入（当前单 App 单眼镜）
