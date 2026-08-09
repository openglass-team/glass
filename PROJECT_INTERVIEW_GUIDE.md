# OpenGlass 智能眼镜项目 — App 端技术总结与面试指南

> 本文档以 **App 端（Flutter）开发为主线**，覆盖：项目背景、App 架构设计、每个页面的完整实现细节、通信协议、App 端踩坑记录、面试高频问答与简历亮点。
> 代码：`openglass_app/`（Flutter，Android）；固件端（ESP32S3）作为协作方简要说明。

---

## 1. 项目概述

OpenGlass 是一款**智能眼镜**：ESP32S3 眼镜硬件 + Android 手机 App，通过 **Wi-Fi TCP** 通信（无 BLE），实现四大功能：

| 功能 | 数据流 | App 承担的角色 |
|---|---|---|
| 会议记录 | 眼镜麦克风 → 云端转写翻译 → App 显示 | 接收文字流、显示、本地保存 |
| AI 语音对话 | 眼镜麦 → App → 云端 AI → App → 眼镜喇叭 | **音频双向中转 + WSS 客户端** |
| GPS 定位 | 眼镜 GPS 模块 → App | 解析、地图渲染、轨迹记录导出 |
| 拍照/AI 分析 | 眼镜摄像头 → App | 接收 JPEG、显示、调用视觉大模型 |

**我的职责**：App 端从零开发（Flutter），负责连接管理、全部页面、协议对接、与固件联调及线上问题修复；固件端由队友维护，我参与协议定义与联调。

---

## 2. App 系统架构

```
lib/
├── main.dart                    入口：底部导航 + IndexedStack + 模块开关（乐观更新）
├── services/
│   ├── device_service.dart      核心：TCP 连接管理 + 协议编解码 + 状态分发（单例注入）
│   ├── voice_service.dart       语音对话：8082/8083 音频 + DashScope WSS 客户端
│   ├── voice_config.dart        语音配置（key、URL、模型）
│   └── vision_service.dart      拍照 AI 分析：qwen-vl HTTP 调用
└── pages/
    ├── meeting_page.dart        会议页：8081 文字流 + 历史保存/回看/分享
    ├── voice_page.dart          语音页：状态环 + 对话气泡
    ├── gps_page.dart            GPS 页：高德地图 + 轨迹 + PNG/GPX 导出
    └── camera_page.dart         拍照页：JPEG 接收 + AI 分析展示
```

**分层设计（面试重点）**：
- **页面层（pages）**：纯 UI，接收 Service 回调刷新
- **服务层（services）**：网络、协议、业务逻辑，与 UI 解耦
- 通信方式：**回调注入**（`service.onXxx = handler`），页面 `setState` 刷新——极简原则，未引入 Provider/Bloc 等状态库（页面少、状态简单，避免过度设计）

**核心类 DeviceService（面试重点）**：单例，负责——
1. **自动连接**：固定 IP（1 次）→ `NetworkInterface.list()` 扫描本机网段 → 常见网段（192.168.x.1）回退，逐段尝试直到连上 8090
2. **协议编解码**：命令帧组包/状态帧解析
3. **状态分发**：`onStatusFrame` / `onGpsFrame` / `onMeetingLine` 回调
4. **缓存**：`lastGpsFrame`（页面打开时立即用缓存帧渲染，不等新帧）

---

## 3. App 技术栈（简历用）

Flutter/Dart、TCP Socket（`dart:io`）、WebSocket（`web_socket_channel`）、StreamSubscription 异步流、二进制协议编解码（ByteData/Endian）、base64、flutter_map（高德瓦片）、GCJ-02 坐标转换、RepaintBoundary 截图、share_plus 分享、path_provider 文件存储、Android 构建（Gradle + 阿里云镜像）

---

## 4. 通信协议（App 视角：编解码细节）

### 4.1 端口与角色

| 端口 | App 角色 | 数据 |
|---|---|---|
| 8080 | 读 | 照片（4B 长度前缀 + JPEG） |
| 8081 | 读 | 会议文字行（UTF-8 行协议） |
| 8082 | 写 | 麦克风 PCM（16kHz 16bit mono，640B/帧） |
| 8083 | 读 | TTS PCM（16kHz，App 先重采样） |
| 8085 | 读 | GPS 16B 定长帧 |
| 8090 | 读写 | 命令帧 + 状态帧 |

### 4.2 三种典型协议形态（面试重点：如何解决粘包/半包）

**① 定长帧（状态帧/GPS 帧）**：固定字节数，按长度切片即可。
- 状态帧 20B：`[0xAA][0x10][0xFF] + 4×3B(id,state,栈%) + 4B heap(LE) + [0x55]`
- **经验**：按**位置**校验而非搜索边界字节——payload 里可能恰好出现 0xAA/0x55（曾踩坑，见 §7.1）

**② 长度前缀（照片流）**：先读 4B 长度（LE），再读 N 字节 JPEG。

**③ 行协议（会议文字）**：按 `\n` 切行，每行 UTF-8 解码。注意：
- **UTF-8 多字节字符可能跨包**（半个汉字在上一包）→ 维护**行缓冲**，只按完整 `\n` 切行，残留在缓冲中的字节等下个包到达再解码（曾出现"字被切碎成乱码"，见 §7.6）

### 4.3 命令帧 `[0xAA][CMD][MODULE][PAYLOAD][0x55]`

CMD：0x01 启停 / 0x02 查状态 / 0x03 信息；模块：1=会议 2=语音 3=GPS 4=摄像头。

---

## 5. 页面实现详解（面试重点：每个页面怎么做的）

### 5.1 会议页（meeting_page.dart）

**数据流**：`initState` 轮询等待 `dev.connected` → 自动连接 8081 → `socket.listen` 按行解析 → 追加 UI + 写文件。

**关键实现**：
- **自动连接与重连**：页面打开即等待设备，连接后自动订阅 8081；断线 3s 自动重连（上限 10 次）；**手动断开则不重连**（用户主动行为不打扰）
- **行解析**：`[mm:ss] 原文/中文: text`——按 `\n` 切分 + 行缓冲处理半包；时间戳与类型（原文/中文）正则/前缀解析
- **本地保存**：`getApplicationDocumentsDirectory()/meeting_history.txt` 追加写入（App 私有目录，无需权限）
- **回看**：读取文件历史 + 按日期分组
- **分享**：`share_plus` 分享历史文本
- **实时性**：转写结果增量显示（delta 实时预览），完整结果落盘

### 5.2 语音对话页（voice_page.dart + voice_service.dart）

**架构（App 中转模式）**：App 同时维护 3 条连接：
```
8082 socket(读眼镜麦) → base64 → WSS(输入 pcm 16k) → DashScope Realtime
DashScope ← WSS(输出 pcm 24k) ← App(24k→16k 重采样) → 8083 socket(写喇叭)
```

**voice_service 状态机**：idle → connecting → 聆听中（server_vad 自动检测）→ 回复中（AI 说话）→ 回到聆听中

**关键实现**：
- **麦克风流常驻订阅**：`socket.listen` 一次性订阅，用 `_recording` 标志门控是否转发到 WSS——**不能用 `await for` + break**（break 后流永久中断，这是"按住说话没反应"的根因，见 §7.4）
- **TTS 重采样**：DashScope 输出固定 24kHz，喇叭是 16kHz 配置——App 端线性插值重采样（输出样本 = 输入 × 2/3），否则声音慢 0.67 倍
- **回声抑制策略**：AI 回答期间（`response.text.delta`）暂停转发麦克风，回答完（`response.done`）恢复——防止把 AI 声音当用户输入
- **对话气泡**：`input_audio_transcription.completed`（我的转写）→ `me` 气泡；`response.text.delta` 累积 → `ai` 气泡
- **状态环 UI**：未开始灰色 / 聆听中蓝色 / 回复中绿色，状态由 onState 回调驱动

### 5.3 GPS 页（gps_page.dart）

**数据流**：8085 每 5s 一帧 16B → `ByteData.getFloat32` 解析 WGS-84 坐标 → **GCJ-02 转换** → 高德瓦片地图。

**关键实现**：
- **坐标转换**：GPS 输出 WGS-84，高德底图是 GCJ-02（火星坐标），不转换偏移 ~500m；转换算法：偏移查表 + 迭代逼近（`GpsConverter.wgs84ToGcj02`）
- **地图**：flutter_map + 高德瓦片（`webrd0{0-3}.is.autonavi.com`，GCJ-02 坐标系）；`fallbackUrl` 备用源（wprd 系列）容灾；`maxZoom=18`（高德街道图上限，19 级 404 灰块）
- **流畅度**：瓦片立即显示（无淡入）、轨迹超 600 点抽稀、静止时坐标变化 <5m 不移动地图（避免每 5s 无谓重绘）
- **轨迹**：每帧采样一点，静止 1m 去重；`PolylineLayer` 连线；自动跟随（用户拖动地图即暂停跟随，提供"回到当前位置"按钮）
- **导出图片**：`RepaintBoundary` + `toImage(pixelRatio: 3)` → PNG 保存（path_provider）+ share_plus 分享
- **导出 GPX**：遍历轨迹点生成标准 GPX XML（含时间戳 UTC），两步路/Google Earth 可打开

### 5.4 拍照页（camera_page.dart）

- **接收**：8080 读 4B 长度前缀 → 读 JPEG → `Image.memory` 显示（Uint8List 避免临时文件）
- **AI 分析**：照片 + 用户问题 → `vision_service` 调 DashScope `qwen-vl`（HTTP，兼容 OpenAI 协议）→ 返回文字描述/回答展示

---

## 6. App 端关键设计与难点

### 6.1 连接管理（DeviceService）

- **自动发现**：三层策略——固定 IP（记忆上次成功地址）→ 扫描本机网段全部 .1-.254（`NetworkInterface.list()` 拿本机 IP 推断网段）→ 常见网段回退（192.168.191.x 等）
- **状态维护**：`_connected` + 状态帧超时检测（超时未收到状态帧视为断线）
- **断线恢复**：页面层各自重连（会议页 8081），服务层重连 8090
- **单连接复用**：8090 一条 TCP 承载命令+状态（避免多连接状态不一致）

### 6.2 UI 状态管理

- **IndexedStack 页面常驻**：5 个 Tab 同时挂载，切 Tab 只切换显示——**State 与 socket 订阅不销毁**（否则回到页面要重新连接、丢失实时数据）；代价是所有页面常驻内存（本项目页面轻量，可接受）
- **乐观更新**：点击模块开关立即置位（UI 即时反馈），收到固件状态帧后以回读为准校准（防闪烁）
- **回调驱动**：Service 持有 `onXxx` 回调，页面 setState——数据流单向（固件→Service→页面），避免状态库复杂度

### 6.3 异步与流

- `StreamSubscription`：socket 数据监听，页面 dispose 时取消（防泄漏）
- `async/await` + Future：文件读写、截图、分享
- 音频大数据量：`Uint8List` 直接操作（`ByteData.sublistView` 零拷贝视图）

### 6.4 Android 构建与发布

- **国内镜像**：maven.google.com 超时 → `settings.gradle.kts` 配阿里云镜像
- **依赖锁版本**：`permission_handler ^11.4.0`（新版要求 compileSdk 37，旧环境编不过）
- **版本管理**：`pubspec.yaml` 语义化版本号（主.次.修+构建号），每次发版递增；`versionName`/`versionCode` 自动跟随
- **产物**：release APK（~50MB），`aapt dump badging` 验证版本

---

## 7. App 端踩坑记录（面试最有价值）

### 7.1 状态帧解析错乱
- **现象**：模块开关状态偶尔错误
- **根因**：用 `indexOf` 在字节流里找 0xAA/0x55 定界，**heap 字段恰好等于 0xAA 时整帧错位**
- **解决**：改**定长 20B 按位置解析**，不做边界搜索（§4.2）

### 7.2 切 Tab 数据中断
- **现象**：从会议页切到别页再回来，转写流断了，要手动重连
- **根因**：`body: _tabs[_index]` 切页即销毁页面 State，socket 被 dispose
- **解决**：`IndexedStack` 常驻所有页面（§6.2）

### 7.3 会议页"看不到转写"
- **现象**：串口日志有转写，App 不显示
- **根因**：① 页面不会自动连接 8081（要手动点按钮）；② 页面 State 被销毁（见 7.2）
- **解决**：设备连接后**自动连接** 8081 + 断线自动重连（§5.1）

### 7.4 语音按住说话"没反应"（经典 bug）
- **现象**：按住说话，AI 无任何输入
- **根因**：麦克风流用 `await for` 订阅，`commitAndRespond` 里 `_recording=false` 后 **break 退出循环，流永久中断**——后续说话不再转发
- **解决**：改为 `listen` 一次性订阅 + `_recording` 标志门控转发；交互改为 server_vad 自动检测（用户直接说话）（§5.2）

### 7.5 喇叭无声（多版本 A/B 定位）
- **现象**：AI 有文字回复但喇叭无声
- **排查**：A/B 版本对比定位——`speech_stopped` 事件里暂停转发导致 `_recording` 被环境音误触发后卡死；另外核对服务端输出格式（`pcm` 24kHz 输出需重采样）
- **解决**：回退到基准版本行为（text.delta 暂停 + done 恢复）；**建立行为基准版本**，回归有对照（§5.2）

### 7.6 UTF-8 汉字被切碎
- **现象**：会议转写偶尔出现乱码字符
- **根因**：TCP 分包可能把一个 UTF-8 多字节字符拆到两个包，直接解码出错
- **解决**：行缓冲——只按完整 `\n` 切行，残留在缓冲中的字节等下一包（§4.2③）

### 7.7 开关状态闪烁/不亮
- **现象**：点击开关，亮了一下又弹回
- **根因**：本地状态被滞后的旧状态帧覆盖（乐观值 vs 回读值冲突）
- **解决**：乐观更新 + 回读校准（收到与乐观值一致的状态帧后清除 pending）（§6.2）

### 7.8 地图瓦片灰块
- **现象**：地图部分区域灰色块
- **根因**：`maxZoom=19` 超过高德街道图上限（18 级）→ 404；单瓦片源故障无容灾
- **解决**：`maxZoom=18` + `fallbackUrl` 备用源 + 失败瓦片 `evictErrorTileStrategy.dispose`（§5.3）

### 7.9 地图缩放卡顿
- **解决**：瓦片立即显示（`TileDisplay.instantaneous`）、轨迹超 600 点抽稀、坐标变化 <5m 不移动地图（§5.3）

### 7.10 Android 构建环境
- maven 超时 → 阿里云镜像；`permission_handler` 锁版本；Gradle wrapper 证书问题 → 复用本地 `.gradle` 缓存

---

## 8. App 面试模拟问答（高频）

**Q0：App 用什么语言写的？为什么选 Flutter？**
A：Dart 语言 + Flutter 框架。选择理由分四层：
① **项目实际**：集成的四个开源仓库中 App 端原本就是 Flutter，沿用技术栈可复用协议与逻辑代码，集成成本最低；本项目是"纯 TCP/WSS 实时数据展示工具"，Flutter 的 `dart:io`（Socket/WebSocket 标准库原生支持）与响应式 UI 完美匹配。
② **性能**：自绘渲染引擎（Skia/Impeller）不依赖系统控件，60fps 流畅（地图缩放、轨迹实时绘制）；AOT 编译发布版跑原生机器码，无桥接层——对比 React Native 的 JS 桥接，处理音频字节流（16kHz 采集、24k→16k 重采样）无额外开销。
③ **效率**：Hot Reload 秒级调试 UI；Widget 组合式开发；单一代码库未来可出 iOS。
④ **生态**：flutter_map / share_plus / path_provider / web_socket_channel 等库齐全。
对比：原生 Android 只覆盖单平台且开发慢；React Native 桥接层性能损耗；Flutter 是性能+效率+跨平台的最佳平衡。
**追问：Flutter 渲染原理？** Widget 树 → Element 树 → RenderObject 树，自绘引擎（Skia/Impeller）直接画到 GPU，不依赖系统原生控件，因此跨平台表现一致。

**Q1：Flutter 状态管理用的什么？为什么不用 Provider/Bloc？**
A：项目页面少（4 页）、状态简单，用 `setState` + 服务层回调注入即可，避免过度设计。Service 类（DeviceService/VoiceService）持有数据与网络逻辑，通过 `onXxx` 回调通知页面刷新——单向数据流，可读性好，也便于单元测试服务层。如果后续页面变多、状态复杂，会引入 Riverpod。

**Q2：TCP 粘包/半包怎么处理的？**
A：三种协议形态分别处理：定长帧按长度切片（状态帧 20B、GPS 帧 16B）；长度前缀（照片 4B+JPEG）；行协议（会议文字）用行缓冲按 `\n` 切分，处理 UTF-8 跨包。边界字节不靠搜索，按位置解析（payload 可能恰好包含帧头帧尾字节）。

**Q3：断线重连怎么设计？**
A：分层：DeviceService 重连 8090 命令通道；会议页重连 8081 数据通道（3s 重试，上限 10 次）；手动断开不重连（用户主动行为）。页面在设备未连接时轮询等待，连接后自动订阅。

**Q4：为什么用 IndexedStack？有什么代价？**
A：切 Tab 不销毁页面 State，socket 订阅保持存活，回到页面立即看到实时数据。代价是所有页面常驻内存、初始化提前（本项目页面轻量可接受）；若页面重可改用懒加载 + 状态提升。

**Q5：音频数据流怎么在 App 里流转的？**
A：两条 socket + 一条 WSS：8082 读眼镜麦克风 PCM → base64 后 WSS 上行；WSS 下行音频（24kHz）→ 线性插值重采样到 16kHz → 写 8083 给喇叭。麦克风流用 `listen` 常驻订阅 + 标志门控转发，保证会话期间不中断。

**Q6：地图坐标偏移问题怎么解决的？**
A：GPS 输出 WGS-84，高德瓦片是 GCJ-02 加密坐标（法规要求），不转换偏移约 500m。实现 `wgs84ToGcj02` 转换（偏移迭代逼近），所有上图的坐标先转换。

**Q7：图片/文件导出怎么做的？**
A：轨迹图用 `RepaintBoundary` 截取地图 Widget → `toImage(pixelRatio:3)` → PNG；GPX 手写 XML。文件存 `getApplicationDocumentsDirectory()`（App 私有目录，无需存储权限），用 share_plus 分享。

**Q8：如何保证 UI 与真实设备状态一致？**
A：乐观更新 + 回读校准：点击立即置位（即时反馈），固件状态帧（每 5s/状态变化）回读后校准；同时用 pending 标记区分"本地乐观值"与"真实值"，收到一致帧后清除。

**Q9：异步任务怎么防内存泄漏？**
A：`StreamSubscription` 在 `dispose()` 里 `cancel()`；Service 回调在页面销毁后置空；异步方法（截图/写文件）后检查 `mounted` 再 `setState`。

**Q10：项目里你最有成就感/印象最深的是什么？**
A：语音"按住说话没反应"和"喇叭无声"两个问题——都是**现象明确但链路长**（眼镜→App→云端→App→眼镜），通过分环节打点（转发字节统计、A/B 版本回退、字段格式核对）最终定位：一个是流被 break 永久中断，一个是误触发导致转发卡死。解决后建立了"行为基准版本 + 回归对照"的调试方法，后续所有改动先对基准。

---

## 9. 简历亮点（App 端，可直接使用）

- **Flutter 全栈开发**：从零实现智能眼镜 Android App——自动设备发现/连接、多路 TCP 协议设计（定长帧/长度前缀/行协议，粘包处理）、4 个功能页面、文件存储与分享
- **实时音频链路**：对接阿里云 DashScope Realtime WebSocket，实现双向音频中转（16kHz 采集 → 云端 → 24kHz TTS 重采样 16kHz），server_vad 语音对话 + 回声抑制
- **地图与轨迹**：flutter_map + 高德瓦片，GCJ-02 坐标转换，轨迹记录与 PNG/GPX 双格式导出
- **工程质量**：断线自动重连、乐观更新+回读校准、UTF-8 半包处理、页面常驻（IndexedStack）、语义化版本管理与发版验证（aapt）；解决 10+ 类线上问题

---

## 10. 待办与可扩展方向（面试可聊）

- GPS 室外实测轨迹（室内无法定位）
- 语音回声抑制优化（当前靠暂停转发，体验一般；可调研 AEC 算法）
- 引入轻量状态管理（Riverpod）与单元测试
- 轨迹历史持久化与多日回看
- 多语言/国际化、深色模式
- 消息推送（会议转写完成通知）
