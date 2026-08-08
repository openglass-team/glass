// ============================================================
// gps_module — GPS 模块 (来自 gps 仓库 firmware/gps_handler)
// 架构: GT-U8 → Serial2(9600) → TinyGPSPlus 解析
//       → TCP 8085 推送 (16B 二进制包, gps 仓库协议)
// 说明: onenet_handler (OneNET MQTT) 依赖 PubSubClient 外部库,
//       为隔离与稳定本集成未包含, 需要时按 gps 仓库自行添加。
// ============================================================
#pragma once

// 创建 GPS 模块任务 (由主入口调用)
void gps_module_create_task(void);

// 任务函数
void gps_task(void* param);
