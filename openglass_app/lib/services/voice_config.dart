/// 语音对话模块配置 — 通义千问 Realtime (DashScope)
///
/// 使用前必填: 把 [qwenRealtimeKey] 换成你自己的 DashScope API Key
/// (参考原项目 lib/ai_config.dart 中的 Qwen Realtime 部分)。
class VoiceConfig {
  /// DashScope Realtime WebSocket 端点
  static const String qwenRealtimeUrl =
      'wss://dashscope.aliyuncs.com/api-ws/v1/realtime';

  /// DashScope API Key — 语音对话 (2026-08-07 用户确认: Realtime 需 sk-ws- 格式)
  static const String qwenRealtimeKey =
      'sk-ws-H.EIYRXRL.XGza.MEUCIQD5km_OeTxBhTgpHewEjtGOumvWfzjwkiQSjTZMeVoRugIgc2DVbbVxQ0MQWyh9QLVh8DMghV1lJDFfrYs0PUO7Gbw';

  /// 实时语音模型 (2026-08-07 用户要求: 与会议记录一致, 用 plus 增强版)
  static const String qwenModel = 'qwen3.5-omni-plus-realtime';
}
