import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../services/device_service.dart';

/// GPS 页 — TCP 8085 每 5 秒一帧 16 字节 GPS 帧（固件 gps_module）
/// [0-1] frame_count, [2] fix, [3] sats,
/// [4-7] lat, [8-11] lng, [12-15] speed(m/s)  (WGS-84)
/// 高德瓦片底图(GCJ-02): 显示当前坐标 + 轨迹线(每 5s 采样, 与上一点连线)
/// 导出: 地图截图 PNG + GPX 轨迹文件
class GpsPage extends StatefulWidget {
  final DeviceService dev;
  const GpsPage({super.key, required this.dev});

  @override
  State<GpsPage> createState() => _GpsPageState();
}

class _GpsPageState extends State<GpsPage> {
  double? _lat, _lng;
  double _speed = 0; // 默认 0 m/s
  int? _sats;
  bool _fix = false;
  int _frameCount = 0;

  /// 轨迹采样点 (WGS-84 原始坐标 + 采样时间)
  final List<({double lat, double lng, DateTime t})> _track = [];

  final MapController _mapCtrl = MapController();
  final GlobalKey _mapKey = GlobalKey();
  bool _mapReady = false;
  bool _follow = true; // 自动跟随最新点; 用户拖动地图后关闭

  @override
  void initState() {
    super.initState();
    widget.dev.onGpsFrame = _onFrame;
    final cached = widget.dev.lastGpsFrame;
    if (cached != null) _onFrame(cached);
  }

  void _onFrame(Uint8List f) {
    if (f.length < 16) return;
    final bd = ByteData.sublistView(f);
    final lat = bd.getFloat32(4, Endian.little);
    final lng = bd.getFloat32(8, Endian.little);
    final fix = bd.getUint8(2) == 1;
    final now = DateTime.now();
    setState(() {
      _frameCount = bd.getUint16(0, Endian.little);
      _fix = fix;
      _sats = bd.getUint8(3);
      _lat = lat;
      _lng = lng;
      _speed = bd.getFloat32(12, Endian.little);
      // 轨迹采样: 有效坐标 + 距上一点 > 1m 才记录(静止时坐标抖动不堆积)
      if (fix && lat != 0 && lng != 0) {
        final last = _track.isEmpty ? null : _track.last;
        if (last == null || _distM(last.lat, last.lng, lat, lng) > 1.0) {
          _track.add((lat: lat, lng: lng, t: now));
        }
      }
    });
    // 自动跟随最新点 (用户未手动拖动地图时)
    if (fix && lat != 0 && lng != 0 && _mapReady && _follow) {
      final (gLat, gLng) = GpsConverter.wgs84ToGcj02(lat, lng);
      final cam = _mapCtrl.camera;
      // 与当前中心距离 > 5m 才移动地图, 避免静止时每 5s 无谓重绘
      if (_distM(cam.center.latitude, cam.center.longitude, gLat, gLng) > 5) {
        _mapCtrl.move(LatLng(gLat, gLng), cam.zoom);
      }
    }
  }

  /// 简化球面距离 (米)
  double _distM(double lat1, double lng1, double lat2, double lng2) {
    const r = 6371000.0;
    const d2r = 3.141592653589793 / 180;
    final dLat = (lat2 - lat1) * d2r;
    final dLng = (lng2 - lng1) * d2r;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * d2r) * math.cos(lat2 * d2r) *
            math.sin(dLng / 2) * math.sin(dLng / 2);
    return r * 2 * math.asin(math.sqrt(a));
  }

  String _ts() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${p(n.month)}${p(n.day)}_${p(n.hour)}${p(n.minute)}${p(n.second)}';
  }

  /// 截图当前地图 → PNG 保存 + 分享
  Future<void> _exportImage() async {
    final boundary =
        _mapKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 3);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) return;
    final dir = await getApplicationDocumentsDirectory();
    final f = File('${dir.path}/track_${_ts()}.png');
    await f.writeAsBytes(bytes.buffer.asUint8List());
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('轨迹图已保存: ${f.path}')),
    );
    await SharePlus.instance.share(
      ShareParams(files: [XFile(f.path)], text: 'OpenGlass 轨迹图'),
    );
  }

  /// 导出 GPX 轨迹文件 (每点含时间戳, 可用两步路/Google Earth 打开)
  Future<void> _exportGpx() async {
    if (_track.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂无轨迹数据')),
      );
      return;
    }
    final sb = StringBuffer('<?xml version="1.0" encoding="UTF-8"?>\n');
    sb.writeln('<gpx version="1.1" creator="OpenGlass" '
        'xmlns="http://www.topografix.com/GPX/1/1">');
    sb.writeln('<trk><name>OpenGlass Track</name><trkseg>');
    for (final p in _track) {
      final t = p.t.toUtc().toIso8601String().replaceFirst('Z', '+00:00');
      sb.writeln('<trkpt lat="${p.lat.toStringAsFixed(7)}" '
          'lon="${p.lng.toStringAsFixed(7)}"><time>$t</time></trkpt>');
    }
    sb.writeln('</trkseg></trk></gpx>');
    final dir = await getApplicationDocumentsDirectory();
    final f = File('${dir.path}/track_${_ts()}.gpx');
    await f.writeAsString(sb.toString());
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('GPX 已保存: ${f.path}')),
    );
    await SharePlus.instance.share(
      ShareParams(files: [XFile(f.path)], text: 'OpenGlass 轨迹 GPX'),
    );
  }

  void _clearTrack() {
    setState(() => _track.clear());
  }

  void _locate() {
    if (_lat == null || _lng == null) return;
    final (gLat, gLng) = GpsConverter.wgs84ToGcj02(_lat!, _lng!);
    _mapCtrl.move(LatLng(gLat, gLng), 17);
    setState(() => _follow = true);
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
    // 轨迹点 → GCJ-02 (高德底图坐标系); 超过 600 点降采样, 保证缩放流畅
    final trackPts = <LatLng>[];
    final step = _track.length > 600 ? (_track.length / 600).ceil() : 1;
    for (var i = 0; i < _track.length; i += step) {
      final p = _track[i];
      final (a, b) = GpsConverter.wgs84ToGcj02(p.lat, p.lng);
      trackPts.add(LatLng(a, b));
    }
    final cur = (_lat != null && _lng != null)
        ? GpsConverter.wgs84ToGcj02(_lat!, _lng!)
        : null;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // ---- 地图 ----
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            height: 340,
            child: Stack(
              children: [
                RepaintBoundary(
                  key: _mapKey,
                  child: FlutterMap(
                    mapController: _mapCtrl,
                    options: MapOptions(
                      initialCenter: const LatLng(34.236191, 108.90864),
                      initialZoom: 15,
                      minZoom: 3,
                      maxZoom: 18, // 高德街道瓦片(style=8)最大 18 级, 19 级会 404 灰块
                      interactionOptions: const InteractionOptions(
                        flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                      ),
                      onPositionChanged: (pos, hasGesture) {
                        if (hasGesture && _follow) {
                          setState(() => _follow = false);
                        }
                      },
                      onMapReady: () => _mapReady = true,
                    ),
                    children: [
                      // 高德瓦片 (webrd 公开端点, GCJ-02; wprd 为备用端点)
                      TileLayer(
                        urlTemplate:
                            'https://webrd0{s}.is.autonavi.com/appmaptile'
                            '?lang=zh_cn&size=1&scale=1&style=8'
                            '&x={x}&y={y}&z={z}',
                        fallbackUrl:
                            'https://wprd0{s}.is.autonavi.com/appmaptile'
                            '?lang=zh_cn&size=1&scale=1&style=8'
                            '&x={x}&y={y}&z={z}',
                        subdomains: const ['0', '1', '2', '3'],
                        userAgentPackageName: 'com.openglass.openglass_app',
                        // 流畅度优化: 瓦片立即显示(无淡入闪烁), 少缓冲, 限制层级
                        tileDisplay: const TileDisplay.instantaneous(),
                        keepBuffer: 1,
                        // 灰块修复: 失败瓦片直接移除(不残留灰块), 主源失败自动切备用源
                        evictErrorTileStrategy: EvictErrorTileStrategy.dispose,
                      ),
                      // 轨迹线
                      if (trackPts.length > 1)
                        PolylineLayer(
                          polylines: [
                            Polyline(
                              points: trackPts,
                              color: Colors.blue,
                              strokeWidth: 4,
                              borderColor: Colors.white,
                              borderStrokeWidth: 1,
                            ),
                          ],
                        ),
                      // 当前位置标记
                      if (cur != null)
                        MarkerLayer(
                          markers: [
                            Marker(
                              point: LatLng(cur.$1, cur.$2),
                              width: 44,
                              height: 44,
                              child: const Icon(Icons.navigation,
                                  color: Colors.red, size: 40),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
                // ---- 地图浮层 ----
                Positioned(
                  top: 8,
                  left: 8,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.9),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _fix
                          ? '定位有效 · 卫星 $_sats · 轨迹 ${_track.length} 点'
                          : '未定位 · 等待卫星…',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                if (!_follow && cur != null)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: IconButton.filled(
                      icon: const Icon(Icons.my_location),
                      tooltip: '回到当前位置',
                      onPressed: _locate,
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _infoRow('纬度 (WGS-84)', _lat?.toStringAsFixed(6) ?? '-'),
        _infoRow('经度 (WGS-84)', _lng?.toStringAsFixed(6) ?? '-'),
        if (cur != null) ...[
          _infoRow('纬度 (GCJ-02)', cur.$1.toStringAsFixed(6)),
          _infoRow('经度 (GCJ-02)', cur.$2.toStringAsFixed(6)),
        ],
        _infoRow('速度', '${_speed.toStringAsFixed(1)} m/s'),
        _infoRow('帧号', '$_frameCount'),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.delete_sweep),
                label: const Text('清空轨迹'),
                onPressed: _track.isEmpty ? null : _clearTrack,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                icon: const Icon(Icons.image_outlined),
                label: const Text('导出图片'),
                onPressed: _track.isEmpty ? null : _exportImage,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                icon: const Icon(Icons.route),
                label: const Text('导出 GPX'),
                onPressed: _track.isEmpty ? null : _exportGpx,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.map),
          label: const Text('复制高德地图链接'),
          onPressed: _lat == null ? null : _openAmap,
        ),
        const SizedBox(height: 8),
        const Text(
          '提示: 开启「GPS 导航」模块后，固件每 5 秒推送一帧坐标，自动记录轨迹（静止时去重）。拖动地图停止跟随，点右下角定位按钮回到当前位置。',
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
