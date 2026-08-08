import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/device_service.dart';

/// GPS 页 — 订阅 BLE 19B10003 的 16 字节 GPS 帧（gps 仓库协议）
/// [0-1] frame_count, [2] fix, [3] sats,
/// [4-7] lat, [8-11] lng, [12-15] speed(m/s)
/// 显示 WGS-84 原始坐标 + GCJ-02 转换后坐标，可跳转高德地图
class GpsPage extends StatefulWidget {
  final DeviceService dev;
  const GpsPage({super.key, required this.dev});

  @override
  State<GpsPage> createState() => _GpsPageState();
}

class _GpsPageState extends State<GpsPage> {
  double? _lat, _lng, _speed;
  int? _sats;
  bool _fix = false;
  int _frameCount = 0;

  @override
  void initState() {
    super.initState();
    widget.dev.onGpsFrame = _onFrame;
    // 若已有缓存帧则立即解析
    final cached = widget.dev.lastGpsFrame;
    if (cached != null) _onFrame(cached);
  }

  void _onFrame(Uint8List f) {
    if (f.length < 16) return;
    final bd = ByteData.sublistView(f);
    setState(() {
      _frameCount = bd.getUint16(0, Endian.little);
      _fix = bd.getUint8(2) == 1;
      _sats = bd.getUint8(3);
      _lat = bd.getFloat32(4, Endian.little);
      _lng = bd.getFloat32(8, Endian.little);
      _speed = bd.getFloat32(12, Endian.little);
    });
  }

  void _openAmap() {
    if (_lat == null || _lng == null) return;
    final (gcjLat, gcjLng) = GpsConverter.wgs84ToGcj02(_lat!, _lng!);
    final url =
        'https://uri.amap.com/marker?position=$gcjLng,$gcjLat&name=OpenGlass';
    Clipboard.setData(ClipboardData(text: url));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('高德地图链接已复制，可粘贴到浏览器打开')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Icon(_fix ? Icons.gps_fixed : Icons.gps_off,
                    size: 64, color: _fix ? Colors.green : Colors.grey),
                const SizedBox(height: 8),
                Text(_fix ? '定位有效' : '未定位',
                    style: Theme.of(context).textTheme.titleLarge),
                Text('帧号 $_frameCount · 卫星 $_sats',
                    style: const TextStyle(color: Colors.grey)),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _infoRow('纬度 (WGS-84)', _lat?.toStringAsFixed(6) ?? '-'),
        _infoRow('经度 (WGS-84)', _lng?.toStringAsFixed(6) ?? '-'),
        if (_lat != null && _lng != null) ...[
          _infoRow('纬度 (GCJ-02)',
              GpsConverter.wgs84ToGcj02(_lat!, _lng!).$1.toStringAsFixed(6)),
          _infoRow('经度 (GCJ-02)',
              GpsConverter.wgs84ToGcj02(_lat!, _lng!).$2.toStringAsFixed(6)),
        ],
        _infoRow('速度', _speed != null ? '${_speed!.toStringAsFixed(1)} m/s' : '-'),
        const SizedBox(height: 16),
        OutlinedButton.icon(
          icon: const Icon(Icons.map),
          label: const Text('复制高德地图链接'),
          onPressed: _lat == null ? null : _openAmap,
        ),
        const SizedBox(height: 8),
        const Text(
          '提示: 开启「GPS 导航」模块后，固件每 5 秒通过 BLE 推送一帧坐标',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }

  Widget _infoRow(String k, String v) => Card(
        child: ListTile(
          dense: true,
          title: Text(k),
          trailing: Text(v,
              style: const TextStyle(fontWeight: FontWeight.w600)),
        ),
      );
}
