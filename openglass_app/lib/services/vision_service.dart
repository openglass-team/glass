import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// AI 视觉分析服务 (移植自 upstream/flutter QuickAskService)
/// 主用 DashScope 通义千问视觉模型 (OpenAI 兼容接口), 备选智谱 GLM-4V
class VisionService {
  // DashScope OpenAI 兼容接口 (通义千问视觉)
  static const String dashScopeUrl =
      'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions';
  // 2026-08-08: sk-9ba88585 实测 401 无效; sk-ws- 为当前唯一有效 key
  static const String dashScopeKey =
      'sk-ws-H.EIYRXRL.XGza.MEUCIQD5km_OeTxBhTgpHewEjtGOumvWfzjwkiQSjTZMeVoRugIgc2DVbbVxQ0MQWyh9QLVh8DMghV1lJDFfrYs0PUO7Gbw';
  static const String dashScopeModel = 'qwen-vl-plus';

  // 智谱 GLM-4V 备用 (免费, 需在下方配置自己的 key)
  static const String zhipuUrl =
      'https://open.bigmodel.cn/api/paas/v4/chat/completions';
  static const String zhipuKey = 'YOUR_ZHIPU_API_KEY';
  static const String zhipuModel = 'glm-4v-flash';

  /// 快捷提问预设 (与 upstream flutter 仓库一致)
  static const List<({String icon, String label, String prompt})>
      quickQuestions = [
    (icon: '🔍', label: '识别物体',
        prompt: '请详细描述图片中的物体。用中文回答。'),
    (icon: '🧭', label: '导航问路',
        prompt: '请根据图片内容，告诉我该往哪个方向走。用中文回答。'),
    (icon: '📖', label: '文字朗读',
        prompt: '请识别并朗读图片中所有能看到的文字。用中文回答。'),
    (icon: '🌐', label: '场景描述',
        prompt: '请描述当前场景中有什么。用中文回答。'),
  ];

  /// 照片 + 问题 → AI 分析结果
  /// 返回 (result=成功文本, error=失败原因); 两者互斥
  Future<({String? result, String? error})> ask(
      String question, Uint8List imageBytes) async {
    final r = await _callDashScope(question, imageBytes);
    if (r.result != null) return r;
    // 备: 智谱 GLM-4V (key 配置后可用); 失败时返回主服务(DashScope)的真实错误
    final z = await _callZhipu(question, imageBytes);
    if (z.result != null) return z;
    return (result: null, error: r.error ?? 'DashScope 调用失败');
  }

  Future<({String? result, String? error})> _callDashScope(
      String q, Uint8List img) async {
    try {
      final b64 = base64Encode(img);
      final body = jsonEncode({
        'model': dashScopeModel,
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/jpeg;base64,$b64'}
              },
              {'type': 'text', 'text': q},
            ],
          }
        ],
        'max_tokens': 1024,
      });
      final resp = await http
          .post(
            Uri.parse(dashScopeUrl),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $dashScopeKey',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode == 200) {
        final j = jsonDecode(resp.body);
        final content = j['choices']?[0]?['message']?['content'] as String?;
        if (content != null && content.isNotEmpty) {
          return (result: content, error: null);
        }
        return (result: null, error: 'DashScope 200 但无内容: ${resp.body}');
      }
      final detail = resp.body.length > 300
          ? resp.body.substring(0, 300)
          : resp.body;
      return (result: null, error: 'DashScope HTTP ${resp.statusCode}: $detail');
    } catch (e) {
      return (result: null, error: 'DashScope 异常: $e');
    }
  }

  Future<({String? result, String? error})> _callZhipu(
      String q, Uint8List img) async {
    if (zhipuKey == 'YOUR_ZHIPU_API_KEY') {
      return (result: null, error: '智谱未配置 key');
    }
    try {
      final b64 = base64Encode(img);
      final body = jsonEncode({
        'model': zhipuModel,
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/jpeg;base64,$b64'}
              },
              {'type': 'text', 'text': q},
            ],
          }
        ],
        'max_tokens': 1024,
      });
      final resp = await http
          .post(
            Uri.parse(zhipuUrl),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $zhipuKey',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode == 200) {
        final j = jsonDecode(resp.body);
        final content = j['choices']?[0]?['message']?['content'] as String?;
        if (content != null && content.isNotEmpty) {
          return (result: content, error: null);
        }
      }
      return (result: null, error: '智谱 HTTP ${resp.statusCode}');
    } catch (e) {
      return (result: null, error: '智谱异常: $e');
    }
  }
}
