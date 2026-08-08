import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'services/device_service.dart';
import 'pages/meeting_page.dart';
import 'pages/camera_page.dart';
import 'pages/gps_page.dart';
import 'pages/voice_page.dart';

void main() {
  runApp(const OpenGlassApp());
}

class OpenGlassApp extends StatelessWidget {
  const OpenGlassApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OpenGlass 控制台',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1565C0)),
        useMaterial3: true,
        brightness: Brightness.light, // 白底黑字, 保证可读性
      ),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final DeviceService _dev = DeviceService();
  AppLifecycleListener? _lifecycle;
  int _tab = 0;

  // 功能页
  late final List<Widget> _tabs = [
    _ModuleSwitchView(dev: _dev),
    MeetingPage(dev: _dev),
    CameraPage(dev: _dev),
    GpsPage(dev: _dev),
    VoicePage(dev: _dev),
  ];

  @override
  void initState() {
    super.initState();
    _dev.addListener(_onDevChanged);
    // 从系统设置返回时自动重连（如 WiFi 切换后）
    _lifecycle = AppLifecycleListener(onResume: () {
      if (!_dev.connected && _dev.autoRetryEnabled) {
        _dev.autoConnect();
      }
    });
    // 启动后自动连接固定 IP
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _dev.autoConnect();
    });
  }

  void _onDevChanged() => setState(() {});

  @override
  void dispose() {
    _lifecycle?.dispose();
    _dev.removeListener(_onDevChanged);
    _dev.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('OpenGlass 控制台'),
        actions: [
          if (_dev.connected)
            Chip(
              avatar: const Icon(Icons.link, size: 16),
              label: Text(_dev.status),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: IndexedStack(index: _tab, children: _tabs),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
              icon: Icon(Icons.dashboard), label: '模块'),
          NavigationDestination(
              icon: Icon(Icons.groups), label: '会议'),
          NavigationDestination(
              icon: Icon(Icons.photo_camera), label: '照片'),
          NavigationDestination(
              icon: Icon(Icons.location_on), label: 'GPS'),
          NavigationDestination(
              icon: Icon(Icons.mic), label: '对话'),
        ],
      ),
    );
  }
}

/// 模块切换视图：连接状态 + 四个模块开关 + 系统状态
/// 注: 各页面 State 由 IndexedStack 保持常驻, 切换不销毁
///     (会议流/GPS 订阅等连接不会被切页打断)
class _ModuleSwitchView extends StatefulWidget {
  final DeviceService dev;
  const _ModuleSwitchView({required this.dev});

  @override
  State<_ModuleSwitchView> createState() => _ModuleSwitchViewState();
}

class _ModuleSwitchViewState extends State<_ModuleSwitchView> {
  DeviceService get dev => widget.dev;

  // 乐观开关状态: 用户点击后立即生效(不等待固件状态帧), 
  // 状态帧到达后以固件为准并清除
  final Map<ModuleId, bool> _pending = {};

  void _toggle(ModuleId id, bool on) async {
    final ok = await dev.setModule(id, on);
    if (!mounted) return;
    if (!ok) {
      // 设备未连接: 命令未发出, 撤销乐观值并提示
      setState(() => _pending.remove(id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('设备未连接，命令未发送（${id.label}）')),
      );
      return;
    }
    setState(() => _pending[id] = on);
  }

  bool _isOn(ModuleId id, ModuleStatus? st) {
    final real = st?.state == ModuleState.running;
    final pending = _pending[id];
    if (pending == null) return real;
    if (st != null && real == pending) {
      // 固件状态帧已确认与乐观值一致: 清除乐观值, 以固件为准
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pending.containsKey(id)) {
          setState(() => _pending.remove(id));
        }
      });
      return real;
    }
    // 状态帧未到或还是旧值(模块刚启动, 固件 state 尚未更新):
    // 保持用户点击的乐观值, 不被旧状态帧覆盖
    return pending;
  }

  static const Map<ModuleId, IconData> _icons = {
    ModuleId.mem: Icons.groups,
    ModuleId.voice: Icons.mic,
    ModuleId.gps: Icons.location_on,
    ModuleId.camera: Icons.photo_camera,
  };

  @override
  Widget build(BuildContext context) {
    final status = dev.deviceStatus;
    final modules = status?.modules ?? const <ModuleStatus>[];

    ModuleStatus? st(ModuleId id) {
      for (final m in modules) {
        if (m.id == id) return m;
      }
      return null;
    }

    // 状态帧诊断: 距上次收到状态帧的秒数
    final frameAt = dev.lastStatusFrameAt;
    final frameText = frameAt == null
        ? '未收到（检查固件 8090 发送日志）'
        : '${DateTime.now().difference(frameAt).inSeconds}s 前';

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // ---- 连接状态卡 ----
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('设备连接（自动）',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      dev.connected
                          ? Icons.check_circle
                          : Icons.sync,
                      color: dev.connected ? Colors.green : Colors.orange,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        dev.status,
                        style: TextStyle(
                          color: dev.connected ? Colors.green : Colors.black87,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (dev.connected)
                      TextButton(
                        onPressed: () => dev.disconnect(),
                        child: const Text('断开'),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  '自动连接 ESP32（固定 IP 192.168.191.140，失败自动扫描网段）\n'
                  '命令 8090 · GPS 8085 · 会议 8081 · 照片 8080 · 语音 8082/8083',
                  style: TextStyle(fontSize: 13, color: Colors.black54),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // ---- 模块开关 ----
        Text('功能模块', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        for (final id in ModuleId.values)
          Card(
            child: SwitchListTile(
              secondary: Icon(_icons[id]),
              title: Text(id.label),
              subtitle: Text(_moduleSubtitle(st(id))),
              value: _isOn(id, st(id)),
              onChanged: (v) => _toggle(id, v),
            ),
          ),

        // ---- 系统状态 ----
        const SizedBox(height: 16),
        Text('系统状态', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _row('连接', dev.connected ? dev.status : '未连接',
                    valueColor: dev.connected ? Colors.greenAccent : null),
                _row('状态帧', frameText),
                _row('空闲堆内存', status != null ? '${status.freeHeap} B' : '-'),
                for (final m in modules)
                  _row('${m.id.label} 栈剩余',
                      m.stackHighWaterPct >= 0 ? '${m.stackHighWaterPct}%' : '-'),
                const SizedBox(height: 4),
                const Text('模块开关通过 TCP 8090 下发',
                    style: TextStyle(fontSize: 12, color: Colors.black45)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  String _moduleSubtitle(ModuleStatus? s) {
    if (s == null) return '未知状态';
    final state = switch (s.state) {
      ModuleState.stopped => '已停止',
      ModuleState.running => '运行中',
      ModuleState.error => '错误',
    };
    return '$state · 栈剩余 ${s.stackHighWaterPct}%';
  }

  Widget _row(String k, String v, {Color? valueColor}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(k, style: const TextStyle(color: Colors.black87)),
            Text(v,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: valueColor ?? Colors.black87,
                )),
          ],
        ),
      );
}
