// ============================================================
// app_control — App 命令通道 (TCP 8090 + 串口)
// 帧协议: [0xAA][CMD][MODULE][PAYLOAD...][0x55]
//   CMD 0x01 模块启停   payload[0]: 0=停 1=启
//   CMD 0x02 查询状态   → 固件回 CMD_STATUS_REPORT 帧
//   CMD 0x03 查询固件信息 → 回文本行
//   CMD 0x10 状态上报(固件→App)
// 状态帧 payload:
//   [0xAA][0x10][0xFF]
//   4 × (module_id, state, stack_high_water_pct)
//   [free_heap 4B LE]
//   [0x55]
// ============================================================
#pragma once

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

// 初始化命令通道 (不依赖 WiFi/BLE, 幂等)
void app_control_init(void);

// AppCtrl 任务主循环 (TCP 8090 accept + 帧处理 + 周期状态上报)
void app_control_task(void* param);

// 栈监控任务主循环
void stack_monitor_task(void* param);

// 处理外部字节流 (BLE 写回调 / TCP 数据), 内部做帧组装与解析
void app_control_handle_bytes(const uint8_t* data, size_t len);

// 组包并推送状态帧到已连接的 TCP 客户端与 BLE 状态特征
void app_control_report_status(void);

// 推一行文本到会议/信息通道 (UTF-8, 末尾自动补 \n)
void app_control_send_text(const char* line);
