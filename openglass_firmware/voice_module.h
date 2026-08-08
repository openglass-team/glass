// ============================================================
// voice_module — AI 语音对话模块 (来自 AI-voice-chat 仓库)
// 架构: ESP32 麦克风(I2S0) → TCP 8082 → App (Qwen Realtime)
//       App TTS PCM → TCP 8083 → 环形缓冲 → 骨传导喇叭 (I2S1)
// 任务: voiceTask (麦克风转发 + TCP 收流 + 客户端管理)
//       audioOutTask (环形缓冲 → BoneSpeaker 播放, 仓库 audioTask)
// ============================================================
#pragma once

// 创建语音模块任务 (由主入口调用)
void voice_module_create_task(void);

// 任务函数
void voice_task(void* param);
void audio_out_task(void* param);
