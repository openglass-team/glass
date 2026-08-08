import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../services/device_service.dart';

/// 会议记录页 — 连接 ESP32 TCP 8081，实时展示会议转写文字
/// 固件 mem 模块输出格式: [mm:ss] 原文/中文: ...
/// 所有记录自动保存到本地文件（历史回看）
class MeetingPage extends StatefulWidget {
  final DeviceService dev;
  const MeetingPage({super.key, required this.dev});

  @override
  State<MeetingPage> createState() => _MeetingPageState();
}

class _MeetingPageState extends State<MeetingPage> {
  Socket? _socket;
  StreamSubscription? _sub;
  final List<int> _buf = [];
  final List<String> _lines = [];
  bool _connecting = false;
  int _retry = 0; // 断线/失败重连计数 (上限防死循环)
  bool _manualOff = false; // 用户手动断开后不再自动重连
  String _connState = '未连接';
  File? _historyFile;

  String get _ip => widget.dev.espIp; // 动态 IP（自动发现或固定值）

  @override
  void initState() {
    super.initState();
    _initHistoryFile();
    _autoConnect();
  }

  /// 设备连接就绪后自动连接 8081 会议流 (最多等 10s)
  Future<void> _autoConnect() async {
    for (int i = 0; i < 20 && mounted; i++) {
      if (widget.dev.connected) break;
      await Future.delayed(const Duration(milliseconds: 500));
    }
    if (mounted && _socket == null && widget.dev.connected) {
      _connect();
    }
  }

  /// 历史记录文件: <应用文档目录>/meeting_history.txt
  Future<void> _initHistoryFile() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      _historyFile = File('${dir.path}/meeting_history.txt');
      if (!await _historyFile!.exists()) {
        await _historyFile!.writeAsString(
            '# OpenGlass 会议记录\n# 时间 | 会话时间 | 内容\n');
      }
    } catch (_) {}
  }

  Future<void> _connect() async {
    if (_connecting || _socket != null) return;
    _manualOff = false;
    setState(() {
      _connecting = true;
      _connState = '连接中...';
    });
    try {
      _socket = await Socket.connect(_ip, kMeetingPort,
          timeout: const Duration(seconds: 4));
      _sub = _socket!.listen((data) {
        _buf.addAll(data);
        _drain();
      }, onError: (_) => _onClosed(), onDone: _onClosed);
      _retry = 0;
      setState(() => _connState = '已连接');
    } catch (e) {
      setState(() => _connState = '连接失败');
      _snack('连接 $_ip:$kMeetingPort 失败: $e');
      _scheduleReconnect();
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  /// 断线/失败后自动重连 (设备在线且未手动断开时)
  void _scheduleReconnect() {
    if (!mounted || _manualOff || _retry >= 10) return;
    Future.delayed(const Duration(seconds: 3), () {
      if (!mounted || _manualOff) return;
      if (_socket == null && widget.dev.connected && _retry < 10) {
        _retry++;
        _connect();
      }
    });
  }

  void _drain() {
    // 按 \n 分行, 逐行 UTF-8 解码 (避免多字节字符被 TCP 分包切断)
    while (true) {
      final nl = _buf.indexOf(0x0A);
      if (nl < 0) break;
      final line = utf8.decode(_buf.sublist(0, nl), allowMalformed: true);
      _buf.removeRange(0, nl + 1);
      if (line.trim().isNotEmpty) {
        setState(() {
          _lines.add(line);
          if (_lines.length > 500) _lines.removeAt(0);
        });
        _saveLine(line);
      }
    }
  }

  /// 追加保存一行到历史文件（带墙钟时间）
  void _saveLine(String line) {
    final f = _historyFile;
    if (f == null) return;
    final now = DateTime.now();
    final ts = '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    f.writeAsString('[$ts] $line\n', mode: FileMode.append).catchError((_) {});
  }

  void _onClosed() {
    _socket = null;
    if (mounted) setState(() => _connState = '连接断开');
    _scheduleReconnect();
  }

  void _disconnect() {
    _manualOff = true;
    _sub?.cancel();
    _socket?.destroy();
    _socket = null;
    setState(() => _connState = '未连接');
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 历史记录回看页
  Future<void> _openHistory() async {
    final f = _historyFile;
    if (f == null) {
      _snack('历史文件尚未就绪');
      return;
    }
    String content = '';
    try {
      content = await f.readAsString();
    } catch (_) {}
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => _HistoryPage(file: f, initialContent: content),
    ));
  }

  /// 导出全部会议记录为 txt 并调起系统分享
  Future<void> _exportShare() async {
    final f = _historyFile;
    if (f == null) {
      _snack('历史文件尚未就绪');
      return;
    }
    String content = '';
    try {
      content = await f.readAsString();
    } catch (_) {}
    if (content.trim().isEmpty) {
      _snack('暂无会议记录可导出');
      return;
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      final now = DateTime.now();
      final stamp = '${now.year}${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}_'
          '${now.hour.toString().padLeft(2, '0')}'
          '${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}';
      final out = File('${dir.path}/meeting_$stamp.txt');
      await out.writeAsString(content);
      await SharePlus.instance.share(ShareParams(
        files: [XFile(out.path)],
        text: 'OpenGlass 会议记录',
      ));
    } catch (e) {
      _snack('导出失败: $e');
    }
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
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      icon: const Icon(Icons.record_voice_over),
                      label: Text(
                          _socket != null ? '断开会议流' : '连接会议流 (8081)'),
                      onPressed: _connecting
                          ? null
                          : () => _socket != null ? _disconnect() : _connect(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.history),
                    label: const Text('历史'),
                    onPressed: _openHistory,
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.share),
                    label: const Text('导出'),
                    onPressed: _exportShare,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(_connState,
                      style: TextStyle(
                          color: _connState == '已连接'
                              ? Colors.green
                              : Colors.grey)),
                  const Spacer(),
                  const Text('自动保存中 ✓',
                      style: TextStyle(
                          fontSize: 12, color: Colors.green)),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _lines.isEmpty
              ? const Center(
                  child: Text('暂无转写内容\n提示: 先开启「会议记录」模块，再连接本页',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey)))
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: _lines.length,
                  itemBuilder: (c, i) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Text(_lines[i]),
                      ),
                ),
        ),
      ],
    );
  }
}

/// 历史记录页：回看 + 复制 + 清空
class _HistoryPage extends StatefulWidget {
  final File file;
  final String initialContent;
  const _HistoryPage({required this.file, required this.initialContent});

  @override
  State<_HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<_HistoryPage> {
  late String _content = widget.initialContent;

  Future<void> _reload() async {
    try {
      final c = await widget.file.readAsString();
      if (mounted) setState(() => _content = c);
    } catch (_) {}
  }

  Future<void> _copyAll() async {
    await Clipboard.setData(ClipboardData(text: _content));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制全部记录')));
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('清空历史记录？'),
        content: const Text('将删除全部已保存的会议记录，此操作不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('清空')),
        ],
      ),
    );
    if (ok != true) return;
    await widget.file.writeAsString('# OpenGlass 会议记录\n# 时间 | 会话时间 | 内容\n');
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('历史会议记录'),
        actions: [
          IconButton(icon: const Icon(Icons.copy), onPressed: _copyAll),
          IconButton(icon: const Icon(Icons.delete), onPressed: _clear),
        ],
      ),
      body: _content.trim().isEmpty
          ? const Center(child: Text('暂无历史记录'))
          : SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: SelectableText(_content),
            ),
    );
  }
}
