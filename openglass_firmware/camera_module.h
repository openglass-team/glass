// ============================================================
// camera_module — 摄像头模块 (来自 ai_camera_firmware 仓库)
// 架构: OV2640 (esp_camera, JPEG 硬件编码) → TCP 8080 推流
// 协议: [4字节长度 uint32 LE][JPEG 数据], ~5 FPS
// 任务: cameraTask (ai_camera_firmware photo_task 逻辑 + 模块启停)
// ============================================================
#pragma once

// 创建摄像头模块任务 (由主入口调用)
void camera_module_create_task(void);

// 任务函数
void camera_task(void* param);
