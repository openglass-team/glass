import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/device_service.dart';
import '../services/vision_service.dart';

/// 照片页 — 连接 ESP32 TCP 8080，接收 [4B 长度 LE][JPEG] 帧流
/// 固件 camera 模块协议（ai_camera_firmware 仓库）
class CameraPage extends StatefulWidget {
  final DeviceService dev;
  const CameraPage({super.key, required this.dev});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  Socket? _socket;
  StreamSubscription? _sub;
  final List<int> _buf = [];
  int _len = -1;
  Uint8List? _frame;
  bool _running = false;
  int _frameCount = 0;
  String _state = '未连接';
  final VisionService _vision = VisionService();
  String? _aiResult;
  bool _aiLoading = false;

  String get _ip => widget.dev.espIp; // 动态 IP（自动发现或固定值）

  /// 拍照后 AI 分析 (预设问题)
  Future<void> _askAi(String prompt) async {
    final frame = _frame;
    if (frame == null) {
      _snack('暂无照片，请先开启照片流');
      return;
    }
    setState(() {
      _aiLoading = true;
      _aiResult = null;
    });
    final r = await _vision.ask(prompt, frame);
    if (!mounted) return;
    setState(() {
      _aiLoading = false;
      _aiResult = r.result;
    });
    if (r.result == null) {
      _snack('AI 分析失败: ${r.error}');
    }
  }

  Future<void> _start() async {
    final ip = _ip;
    if (ip.isEmpty) {
      _snack('请先在「模块」页连接设备获取 IP');
      return;
    }
    try {
      _socket = await Socket.connect(ip, 8080,
          timeout: const Duration(seconds: 4));
      _socket!.setOption(SocketOption.tcpNoDelay, true);
      _sub = _socket!.listen(_onData, onError: (_) => _onClosed(),
          onDone: _onClosed);
      setState(() {
        _running = true;
        _state = '接收中';
      });
    } catch (e) {
      _snack('连接 8080 失败: $e');
    }
  }

  /// 拼包: 4 字节长度前缀 + JPEG 数据
  void _onData(List<int> data) {
    _buf.addAll(data);
    while (_parse()) {}
    if (mounted) setState(() {});
  }

  bool _parse() {
    if (_len < 0) {
      if (_buf.length < 4) return false;
      _len =
          ByteData.sublistView(Uint8List.fromList(_buf)).getUint32(0, Endian.little);
      _buf.removeRange(0, 4);
      if (_len <= 0 || _len > 300000) {
        _len = -1; // 非法长度, 丢弃
        _buf.clear();
        return false;
      }
    }
    if (_buf.length < _len) return false;
    _frame = Uint8List.fromList(_buf.sublist(0, _len));
    _buf.removeRange(0, _len);
    _len = -1;
    _frameCount++;
    return true;
  }

  void _onClosed() {
    _socket = null;
    if (mounted) {
      setState(() {
        _running = false;
        _state = '连接断开';
      });
    }
  }

  void _stop() {
    _sub?.cancel();
    _socket?.destroy();
    _socket = null;
    setState(() {
      _running = false;
      _state = '未连接';
    });
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  void dispose() {
    _sub?.cancel();
    _socket?.destroy();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  icon: Icon(_running ? Icons.stop : Icons.videocam),
                  label: Text(_running ? '停止照片流' : '开始照片流 (8080)'),
                  onPressed: () => _running ? _stop() : _start(),
                ),
              ),
              const SizedBox(width: 8),
              Text('$_state · 帧 $_frameCount',
                  style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _frame == null
              ? const Center(
                  child: Text('暂无画面\n提示: 先开启「摄像头」模块，再连接本页',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey)))
              : Center(
                  child: Image.memory(
                    _frame!,
                    gaplessPlayback: true,
                    fit: BoxFit.contain,
                  ),
                ),
        ),
        // ---- AI 分析区 (有照片时显示) ----
        if (_frame != null) ...[
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: [
                const Text('AI 分析',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(width: 8),
                if (_aiLoading)
                  const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final q in VisionService.quickQuestions)
                  ActionChip(
                    avatar: Text(q.icon,
                        style: const TextStyle(fontSize: 14)),
                    label: Text(q.label),
                    onPressed: _aiLoading ? null : () => _askAi(q.prompt),
                  ),
              ],
            ),
          ),
          if (_aiResult != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Card(
                color: Colors.blue.shade50,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    _aiResult!,
                    style: const TextStyle(color: Colors.black87),
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}
