import 'dart:io';

import '../core/app_support_paths.dart';

/// 桌面端共享/镜像目标地址（支持仅填 IP，默认端口 8787）。
class PeerTarget {
  const PeerTarget({required this.host, required this.port});

  final String host;
  final int port;

  String get display => '$host:$port';

  Uri get wsUri => Uri(scheme: 'ws', host: host, port: port, path: '/peer');

  static int? parsePort(String raw) {
    if (!RegExp(r'^[0-9]{1,5}$').hasMatch(raw)) return null;
    final port = int.parse(raw);
    return port >= 1024 && port <= 65535 ? port : null;
  }

  /// 解析用户输入：`192.168.1.88` 或 `192.168.1.88:8787`。
  static PeerTarget? tryParse(String raw, {int defaultPort = 8787}) {
    final text = raw.trim();
    if (text.isEmpty || text.contains('://') || text.contains('/')) return null;
    String host = text;
    int port = defaultPort;
    final colon = text.lastIndexOf(':');
    if (colon >= 0) {
      final maybePort = parsePort(text.substring(colon + 1));
      if (maybePort == null) return null;
      host = text.substring(0, colon).trim();
      port = maybePort;
    }
    if (port < 1024 || port > 65535 || host.isEmpty || host.length > 253) {
      return null;
    }
    // 共享、镜像和协作只接受 IPv4 或主机名，避免把错误端口当作主机的一部分。
    final label = RegExp(r'^[a-zA-Z0-9_](?:[a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?$');
    if (!host.split('.').every(label.hasMatch)) return null;
    if (RegExp(r'^[0-9.]+$').hasMatch(host)) {
      final parts = host.split('.');
      if (parts.length != 4) return null;
      for (final p in parts) {
        final v = int.tryParse(p);
        if (v == null || v < 0 || v > 255) return null;
      }
    }
    return PeerTarget(host: host, port: port);
  }
}

/// 记住上次输入过的共享/镜像目标地址。
class PeerTargetStore {
  static File get _file => AppSupportPaths.file('peer_target');

  static String load() {
    try {
      return _file.readAsStringSync().trim();
    } catch (_) {
      return '192.168.';
    }
  }

  static void save(String value) {
    try {
      final f = _file;
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(value.trim(), flush: true);
    } catch (_) {}
  }
}
