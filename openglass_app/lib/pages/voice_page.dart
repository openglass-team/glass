import 'package:flutter/material.dart';

import '../services/device_service.dart';
import '../services/voice_service.dart';
import '../services/voice_config.dart';

/// 语音对话页 — 按住说话
/// ESP32 麦克风 → TCP 8082 → Qwen Realtime (DashScope)
/// Qwen TTS → TCP 8083 → 骨传导喇叭
/// 复用四仓库 AI-voice-chat 的 VoiceService
class VoicePage extends StatefulWidget {
  final DeviceService dev;
  const VoicePage({super.key, required this.dev});

  @override
  State<VoicePage> createState() => _VoicePageState();
}

class _VoicePageState extends State<VoicePage> {
  VoiceService? _voice;
  bool _started = false;
  String _state = '未连接';
  // 对话消息: role='me' 我的转写 / role='ai' AI 回复
  final List<({String role, String text})> _messages = [];

  String get _ip => widget.dev.espIp; // 动态 IP（自动发现或固定值）

  void _initVoice() {
    if (_voice != null) return;
    _voice = VoiceService(espIp: _ip);
    _voice!.onMessage = (role, text) {
      if (!mounted) return;
      setState(() {
        if (role == 'me') {
          _messages.add((role: 'me', text: text));
        } else if (_messages.isNotEmpty && _messages.last.role == 'ai') {
          // AI 流式回复: 更新最后一条
          _messages[_messages.length - 1] = (role: 'ai', text: text);
        } else {
          _messages.add((role: 'ai', text: text));
        }
      });
    };
    _voice!.onState = (s) {
      if (mounted) setState(() => _state = s);
    };
  }

  Future<void> _start() async {
    _initVoice();
    if (_voice == null) {
      _snack('请先在「模块」页连接设备获取 IP');
      return;
    }
    // 先确保固件语音模块已开启
    await widget.dev.setModule(ModuleId.voice, true);
    // 等待固件 voice 模块 running (8082/8083 已监听) 再连, 最多 3s。
    // 竞态: 命令刚发出时固件还在初始化喇叭, 立即连 8082/8083 会被拒绝
    var ready = false;
    for (int i = 0; i < 30 && !ready; i++) {
      final mods = widget.dev.deviceStatus?.modules;
      if (mods != null) {
        for (final m in mods) {
          if (m.id == ModuleId.voice && m.state == ModuleState.running) {
            ready = true;
            break;
          }
        }
      }
      if (!ready) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }
    if (!ready) {
      _snack('固件语音模块未就绪，稍后自动重试');
    }
    final ok = await _voice!.start();
    if (mounted) setState(() => _started = ok);
  }

  Future<void> _stop() async {
    await _voice?.stop();
    if (mounted) setState(() => _started = false);
    await widget.dev.setModule(ModuleId.voice, false);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  void dispose() {
    _voice?.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final keyConfigured = VoiceConfig.qwenRealtimeKey !=
        'YOUR_QWEN_REALTIME_API_KEY';
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (!keyConfigured)
                Card(
                  color: Colors.orange.shade900,
                  child: const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text(
                      '⚠ 请在 lib/services/voice_config.dart 中配置 DashScope API Key',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Center(
                // 状态指示圆环 (server_vad 自动模式, 无需手动录音/发送)
                child: Container(
                  width: 140,
                  height: 140,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: !_started
                        ? Colors.grey.shade800
                        : (_state.contains('speaking')
                            ? Colors.green
                            : Colors.blue),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        !_started
                            ? Icons.mic_off
                            : (_state.contains('speaking')
                                ? Icons.volume_up
                                : Icons.mic),
                        size: 48,
                        color: Colors.white,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        !_started
                            ? '点击开始对话'
                            : (_state.contains('speaking') ? '回复中' : '聆听中'),
                        style: const TextStyle(color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Center(
                child: Text('状态: $_state',
                    style: const TextStyle(color: Colors.grey)),
              ),
              if (_started)
                const Padding(
                  padding: EdgeInsets.only(top: 4),
                  child: Center(
                    child: Text('直接说话即可，AI 自动识别并回复',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                ),
              const SizedBox(height: 16),
              Text('对话记录',
                  style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              if (_messages.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: Text('暂无对话\n你说的话会以「我」显示，AI 的答复以「AI」显示',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.grey)),
                  ),
                )
              else
                for (final m in _messages)
                  Align(
                    alignment: m.role == 'me'
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      constraints: const BoxConstraints(maxWidth: 320),
                      decoration: BoxDecoration(
                        color: m.role == 'me'
                            ? Colors.blue.shade100
                            : Colors.grey.shade200,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '${m.role == 'me' ? '我' : 'AI'}: ${m.text}',
                        style: const TextStyle(color: Colors.black87),
                      ),
                    ),
                  ),
            ],
          ),
        ),
        // 底部固定按钮
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _started ? _stop : _start,
                  child: Text(_started ? '结束对话' : '开始对话'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
