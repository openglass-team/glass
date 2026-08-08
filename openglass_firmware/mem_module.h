// ============================================================
// mem_module — 会议记录模块 (来自 mem 仓库 qwen_realtime_arduino.ino)
// 架构: PDM 麦克风(I2S0) → WSS 直连 DashScope Qwen3.5 Realtime
//       → 十国语言译汉 (原文 + 中文)
// 输出: TCP 8081 文字行 (UTF-8, "[mm:ss] 原文/中文: ...") + 串口
// 任务: memTask (I2S 读 + WSS 发送 + 重连 + 结果分发)
//       wsRxTask (WSS 接收/解析, mem 仓库原实现)
// ============================================================
#pragma once

#include <stdint.h>

// 创建会议模块任务 (由主入口调用)
void mem_module_create_task(void);

// I2S0 PDM 麦克风公共初始化 (mem 仓库配置; mem/voice 共享, 由主入口调用一次)
void i2s_pdm_init(void);

// 任务函数
void mem_task(void* param);
void ws_rx_task(void* param);
void ws_conn_task(void* param);
