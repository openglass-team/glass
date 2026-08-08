// ============================================================
// serial_log.h — 全局串口日志互斥锁
//
// 问题: 多任务并发 Serial.print 时, 每个 print 内部多次 write,
//       任务切换会导致输出字节交错/截断/乱码 (如 [WSS] sessio、
//       [MEM] TC、UTF-8 字符被切成 �)。
// 方案: 所有模块的日志统一走本文件宏, 保证一次日志输出原子完成。
//
// 注意: vApplicationStackOverflowHook (ISR 上下文) 内禁止使用
//       互斥锁, 必须保持原生 Serial.printf。
// ============================================================
#pragma once
#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>

extern SemaphoreHandle_t g_serialLock;

inline void serialLogInit() {
    if (!g_serialLock) g_serialLock = xSemaphoreCreateMutex();
}

// 单行原子输出 (println, 自动换行)
#define LOGLN(...) do {                       \
    xSemaphoreTake(g_serialLock, portMAX_DELAY); \
    Serial.println(__VA_ARGS__);              \
    xSemaphoreGive(g_serialLock);             \
} while (0)

// 格式化原子输出 (printf)
#define LOGF(...) do {                        \
    xSemaphoreTake(g_serialLock, portMAX_DELAY); \
    Serial.printf(__VA_ARGS__);               \
    xSemaphoreGive(g_serialLock);             \
} while (0)

// 连续拼接打印 (多段 print 原子完成):
//   LOG_BEGIN(); Serial.print(a); Serial.print(b); LOG_END();
// 警告: BEGIN 与 END 之间禁止 return / break (否则死锁)
#define LOG_BEGIN() xSemaphoreTake(g_serialLock, portMAX_DELAY)
#define LOG_END()   xSemaphoreGive(g_serialLock)
