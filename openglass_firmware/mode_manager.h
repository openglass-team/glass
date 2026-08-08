// ============================================================
// mode_manager — 模块状态机 + 互斥仲裁
// 每个模块 = 1 个常驻 FreeRTOS 任务 + 1 个事件组。
// 启停通过事件组通知模块任务自行初始化/清理资源，实现代码功能隔离。
// 互斥规则: I2S0 麦克风被 mem 与 voice 共享 → 二者不能同时激活
//           (启用其一自动停用另一个); gps/camera 相互独立。
// ============================================================
#pragma once

#include <stdint.h>
#include <stdbool.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <freertos/event_groups.h>
#include "config.h"

// 模块状态
typedef enum {
    MOD_STATE_STOPPED = 0,   // 已停用
    MOD_STATE_RUNNING = 1,   // 运行中
    MOD_STATE_ERROR   = 2,   // 出错 (例如初始化失败)
} module_state_t;

// 事件组位
#define MOD_EVT_ENABLE  (1 << 0)
#define MOD_EVT_DISABLE (1 << 1)

// 模块描述
typedef struct {
    TaskHandle_t      task;      // 任务句柄 (由主入口创建后填入)
    EventGroupHandle_t events;   // 启停事件 (一次性通知)
    volatile module_state_t state;
    volatile bool     active;    // 模块激活标志 (module_is_enabled 依据)
    uint32_t          stack_words;   // 创建时使用的栈大小 (字)
    const char*       name;          // 任务名/模块名
} module_t;

extern module_t g_modules[MODULE_COUNT];

// 初始化: 创建事件组, 默认全部停用
void mode_manager_init(void);

// 按模块 ID 取描述符 (MODULE_ALL 返回 NULL)
module_t* module_get(uint8_t id);

// 启用/停用模块。自动仲裁 mem<->voice 互斥。
// 返回 true 表示命令被接受 (可能伴随互斥自动停用另一模块)。
bool module_set_enabled(uint8_t id, bool enable);

// 查询模块是否激活 (事件组 ENABLE 位)
bool module_is_enabled(uint8_t id);

// 模块任务内部: 阻塞等待启停事件, 返回 MOD_EVT_* 位
EventBits_t module_wait_event(uint8_t id, TickType_t timeout);

// 模块任务内部: 上报自身状态
void module_set_state(uint8_t id, module_state_t s);

// 模块名
const char* module_name(uint8_t id);

// 栈高水位 (剩余栈, 字); 未创建任务返回 0
uint16_t module_stack_high_water(uint8_t id);
