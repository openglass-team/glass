#include "mode_manager.h"
#include "serial_log.h"
#include <string.h>
#include <Arduino.h>

module_t g_modules[MODULE_COUNT];

static const char* const MOD_NAMES[MODULE_COUNT] = {
    "mem", "voice", "gps", "camera"
};

// 模块 ID (1..4) → 数组下标 (0..3)
static inline int idx_of(uint8_t id) {
    return (id >= MODULE_MEM && id <= MODULE_CAMERA) ? (id - MODULE_MEM) : -1;
}

void mode_manager_init(void) {
    for (int i = 0; i < MODULE_COUNT; i++) {
        g_modules[i].task        = NULL;
        g_modules[i].events      = xEventGroupCreate();
        g_modules[i].state       = MOD_STATE_STOPPED;
        g_modules[i].active      = false;
        g_modules[i].name        = MOD_NAMES[i];
        // stack_words 由创建任务处填写; 这里预填默认值
        g_modules[i].stack_words = 0;
        if (g_modules[i].events == NULL) {
            LOGF("[ModeMgr] xEventGroupCreate failed for %s!\n", MOD_NAMES[i]);
        }
    }
}

module_t* module_get(uint8_t id) {
    int i = idx_of(id);
    return (i < 0) ? NULL : &g_modules[i];
}

const char* module_name(uint8_t id) {
    module_t* m = module_get(id);
    return m ? m->name : "unknown";
}

// 互斥仲裁: mem(会议)/voice(对话)/camera(摄像头) 三个大带宽/外设模块
// 同一时刻仅一个运行 — 启用其一自动停用另外两个 (共享 WiFi 上行带宽
// 与 I2S0 麦克风; 避免摄像头大帧挤占会议音频、麦克风被抢)。
// GPS 数据量极小(16B/5s), 不参与互斥, 保持独立运行。
static void arbitrate_exclusive(uint8_t id) {
    if (id != MODULE_MEM && id != MODULE_VOICE && id != MODULE_CAMERA) return;
    for (int i = 0; i < MODULE_COUNT; i++) {
        uint8_t mid = (uint8_t)(MODULE_MEM + i);
        if (mid == id) continue;
        if (mid == MODULE_MEM || mid == MODULE_VOICE || mid == MODULE_CAMERA) {
            module_set_enabled(mid, false);   // 停用其他大模块 (递归安全: disable 不再触发仲裁)
        }
    }
}

bool module_set_enabled(uint8_t id, bool enable) {
    if (id == MODULE_ALL) {
        bool ok = true;
        for (int i = 0; i < MODULE_COUNT; i++)
            ok = module_set_enabled((uint8_t)(MODULE_MEM + i), enable) && ok;
        return ok;
    }
    module_t* m = module_get(id);
    if (!m || !m->events) return false;

    if (enable) {
        arbitrate_exclusive(id);       // 三模块互斥: 停用其他大模块
        if (m->active) return true;    // 幂等: 已激活则忽略重复 enable
        m->active = true;
        xEventGroupSetBits(m->events, MOD_EVT_ENABLE);
    } else {
        if (!m->active) return true;      // 幂等: 已停用则忽略重复 disable
        m->active = false;
        m->state = MOD_STATE_STOPPED;     // 停用: 状态立即置 STOPPED
        xEventGroupSetBits(m->events, MOD_EVT_DISABLE);
    }
    return true;
}

bool module_is_enabled(uint8_t id) {
    module_t* m = module_get(id);
    if (!m) return false;
    return m->active;
}

EventBits_t module_wait_event(uint8_t id, TickType_t timeout) {
    module_t* m = module_get(id);
    if (!m || !m->events) return 0;
    // 等待启/停事件; 收到后清除该位 (一次性通知)
    return xEventGroupWaitBits(m->events,
                               MOD_EVT_ENABLE | MOD_EVT_DISABLE,
                               pdTRUE /* clear on exit */,
                               pdFALSE /* any bit */,
                               timeout);
}

void module_set_state(uint8_t id, module_state_t s) {
    module_t* m = module_get(id);
    if (m) m->state = s;
}

uint16_t module_stack_high_water(uint8_t id) {
    module_t* m = module_get(id);
    if (!m || !m->task) return 0;
    return (uint16_t)uxTaskGetStackHighWaterMark(m->task);
}
