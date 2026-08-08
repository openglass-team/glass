import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
// import 'package:web_socket_channel/web_socket_channel.dart';
import 'voice_config.dart';

/// VoiceService — 实时语音对话
/// ESP32 I2S0 麦克风 → TCP :8082 → Qwen Realtime WS → TCP :8083 → 骨传导喇叭
///
/// 从 OpenGlass 项目 (lib/voice_service.dart) 摘出, 仅将配置引用
/// 从 ai_config.dart 改为同目录的 voice_config.dart, 其余逻辑原样保留。
class VoiceService {
  final String espIp;
  bool _recording = false;
  bool _playing = false;

  Socket? _micSocket;       // TCP :8082 接收 ESP32 麦克风 PCM
  Socket? _speakerSocket;   // TCP :8083 发送 AI TTS → 骨传导喇叭
  StreamSubscription? _micSub;  // 麦克风流订阅 (常驻, 由 _recording 门控转发)
  WebSocket? _qwenWs;

  // 事件回调
  void Function(String text)? onText;      // (保留兼容)
  void Function(String state)? onState;
  void Function(String role, String text)? onMessage; // me=我的转写, ai=AI文本回复

  String _aiText = ''; // 当前 AI 回复累积文本 (流式 delta 拼接)
  int _micBytes = 0;       // 本段已转发字节数 (诊断: 录音时显示'已发送 xx KB')
  DateTime? _lastMicStat;  // 转发状态刷新节流 (1s)

  VoiceService({required this.espIp});

  Future<bool> start() async {
    try {
      // 1. 连 TCP :8083 (音频下行 → 骨传导喇叭)
      _speakerSocket = await Socket.connect(espIp, 8083,
          timeout: const Duration(seconds: 3));

      // 2. 连 TCP :8082 (ESP32 麦克风上行)
      _micSocket = await Socket.connect(espIp, 8082,
          timeout: const Duration(seconds: 3));

      // 3. 连 Qwen Realtime WebSocket (带 API Key 认证)
      // DashScope Realtime WS 端点, model 通过 query string 传递
      final token = VoiceConfig.qwenRealtimeKey;
      final uri = Uri.parse('${VoiceConfig.qwenRealtimeUrl}?model=${VoiceConfig.qwenModel}');
      _qwenWs = await WebSocket.connect(uri.toString(), headers: {
        'Authorization': 'Bearer $token',
      });


      // 发送 session update (与 bridge_stream.py 保持一致)
      _qwenWs!.add(jsonEncode({
        'event_id': 'evt_001',
        'type': 'session.update',
        'session': {
          'modalities': ['text', 'audio'],
          // 'pcm' = DashScope 16kHz 16bit 格式 (与固件 I2S0 16kHz 一致)
          'input_audio_format': 'pcm',
          // DashScope 官方: 输出仅支持 pcm, 24kHz 16bit (App 端重采样为 16kHz 再发喇叭)
          'output_audio_format': 'pcm',
          'instructions': '你是 AI 助手，用中文简短回答用户的问题。',
          // server_vad 与 mem(可连通)一致: 服务端自动检测语音段并回复;
          // 曾用 null 导致服务端关闭连接(ws closed)
          'turn_detection': {
            'type': 'server_vad',
            'threshold': 0.5,
            'silence_duration_ms': 800,
            'create_response': true,
          },
          'input_audio_transcription': {
            'model': 'qwen3-asr-flash-realtime' // DashScope 支持的 ASR 模型 (whisper-1 无效)
          },
          'tools': [],
          'tool_choice': 'auto',
          'temperature': 0.7,
        }
      }));
      await Future.delayed(const Duration(milliseconds: 300));

      // 订阅 ESP32 麦克风流 (常驻; server_vad 模式: 开始后持续转发)
      _startMicStream();
      _recording = true;
      onState?.call('聆听中…直接说话');

      // 监听 Qwen 返回
      _listenQwen();

      print('[Voice] Started — ESP32 mic → Qwen Realtime → ESP32 speaker');
      return true;
    } catch (e) {
      // 先 stop() 再覆盖状态, 避免 '已停止' 吞掉真实错误
      await stop();
      onState?.call('启动失败: $e');
      return false;
    }
  }

  /// 16bit PCM 音量 RMS (0~1): 正常说话 ≈0.05-0.3, 静音 <0.005
  double _rms(Uint8List data) {
    if (data.length < 2) return 0;
    final bd = ByteData.sublistView(data);
    final n = data.length ~/ 2;
    double sum = 0;
    for (int i = 0; i < n; i++) {
      final v = bd.getInt16(i * 2, Endian.little) / 32768.0;
      sum += v * v;
    }
    return math.sqrt(sum / n);
  }

  /// 订阅 ESP32 :8082 麦克风流 (只订阅一次, 常驻)
  /// 旧实现用 await for, commitAndRespond 置 _recording=false 后循环 break,
  /// 导致麦克风流永久中断, 后续说话不再发送 — 这是"按住没反应"的根因。
  void _startMicStream() {
    if (_micSocket == null || _micSub != null) return;
    _micSub = _micSocket!.listen((data) {
      if (!_recording || _qwenWs == null) return;   // 仅录音期间转发
      _qwenWs!.add(jsonEncode({
        'type': 'input_audio_buffer.append',
        'audio': base64Encode(data),
      }));
      _micBytes += data.length;
      final rms = _rms(data);
      final now = DateTime.now();
      if (_lastMicStat == null ||
          now.difference(_lastMicStat!) >= const Duration(seconds: 1)) {
        _lastMicStat = now;
        // 诊断: 音频确实在发送 + 音量电平 (正常说话 0.05~0.3)
        onState?.call(
            '录音中…已发送 ${_micBytes ~/ 1024} KB 音量 ${rms.toStringAsFixed(2)}');
      }
    }, onError: (_) {}, onDone: () => _micSub = null);
  }

  /// 点击录音: 开始录音 (开始转发麦克风 PCM → Qwen)
  void beginSegment() {
    if (_qwenWs == null || _recording) return;
    _recording = true;
    _micBytes = 0;
    _lastMicStat = null;
    onState?.call('listening');
  }

  /// 24kHz → 16kHz 线性重采样 (输出样本 = 输入 × 2/3)
  /// DashScope 输出固定 24kHz, 而喇叭 I2S1 是 16kHz 配置
  Uint8List _resample24to16(Uint8List pcm) {
    final samples = pcm.length ~/ 2;
    final outLen = samples * 2 ~/ 3;
    if (outLen < 1) return Uint8List(0);
    final out = Uint8List(outLen * 2);
    final bdIn = ByteData.sublistView(pcm);
    final bdOut = ByteData.sublistView(out);
    for (int i = 0; i < outLen; i++) {
      final srcPos = i * 1.5; // 输出 i → 输入 i*1.5
      final i0 = srcPos.floor();
      final frac = srcPos - i0;
      final s0 = bdIn.getInt16(i0 * 2, Endian.little);
      final s1 = (i0 + 1 < samples)
          ? bdIn.getInt16((i0 + 1) * 2, Endian.little)
          : s0;
      bdOut.setInt16(i * 2, (s0 + (s1 - s0) * frac).round(), Endian.little);
    }
    return out;
  }

  /// 监听 Qwen WS 返回 (文本 + TTS)
  void _listenQwen() {
    _qwenWs?.listen(
      (data) {
        try {
          final msg = jsonDecode(data as String);
          final type = msg['type'] as String?;

          // 服务端心跳: ping → 立即回 pong
          if (type == 'heartbeat.ping') {
            _qwenWs?.add(jsonEncode({'type': 'heartbeat.pong'}));
            return;
          }

          // 记录 session_id (pong 中携带)
          if (type == 'heartbeat.pong') {
            final sid = msg['session_id'] as String?;
            if (sid != null) print('[Qwen] session_id: $sid');
            return;
          }

          if (type == 'session.created' || type == 'session.updated') {
            print('[Qwen] $type: ${msg['session']?['id']}');
            return;
          }

          if (type == 'conversation.item.input_audio_transcription.completed') {
            // 我的语音转写结果
            final t = msg['transcript'] as String? ?? '';
            if (t.isNotEmpty) onMessage?.call('me', t);
            return;
          }

          if (type == 'response.audio_transcript.delta' ||
              type == 'response.text.delta') {
            final text = msg['delta'] as String? ?? '';
            if (text.isNotEmpty) {
              _aiText += text;
              onText?.call(text);
              onMessage?.call('ai', _aiText);  // 流式更新 AI 回复
              // AI 开始回答: 暂停倾听, 防止喇叭声音/环境音被 VAD 当新语音打断
              if (_recording) {
                _recording = false;
                onState?.call('回复中…请稍候');
              }
            }
            return;
          }
          if (type == 'response.audio_transcript.done' ||
              type == 'response.text.done') {
            return;  // 最终文本已通过 delta 累积, 无需处理
          }
          if (type == 'response.audio.delta') {
            final b64 = msg['delta'] as String?;
            if (b64 != null && b64.isNotEmpty && !_playing) {
              _playing = true;
              onState?.call('speaking');
            }
            if (b64 != null && b64.isNotEmpty && _speakerSocket != null) {
              // 24kHz → 16kHz 重采样后发喇叭
              _speakerSocket!.add(_resample24to16(base64Decode(b64)));
            }
          } else if (type == 'response.done') {
            _playing = false;
            _aiText = '';
            // AI 回答完毕: 恢复倾听, 用户可继续说下一句
            _recording = true;
            onState?.call('聆听中…直接说话');
          } else if (type == 'error') {
            onState?.call('error: ${msg['error']?['message'] ?? 'unknown'}');
          }

          // 调试
          if (type != 'response.audio.delta') {
            print('[Qwen] $type');
          }
        } catch (_) {}
      },
      onError: (e) => onState?.call('ws error: $e'),
      onDone: () => onState?.call('ws closed'),
    );
  }

  /// 松开: 提交本段音频并请求 AI 回复 (按住说话 → 松开发送)
  Future<void> commitAndRespond() async {
    if (_qwenWs == null || !_recording) return;
    _recording = false;
    _qwenWs!.add(jsonEncode({'type': 'input_audio_buffer.commit'}));
    _qwenWs!.add(jsonEncode({'type': 'response.create'}));
    onState?.call('thinking');
  }

  Future<void> stop() async {
    _recording = false;
    _playing = false;
    _aiText = '';
    try { _micSub?.cancel(); } catch (_) {}
    _micSub = null;
    try { _micSocket?.destroy(); } catch (_) {}
    try { _speakerSocket?.destroy(); } catch (_) {}
    try { _qwenWs?.close(); } catch (_) {}
    _micSocket = null;
    _speakerSocket = null;
    _qwenWs = null;
    onState?.call('已停止');
  }
}
