import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// 默认 ESP32 IP（手机热点网段实测 192.168.191.x；失败自动扫描本机网段）
const String kEspIp = '192.168.191.140';
const int kCmdPort = 8090; // 命令/状态通道
const int kGpsPort = 8085; // GPS 数据帧通道
const int kMeetingPort = 8081;
const int kPhotoPort = 8080;
const int kMicPort = 8082;
const int kSpkPort = 8083;

/// 模块 ID — 与固件 config.h 一致
enum ModuleId {
  mem(1, '会议记录'),
  voice(2, 'AI 语音对话'),
  gps(3, 'GPS 导航'),
  camera(4, '摄像头');

  const ModuleId(this.code, this.label);
  final int code;
  final String label;

  static ModuleId fromCode(int c) =>
      values.firstWhere((m) => m.code == c, orElse: () => mem);
}

/// 模块状态 — 与固件 mode_manager.h 一致
enum ModuleState {
  stopped(0),
  running(1),
  error(2);

  const ModuleState(this.code);
  final int code;

  static ModuleState fromCode(int c) => values.firstWhere(
      (s) => s.code == c, orElse: () => ModuleState.stopped);
}

/// 单个模块状态快照
class ModuleStatus {
  final ModuleId id;
  final ModuleState state;
  final int stackHighWaterPct; // 栈剩余百分比
  const ModuleStatus(this.id, this.state, this.stackHighWaterPct);
}

/// 设备整体状态（状态帧 0x10）
class DeviceStatus {
  final List<ModuleStatus> modules;
  final int freeHeap;
  const DeviceStatus(this.modules, this.freeHeap);
}

/// 固件命令帧协议（与固件 app_control 一致）
/// [0xAA][CMD][MODULE][PAYLOAD...][0x55]
class FwProtocol {
  static const int head = 0xAA;
  static const int tail = 0x55;
  static const int cmdSetModule = 0x01;
  static const int cmdQueryStatus = 0x02;
  static const int cmdQueryInfo = 0x03;
  static const int cmdStatusReport = 0x10;

  static Uint8List setModule(ModuleId id, bool enable) => Uint8List.fromList(
      [head, cmdSetModule, id.code, enable ? 1 : 0, tail]);

  static Uint8List queryStatus() =>
      Uint8List.fromList([head, cmdQueryStatus, 0xFF, tail]);
}

/// 设备控制器：纯 TCP 双通道
///  - 8090 命令/状态（模块启停、状态帧 0x10）
///  - 8085 GPS 数据（16B 帧，与 gps 仓库协议一致）
class DeviceService extends ChangeNotifier {
  Socket? _tcp; // 8090 命令通道
  Socket? _gpsTcp; // 8085 GPS 通道
  StreamSubscription? _tcpSub;
  StreamSubscription? _gpsSub;
  final List<int> _tcpBuf = [];
  final List<int> _gpsBuf = [];

  String _status = '正在连接设备...';
  DeviceStatus? _deviceStatus;
  bool _connected = false;
  bool _autoRetry = true; // 自动连接/重连开关
  bool _connecting = false;
  DateTime? _lastStatusFrameAt; // 最近一次收到状态帧的时间 (诊断用)
  String _espIp = kEspIp; // 实际连接 IP（固定 IP 失败后由网段扫描发现更新）

  Uint8List? lastGpsFrame;
  void Function(Uint8List frame)? onGpsFrame;

  String get status => _status;
  DeviceStatus? get deviceStatus => _deviceStatus;
  bool get connected => _connected;
  bool get autoRetryEnabled => _autoRetry;
  String get espIp => _espIp;
  DateTime? get lastStatusFrameAt => _lastStatusFrameAt;

  // ---------- 自动连接（8090 命令 + 8085 GPS，失败自动重试） ----------
  Future<void> autoConnect() async {
    if (_connecting || _connected) return;
    _connecting = true;
    _autoRetry = true;

    var fixedIpAttempts = 0;
    while (_autoRetry && !_connected) {
      try {
        // 固定 IP 连不上 1 次后, 立即扫描本机网段发现 ESP32 (DHCP 模式 IP 不定)
        if (fixedIpAttempts >= 1) {
          _status = '扫描局域网寻找 ESP32...';
          notifyListeners();
          final found = await _discoverEspIp();
          if (found != null) {
            _espIp = found;
            _status = '发现 ESP32: $_espIp';
            notifyListeners();
          } else {
            _status = '未找到 ESP32（请确认已开机并连接同一 WiFi）';
            notifyListeners();
            await Future.delayed(const Duration(seconds: 5));
            continue;
          }
        }

        _status = '连接 $_espIp:$kCmdPort ...';
        notifyListeners();
        _tcpSub?.cancel();
        _tcp?.destroy();
        _tcp = await Socket.connect(_espIp, kCmdPort,
            timeout: const Duration(seconds: 4));
        _tcp!.setOption(SocketOption.tcpNoDelay, true);
        _tcpSub = _tcp!.listen(_onTcpData,
            onError: (_) => _onLost(), onDone: _onLost);

        // GPS 通道（失败不阻塞主通道）
        try {
          _gpsSub?.cancel();
          _gpsTcp?.destroy();
          _gpsTcp = await Socket.connect(_espIp, kGpsPort,
              timeout: const Duration(seconds: 4));
          _gpsSub = _gpsTcp!.listen(_onGpsData,
              onError: (_) => _onGpsLost(), onDone: _onGpsLost);
        } catch (_) {
          _status = '已连接 $_espIp（GPS 通道未连上，将重试）';
        }

        _connected = true;
        _status = '已连接 $_espIp';
        notifyListeners();
        sendQueryStatus();
      } catch (e) {
        fixedIpAttempts++;
        _status = '连接失败: $e（5 秒后自动重试）';
        notifyListeners();
        await Future.delayed(const Duration(seconds: 5));
      }
    }
    _connecting = false;
  }

  /// 扫描网段找 8090 端口开放的 ESP32（分批并发探测）
  /// 优先扫描本机 IP 所在网段（热点/路由器自适应），失败回退常见网段
  Future<String?> _discoverEspIp() async {
    final candidates = <String>{};
    // 1) 本机网段（NetworkInterface 推导）
    try {
      final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final i in ifaces) {
        for (final addr in i.addresses) {
          final ip = addr.address;
          if (ip.startsWith('192.168.')) {
            candidates.add(ip.substring(0, ip.lastIndexOf('.') + 1));
          }
        }
      }
    } catch (_) {}
    // 2) 常见热点/路由器网段回退 (含 ESP32 兜底 AP 模式 192.168.4.x)
    for (final base in ['192.168.191.', '192.168.96.', '192.168.43.',
        '192.168.137.', '192.168.4.', '192.168.1.', '192.168.0.']) {
      candidates.add(base);
    }

    for (final base in candidates) {
      _status = '扫描 $base x ...';
      notifyListeners();
      for (int start = 2; start <= 254; start += 30) {
        final batch = <Future<String?>>[];
        final end = (start + 29) < 254 ? start + 29 : 254;
        for (int i = start; i <= end; i++) {
          batch.add(_probePort('$base$i', kCmdPort));
        }
        for (final f in batch) {
          final ip = await f;
          if (ip != null) return ip;
        }
      }
    }
    return null;
  }

  Future<String?> _probePort(String ip, int port) async {
    try {
      final s = await Socket.connect(ip, port,
          timeout: const Duration(milliseconds: 400));
      s.destroy();
      return ip;
    } catch (_) {
      return null;
    }
  }

  // ---------- TCP 8090 数据 ----------
  void _onTcpData(List<int> data) {
    _tcpBuf.addAll(data);
    _drainTcpBuffer();
  }

  /// 状态帧定长 20B: [0xAA][0x10][0xFF] + 4×3B 模块状态 + 4B heap + [0x55]
  /// 按位置校验而非搜索 0xAA/0x55（payload 中可能恰好出现这两个字节）
  void _drainTcpBuffer() {
    while (_tcpBuf.length >= 20) {
      if (_tcpBuf[0] == FwProtocol.head &&
          _tcpBuf[1] == FwProtocol.cmdStatusReport &&
          _tcpBuf[2] == 0xFF &&
          _tcpBuf[19] == FwProtocol.tail) {
        _parseStatusFrame(Uint8List.fromList(_tcpBuf.sublist(0, 20)));
        _tcpBuf.removeRange(0, 20);
      } else {
        _tcpBuf.removeAt(0); // 滑动找有效帧头
      }
    }
  }

  void _parseStatusFrame(Uint8List f) {
    if (f.length < 4 || f[0] != FwProtocol.head || f.last != FwProtocol.tail) {
      return;
    }
    final cmd = f[1];
    if (cmd == FwProtocol.cmdStatusReport && f.length >= 3 + 12 + 4 + 1) {
      final mods = <ModuleStatus>[];
      for (int i = 0; i < 4; i++) {
        final off = 3 + i * 3;
        mods.add(ModuleStatus(
          ModuleId.fromCode(f[off]),
          ModuleState.fromCode(f[off + 1]),
          f[off + 2],
        ));
      }
      final bd = ByteData.sublistView(f);
      final heap = bd.getUint32(f.length - 5, Endian.little);
      _deviceStatus = DeviceStatus(mods, heap);
      _lastStatusFrameAt = DateTime.now();
      notifyListeners();
    }
  }

  // ---------- TCP 8085 GPS 数据（16B 定长帧，处理粘包/分包） ----------
  void _onGpsData(List<int> data) {
    _gpsBuf.addAll(data);
    while (_gpsBuf.length >= 16) {
      final frame = Uint8List.fromList(_gpsBuf.sublist(0, 16));
      _gpsBuf.removeRange(0, 16);
      lastGpsFrame = frame;
      onGpsFrame?.call(frame);
      notifyListeners();
    }
  }

  void _onGpsLost() {
    // GPS 通道断开：不打断主通道，5 秒后重连 GPS
    if (!_connected) return;
    Future.delayed(const Duration(seconds: 5), () async {
      if (!_connected || !_autoRetry) return;
      try {
        _gpsSub?.cancel();
        _gpsTcp?.destroy();
        _gpsTcp = await Socket.connect(kEspIp, kGpsPort,
            timeout: const Duration(seconds: 4));
        _gpsSub = _gpsTcp!.listen(_onGpsData,
            onError: (_) => _onGpsLost(), onDone: _onGpsLost);
      } catch (_) {}
    });
  }

  // ---------- 断线重连 ----------
  void _onLost() {
    if (!_connected) return;
    _connected = false;
    _status = '连接断开，自动重连中...';
    notifyListeners();
    // 延迟调度重连: 直接调 autoConnect 可能与进行中的连接循环竞态
    // (_connecting=true 时会被静默丢弃且无人再触发 → 永久"未连接")
    Future.delayed(const Duration(seconds: 2), () {
      if (!_connected && _autoRetry) autoConnect();
    });
  }

  // ---------- 命令 ----------
  /// 发送模块启停命令; 返回是否发送成功 (未连接时返回 false)
  Future<bool> setModule(ModuleId id, bool enable) async {
    if (_tcp != null && _connected) {
      _tcp!.add(FwProtocol.setModule(id, enable));
      return true;
    }
    return false;
  }

  Future<void> sendQueryStatus() async {
    if (_tcp != null && _connected) {
      _tcp!.add(FwProtocol.queryStatus());
    }
  }

  // ---------- 断开 ----------
  Future<void> disconnect() async {
    _autoRetry = false;
    _tcpSub?.cancel();
    _gpsSub?.cancel();
    try {
      _tcp?.destroy();
    } catch (_) {}
    try {
      _gpsTcp?.destroy();
    } catch (_) {}
    _tcp = null;
    _gpsTcp = null;
    _connected = false;
    _status = '已断开';
    notifyListeners();
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }
}

/// WGS-84 → GCJ-02 坐标转换（高德/腾讯地图使用）
class GpsConverter {
  static const double a = 6378245.0;
  static const double ee = 0.006693421622965943;

  static double _transformLat(double x, double y) {
    var ret = -100.0 +
        2.0 * x +
        3.0 * y +
        0.2 * y * y +
        0.1 * x * y +
        0.2 * math.sqrt(x.abs());
    ret += (20.0 * math.sin(6.0 * x * math.pi) +
        20.0 * math.sin(2.0 * x * math.pi)) *
        2.0 /
        3.0;
    ret += (20.0 * math.sin(y * math.pi) +
        40.0 * math.sin(y / 3.0 * math.pi)) *
        2.0 /
        3.0;
    ret += (160.0 * math.sin(y / 12.0 * math.pi) +
        320 * math.sin(y * math.pi / 30.0)) *
        2.0 /
        3.0;
    return ret;
  }

  static double _transformLng(double x, double y) {
    var ret = 300.0 +
        x +
        2.0 * y +
        0.1 * x * x +
        0.1 * x * y +
        0.1 * math.sqrt(x.abs());
    ret += (20.0 * math.sin(6.0 * x * math.pi) +
        20.0 * math.sin(2.0 * x * math.pi)) *
        2.0 /
        3.0;
    ret += (20.0 * math.sin(x * math.pi) +
        40.0 * math.sin(x / 3.0 * math.pi)) *
        2.0 /
        3.0;
    ret += (150.0 * math.sin(x / 12.0 * math.pi) +
        300.0 * math.sin(x / 30.0 * math.pi)) *
        2.0 /
        3.0;
    return ret;
  }

  static (double, double) wgs84ToGcj02(double lat, double lng) {
    if (lng < 72.004 || lng > 137.8347 || lat < 0.8293 || lat > 55.8271) {
      return (lat, lng); // 中国境外无需转换
    }
    var dLat = _transformLat(lng - 105.0, lat - 35.0);
    var dLng = _transformLng(lng - 105.0, lat - 35.0);
    final radLat = lat / 180.0 * math.pi;
    var magic = math.sin(radLat);
    magic = 1 - ee * magic * magic;
    final sqrtMagic = math.sqrt(magic);
    dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * math.pi);
    dLng = (dLng * 180.0) / (a / sqrtMagic * math.cos(radLat) * math.pi);
    return (lat + dLat, lng + dLng);
  }
}
