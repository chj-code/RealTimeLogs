import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../replay/replay_api.dart';
import '../shared/lan_address.dart';

/// 手机设备信息（在线 / 断联均用于桌面端列表展示；仅在线设备可发交互命令）。
class ConnectedDevice {
  const ConnectedDevice({
    required this.connectionId,
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.model,
    required this.appVersion,
    required this.ip,
    required this.session,
    required this.connectedAt,
    this.loginAccount,
    this.preferencesSupported = false,
    this.appBuild = '',
    this.buildId = '',
    this.env = '',
    this.debugControlSupported = false,
    this.debugState = const {},
    this.online = true,
    this.disconnectedAt,
  });

  /// 本次 WebSocket 连接的唯一标识，用于向该连接发命令。
  final String connectionId;
  final String deviceId;
  final String name;
  final String platform;
  final String model;
  final String appVersion;
  final String? loginAccount;
  final bool preferencesSupported;
  final String appBuild;
  final String buildId;
  final String ip;
  final String session;
  final DateTime connectedAt;
  final String env;
  final bool debugControlSupported;
  final Map<String, Object?> debugState;

  /// 当前是否在线；断联后仍保留在本轮监听生命周期内，便于回看日志。
  final bool online;

  /// 断联时间；在线时为空。
  final DateTime? disconnectedAt;

  String get displayName =>
      name.isNotEmpty ? name : (session.isNotEmpty ? session : ip);

  /// 跨重连识别同一台设备的稳定键：按 IP + 设备名去重。
  /// hello 到达前可能只有 IP，此时用临时键，hello 后会合并到正式键。
  String get identityKey {
    final ipNorm = ip.trim();
    final nameNorm = name.trim();
    final hasIp = ipNorm.isNotEmpty && ipNorm != 'unknown';
    if (hasIp && nameNorm.isNotEmpty) return 'ipname:$ipNorm|$nameNorm';
    if (hasIp) return 'ip:$ipNorm';
    if (nameNorm.isNotEmpty) return 'name:$nameNorm';
    if (deviceId.isNotEmpty) return 'id:$deviceId';
    if (session.isNotEmpty) return 'session:$session';
    return connectionId.isNotEmpty ? 'conn:$connectionId' : '';
  }

  /// 是否与 [other] 视为同一台物理设备（IP 相同，且设备名一致或任一方尚无名）。
  bool isSamePhysicalDevice(ConnectedDevice other) {
    final a = ip.trim();
    final b = other.ip.trim();
    if (a.isEmpty || b.isEmpty || a == 'unknown' || b == 'unknown') {
      return false;
    }
    if (a != b) return false;
    final an = name.trim();
    final bn = other.name.trim();
    if (an.isNotEmpty && bn.isNotEmpty) return an == bn;
    return true;
  }

  ConnectedDevice copyWith({
    String? connectionId,
    String? deviceId,
    String? name,
    String? platform,
    String? model,
    String? appVersion,
    String? loginAccount,
    bool? preferencesSupported,
    String? appBuild,
    String? buildId,
    String? ip,
    String? session,
    DateTime? connectedAt,
    String? env,
    bool? debugControlSupported,
    Map<String, Object?>? debugState,
    bool? online,
    DateTime? disconnectedAt,
    bool clearDisconnectedAt = false,
  }) {
    return ConnectedDevice(
      connectionId: connectionId ?? this.connectionId,
      deviceId: deviceId ?? this.deviceId,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      model: model ?? this.model,
      appVersion: appVersion ?? this.appVersion,
      loginAccount: loginAccount ?? this.loginAccount,
      preferencesSupported: preferencesSupported ?? this.preferencesSupported,
      appBuild: appBuild ?? this.appBuild,
      buildId: buildId ?? this.buildId,
      ip: ip ?? this.ip,
      session: session ?? this.session,
      connectedAt: connectedAt ?? this.connectedAt,
      env: env ?? this.env,
      debugControlSupported:
          debugControlSupported ?? this.debugControlSupported,
      debugState: debugState ?? this.debugState,
      online: online ?? this.online,
      disconnectedAt: clearDisconnectedAt
          ? null
          : (disconnectedAt ?? this.disconnectedAt),
    );
  }
}

/// 手机端返回的本地日志文件元信息。
class RemoteLogFile {
  const RemoteLogFile({
    required this.name,
    required this.bytes,
    required this.modified,
    required this.isCurrent,
  });

  final String name;
  final int bytes;
  final DateTime? modified;
  final bool isCurrent;
}

/// 手机端返回的远程截屏结果。
class RemoteScreenshot {
  const RemoteScreenshot({
    required this.bytes,
    required this.width,
    required this.height,
    required this.capturedAt,
    required this.mime,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final DateTime? capturedAt;
  final String mime;
}

/// 收到他人共享本地日志时的待确认请求。
class IncomingShareOffer {
  const IncomingShareOffer({
    required this.id,
    required this.fromIp,
    required this.fromName,
    required this.deviceName,
    required this.fileName,
    required this.bytes,
  });

  final String id;
  final String fromIp;
  final String fromName;
  final String deviceName;
  final String fileName;
  final int bytes;
}

/// 收到他人实时镜像申请时的待确认请求。
class IncomingMirrorOffer {
  const IncomingMirrorOffer({
    required this.id,
    required this.mirrorId,
    required this.fromIp,
    required this.fromName,
    required this.deviceName,
    this.reconnect = false,
  });

  final String id;
  final String mirrorId;
  final String fromIp;
  final String fromName;
  final String deviceName;
  final bool reconnect;
}

/// 正在运行的入站实时镜像快照。
class ActiveInboundMirror {
  const ActiveInboundMirror({
    required this.mirrorId,
    required this.fromIp,
    required this.fromName,
    required this.deviceName,
    required this.connectedAt,
  });

  final String mirrorId;
  final String fromIp;
  final String fromName;
  final String deviceName;
  final DateTime connectedAt;

  String get displayLabel =>
      deviceName.isNotEmpty ? '镜像 · $deviceName ($fromIp)' : '镜像 · $fromIp';
}

class _InboundMirrorSession {
  _InboundMirrorSession({
    required this.mirrorId,
    required this.socket,
    required this.fromIp,
    required this.fromName,
    required this.deviceName,
    required this.connectedAt,
  });

  final String mirrorId;
  final WebSocket socket;
  final String fromIp;
  final String fromName;
  final String deviceName;
  final DateTime connectedAt;

  ActiveInboundMirror toSnapshot() => ActiveInboundMirror(
    mirrorId: mirrorId,
    fromIp: fromIp,
    fromName: fromName,
    deviceName: deviceName,
    connectedAt: connectedAt,
  );
}

class _PhoneSession {
  _PhoneSession({
    required this.connectionId,
    required this.socket,
    required this.ip,
    required this.connectedAt,
  });

  final String connectionId;
  final WebSocket socket;
  final String ip;
  final DateTime connectedAt;
  String deviceId = '';
  String name = '';
  String platform = '';
  String model = '';
  String appVersion = '';
  String? loginAccount;
  bool preferencesSupported = false;
  String appBuild = '';
  String buildId = '';
  String session = '';
  String env = '';
  bool debugControlSupported = false;
  Map<String, Object?> debugState = const {};

  ConnectedDevice toSnapshot({bool online = true, DateTime? disconnectedAt}) =>
      ConnectedDevice(
        connectionId: connectionId,
        deviceId: deviceId,
        name: name,
        platform: platform,
        model: model,
        appVersion: appVersion,
        loginAccount: loginAccount,
        preferencesSupported: preferencesSupported,
        appBuild: appBuild,
        buildId: buildId,
        ip: ip,
        session: session,
        connectedAt: connectedAt,
        env: env,
        debugControlSupported: debugControlSupported,
        debugState: Map<String, Object?>.unmodifiable(debugState),
        online: online,
        disconnectedAt: disconnectedAt,
      );
}

class _PendingRequest<T> {
  _PendingRequest({
    required this.connectionId,
    required this.completer,
    required this.timer,
  });

  final String connectionId;
  final Completer<T> completer;
  final Timer timer;
  final BytesBuilder chunks = BytesBuilder(copy: false);

  void completeSafely(Object? value) {
    if (completer.isCompleted) return;
    if (value is T) {
      completer.complete(value);
    } else {
      completer.completeError(
        FormatException('设备返回了不匹配的响应类型（期望 $T，收到 ${value.runtimeType}）'),
      );
    }
  }
}

/// 手机 App 日志中转服务。纯 Dart 实现，不依赖 Flutter，可被测试和命令行直接调用。
///
/// - `/ingest`：手机出站连接，无需配对码。每个 WebSocket 文本帧是一段 JSON：
///   `{"session": "...", "entries": [...]}`。
/// - `/view`：网页（分析器）连接，收到与手机相同的帧。新连接会先回放最近缓存的帧；
///   网页发送文本 `clear` 会清空缓存。
/// - `/`：分析器页面。只允许本机访问，局域网里的其它设备无法打开。
class RelayServer {
  /// 回放缓存默认上限：512MB。超出后从最旧的帧开始丢弃。
  static const defaultMaxBufferBytes = 512 * 1024 * 1024;

  RelayServer({
    required this.loadViewer,
    this.maxFrameBytes = 4 * 1024 * 1024,
    this.maxBufferBytes = defaultMaxBufferBytes,
    ReplayApi? replayApi,
  }) : replayApi = replayApi ?? ReplayApi();

  /// 日志页「重写请求」：桌面端直接发请求，`/api/replay/*`。
  final ReplayApi replayApi;

  /// 读取分析器页面的 HTML。
  final Future<String> Function() loadViewer;

  /// 单帧最大字节数，超过的帧直接丢弃。
  final int maxFrameBytes;

  /// 回放缓存上限（UTF-8 字节）。超过后从最旧的帧开始丢弃。
  final int maxBufferBytes;

  HttpServer? _server;

  /// 只绑定本机的分析器服务：提供页面和 `/view`，不接收手机。
  /// 它不受“开始 / 暂停监听”影响，所以没开始监听时也能打开页面、导入外部日志。
  HttpServer? _viewerServer;

  /// 最近一次成功监听的端口。暂停后 HttpServer 会关掉，这个值留下来给界面继续展示。
  int? _lastPort;
  final Set<WebSocket> _phones = {};
  final Map<WebSocket, _PhoneSession> _phoneSessions = {};

  /// 本轮监听生命周期内已断联、但仍保留展示的设备（key = [ConnectedDevice.identityKey]）。
  final Map<String, ConnectedDevice> _disconnectedDevices = {};
  final Set<WebSocket> _peers = {};
  final Map<String, _InboundMirrorSession> _inboundMirrors = {};
  final _mirrorSequences = <String, int>{};
  void Function(String message)? onMirrorGap;
  final Set<String> _acceptedMirrorIds = {};
  final Map<String, _PendingRequest<dynamic>> _pendingRequests = {};
  int _nextConnId = 0;
  int _nextReqId = 0;
  final Set<WebSocket> _viewers = {};
  final ListQueue<({int seq, String raw, int bytes, String session})> _frames =
      ListQueue();

  // 设备卡片按物理设备去重，日志链则要保留每次启动的型号，直到对应帧全部淘汰。
  final _logDevices =
      <String, ({String name, String model, String ip, int lastSeq})>{};

  void _rememberLogDevice(_PhoneSession phone, int seq) {
    final id = phone.session;
    final previous = _logDevices[id];
    _logDevices[id] = (
      name: phone.name.isEmpty ? previous?.name ?? '' : phone.name,
      model: phone.model.isEmpty ? previous?.model ?? '' : phone.model,
      ip: phone.ip,
      lastSeq: seq,
    );
  }

  List<Map<String, Object>> get logSessions {
    final online = {
      for (final phone in _phoneSessions.values)
        if (phone.session.isNotEmpty) phone.session: phone,
    };
    return [
      for (final id in {..._logDevices.keys, ...online.keys})
        {
          'session': id,
          'name': _logDevices[id]?.name ?? online[id]!.name,
          'model': _logDevices[id]?.model ?? online[id]!.model,
          'ip': _logDevices[id]?.ip ?? online[id]!.ip,
          'online': online.containsKey(id),
        },
    ];
  }

  /// 帧序号（递增）。网页重新连接时据此只补发它没收到的帧。
  int _seq = 0;

  /// 最近一次已经送达网页的帧序号。
  int _deliveredSeq = 0;
  int _bufferBytes = 0;
  int _frameCount = 0;
  int _entryCount = 0;
  int _rejectedCount = 0;
  String? _viewerHtml;
  final StreamController<void> _changes = StreamController<void>.broadcast();
  final StreamController<({String session, List<dynamic> entries})>
  _phoneLogFrames =
      StreamController<({String session, List<dynamic> entries})>.broadcast();

  /// 状态变化（连接数、收到的帧数等）时通知，界面据此刷新。
  Stream<void> get changes => _changes.stream;

  /// 本机收到手机日志帧时广播，供出站实时镜像转发。
  Stream<({String session, List<dynamic> entries})> get phoneLogFrames =>
      _phoneLogFrames.stream;

  Iterable<({String session, List<dynamic> entries})> mirrorHistory() sync* {
    var bytes = 0;
    final recent = <String>[];
    for (final frame in _frames.toList().reversed) {
      bytes += frame.bytes;
      if (bytes > 16 * 1024 * 1024 || recent.length >= 4000) break;
      recent.add(frame.raw);
    }
    for (final raw in recent.reversed) {
      final data = jsonDecode(raw);
      if (data is Map && data['session'] is String && data['entries'] is List) {
        yield (
          session: data['session'] as String,
          entries: data['entries'] as List,
        );
      }
    }
  }

  /// 当前活跃的入站实时镜像会话列表。
  List<ActiveInboundMirror> get inboundMirrors => [
    for (final m in _inboundMirrors.values) m.toSnapshot(),
  ];

  /// 本机 AI API：读取工作台当前来源（viewer）或筛选结果（view）。
  Future<String?> Function(String mode)? onApiViewerLogs;

  /// 收到他人共享本地日志请求时的确认回调（返回 true 接受，false 拒绝）。
  Future<bool> Function(IncomingShareOffer offer)? onShareOffer;

  /// 独立翻译协作端点，由翻译模块处理邀请和权限。
  Future<void> Function(HttpRequest request)? onDartTranslationRequest;

  /// 本地日志共享传输完成回调。
  FutureOr<void> Function(IncomingShareOffer offer, Uint8List bytes)?
  onShareFileReceived;

  /// 收到他人实时镜像请求时的确认回调（返回 true 接受，false 拒绝）。
  Future<bool> Function(IncomingMirrorOffer offer)? onMirrorOffer;

  /// 实时镜像建立回调（用于打开独立 Tab）。
  FutureOr<void> Function(ActiveInboundMirror mirror)? onMirrorStarted;

  /// 收到实时镜像日志条目回调。只有成功返回才确认；失败抛出，由接收层重试。
  FutureOr<void> Function(
    String mirrorId,
    String session,
    List<dynamic> entries,
  )?
  onMirrorEntries;

  /// 实时镜像断开回调。
  void Function(String mirrorId, String reason)? onMirrorClosed;
  bool get isRunning => _server != null;
  int get port => _server?.port ?? 0;

  /// 暂停后仍是上次监听的端口；还没成功监听过则为空。
  int? get lastPort => _lastPort;

  /// 本机分析器服务的端口；还没调用 [startViewer] 时为空。
  int? get viewerPort => _viewerServer?.port;
  int get phoneCount => _phones.length;

  /// 当前在线设备。
  List<ConnectedDevice> get devices => [
    for (final s in _phoneSessions.values) s.toSnapshot(),
  ];

  /// 本轮已断联但仍保留的设备（可回看其已推送日志，不可再发远程命令）。
  /// 已有同物理设备在线时不返回，避免重连窗口出现双卡片。
  List<ConnectedDevice> get disconnectedDevices {
    final online = devices;
    final list = _disconnectedDevices.values
        .where((d) => !online.any((o) => o.isSamePhysicalDevice(d)))
        .toList(growable: false);
    list.sort((a, b) {
      final at = a.disconnectedAt ?? a.connectedAt;
      final bt = b.disconnectedAt ?? b.connectedAt;
      return bt.compareTo(at);
    });
    return list;
  }

  /// 在线 + 断联设备合计（同一生命周期内出现过的设备）。
  List<ConnectedDevice> get allDevices => [...devices, ...disconnectedDevices];

  int get viewerCount => _viewers.length;
  int get frameCount => _frameCount;
  int get entryCount => _entryCount;
  int get rejectedCount => _rejectedCount;

  /// 当前仍留在回放缓存里的日志大小，单位是 UTF-8 字节。
  int get bufferBytes => _bufferBytes;

  /// 启动本机分析器服务（只监听 127.0.0.1，端口自动分配）并返回端口。重复调用返回同一个端口。
  /// 页面地址固定后，开始 / 暂停 / 换端口监听都不会让页面重新加载，已导入的日志不会丢。
  Future<int> startViewer() async {
    final existing = _viewerServer;
    if (existing != null) return existing.port;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _viewerServer = server;
    server.listen(_handleViewer, onError: (_) {});
    return server.port;
  }

  /// 启动（或暂停后继续）监听。[address] 默认监听所有网卡，手机才能从局域网连进来。
  /// 暂停前收到的日志仍在回放缓存里，新连接的网页会收到它们。
  Future<void> start({required int port, InternetAddress? address}) async {
    if (_server != null) return;
    final server = await HttpServer.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    _server = server;
    _lastPort = server.port;
    server.listen(_handle, onError: (_) {});
    _notify();
  }

  /// 暂停监听并断开所有手机。已收到的日志和统计保留，可用 [start] 继续。
  /// 本机分析器页面保持连接，仍可查看和导入日志。
  /// 当前在线设备会进入断联列表，仍属同一监听生命周期。
  Future<void> stop() async {
    final server = _server;
    if (server == null) return;
    _server = null;
    final sockets = [..._phones];
    final sessions = [..._phoneSessions.values];
    _phones.clear();
    _phoneSessions.clear();
    final now = DateTime.now();
    for (final session in sessions) {
      _rememberDisconnected(session, at: now);
    }
    for (final pending in _pendingRequests.values) {
      pending.timer.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(StateError('服务已暂停'));
      }
    }
    _pendingRequests.clear();
    for (final ws in sockets) {
      unawaited(ws.close());
    }
    for (final ws in _peers.toList()) {
      try {
        ws.add(jsonEncode({'v': 1, 'type': 'mirror_stop', 'reason': 'paused'}));
      } catch (_) {}
      unawaited(ws.close().catchError((_) {}));
    }
    _peers.clear();
    for (final m in _inboundMirrors.values.toList()) {
      onMirrorClosed?.call(m.mirrorId, 'paused');
    }
    _inboundMirrors.clear();
    _acceptedMirrorIds.clear();
    _mirrorSequences.clear();
    await server.close(force: true);
    _notify();
  }

  /// 接收方主动断开某条入站实时镜像：先发 mirror_stop 通知对端直接断开。
  Future<void> stopInboundMirror(String mirrorId) async {
    final session = _inboundMirrors.remove(mirrorId);
    _acceptedMirrorIds.remove(mirrorId);
    _mirrorSequences.remove(mirrorId);
    if (session == null) return;
    _peers.remove(session.socket);
    try {
      session.socket.add(
        jsonEncode({
          'v': 1,
          'type': 'mirror_stop',
          'mirrorId': mirrorId,
          'reason': 'peer_closed',
        }),
      );
    } catch (_) {}
    await session.socket.close().catchError((_) {});
    onMirrorClosed?.call(mirrorId, 'local_closed');
    _notify();
  }

  /// 清空回放缓存和统计。网页点“清空”时会调用，避免旧日志在重连后被回放。
  void clearData() {
    _frames.clear();
    _logDevices.clear();
    _bufferBytes = 0;
    _frameCount = 0;
    _entryCount = 0;
    _rejectedCount = 0;
    _notify();
  }

  Future<void> dispose() async {
    await stop();
    final viewers = [..._viewers];
    _viewers.clear();
    for (final ws in viewers) {
      unawaited(ws.close());
    }
    final viewerServer = _viewerServer;
    _viewerServer = null;
    await viewerServer?.close(force: true);
    await _phoneLogFrames.close();
    await _changes.close();
  }

  /// 主动断开指定设备：先发 disconnect 命令（App 收到后不再自动重连），再关闭连接。
  Future<void> disconnectDevice(String connectionId) async {
    final session = _findPhone(connectionId);
    if (session == null) return;
    try {
      session.socket.add(
        jsonEncode(const {
          'v': 1,
          'type': 'disconnect',
          'reason': 'desktop_kick',
        }),
      );
    } catch (_) {}
    _dropPhone(session.socket);
    try {
      await session.socket
          .close(WebSocketStatus.normalClosure)
          .timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  /// 查询指定设备的本地日志文件列表。
  Future<List<RemoteLogFile>> listDeviceFiles(
    String connectionId, {
    Duration timeout = const Duration(seconds: 15),
  }) {
    return _sendRequest<List<RemoteLogFile>>(
      connectionId,
      (req) => {'v': 1, 'type': 'list_files', 'req': req},
      timeout: timeout,
    );
  }

  Future<Map<String, Object?>> listDevicePreferences(String connectionId) {
    if (_findPhone(connectionId)?.preferencesSupported != true) {
      return Future.error(StateError('设备未连接或当前 App 不支持 App键值，请更新 App 后重连'));
    }
    return _sendRequest<Map<String, Object?>>(
      connectionId,
      (req) => {'v': 1, 'type': 'list_preferences', 'req': req},
      timeout: const Duration(seconds: 15),
    );
  }

  Future<bool> deleteDevicePreference(String connectionId, String key) {
    if (_findPhone(connectionId)?.preferencesSupported != true) {
      return Future.error(StateError('设备未连接或当前 App 不支持 App键值'));
    }
    return _sendRequest<bool>(
      connectionId,
      (req) => {
        'v': 1, 'type': 'delete_preference', 'req': req,
        'key': key, 'confirmed': true,
      },
      timeout: const Duration(seconds: 15),
    );
  }

  /// 从指定设备下载某个本地日志文件。
  Future<Uint8List> downloadDeviceFile(
    String connectionId,
    String fileName, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    return _sendRequest<Uint8List>(
      connectionId,
      (req) => {'v': 1, 'type': 'download_file', 'req': req, 'file': fileName},
      timeout: timeout,
    );
  }

  /// 请求指定设备截取当前 App 画面（附带时间水印）。
  Future<RemoteScreenshot> captureDeviceScreen(
    String connectionId, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    return _sendRequest<RemoteScreenshot>(
      connectionId,
      (req) => {'v': 1, 'type': 'capture_screen', 'req': req},
      timeout: timeout,
    );
  }

  /// 获取指定设备当前的 UI 调试开关状态。
  Future<Map<String, Object?>> getDeviceDebugState(
    String connectionId, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    return _sendRequest<Map<String, Object?>>(
      connectionId,
      (req) => {'v': 1, 'type': 'get_debug_state', 'req': req},
      timeout: timeout,
    );
  }

  /// 向指定设备发送白名单 UI 调试命令，返回更新后的状态。
  Future<Map<String, Object?>> sendDebugCommand(
    String connectionId,
    String action, {
    Map<String, Object?> args = const {},
    Duration timeout = const Duration(seconds: 5),
  }) {
    return _sendRequest<Map<String, Object?>>(
      connectionId,
      (req) => {
        'v': 1,
        'type': 'debug_command',
        'req': req,
        'action': action,
        'args': args,
      },
      timeout: timeout,
    );
  }

  _PhoneSession? _findPhone(String connectionId) {
    for (final s in _phoneSessions.values) {
      if (s.connectionId == connectionId) return s;
    }
    return null;
  }

  Future<T> _sendRequest<T>(
    String connectionId,
    Map<String, Object?> Function(String req) buildPayload, {
    required Duration timeout,
  }) {
    final session = _findPhone(connectionId);
    if (session == null) {
      return Future<T>.error(StateError('设备已断开连接'));
    }
    final reqId = 'r${++_nextReqId}';
    final completer = Completer<T>();
    final timer = Timer(timeout, () {
      final pending = _pendingRequests.remove(reqId);
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(TimeoutException('等待设备响应超时'));
      }
    });
    _pendingRequests[reqId] = _PendingRequest<T>(
      connectionId: connectionId,
      completer: completer,
      timer: timer,
    );
    try {
      session.socket.add(jsonEncode(buildPayload(reqId)));
    } catch (error) {
      final pending = _pendingRequests.remove(reqId);
      pending?.timer.cancel();
      if (!completer.isCompleted) completer.completeError(error);
    }
    return completer.future;
  }

  /// 本机所有 IPv4 局域网地址，用于告诉手机该连哪个地址。
  static Future<List<LanAddress>> lanAddresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    return LanAddress.sorted([
      for (final interface in interfaces)
        for (final address in interface.addresses)
          LanAddress(address.address, interface.name),
    ]);
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      switch (request.uri.path) {
        case '/ingest':
          await _acceptPhone(request);
        case '/dart-translations':
          final handler = onDartTranslationRequest;
          if (handler == null) {
            await _reply(
              request,
              HttpStatus.notFound,
              'translation unavailable',
            );
          } else {
            await handler(request);
          }
        case '/peer':
          await _acceptPeer(request);
        case '/view':
          await _acceptViewer(request);
        case '/':
        case '/index.html':
          await _servePage(request);
        default:
          await _reply(request, HttpStatus.notFound, 'not found');
      }
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  /// 本机分析器服务：页面、`/view`，以及仅本机可访问的 HTTP API。
  Future<void> _handleViewer(HttpRequest request) async {
    try {
      switch (request.uri.path) {
        case '/view':
          await _acceptViewer(request);
        case '/':
        case '/index.html':
        case '/replay':
          await _servePage(request);
        case '/api':
        case '/api/':
        case '/api/help':
          await _serveApiHelp(request);
        case '/api/status':
          await _serveApiStatus(request);
        case '/api/logs':
          await _serveApiLogs(request, asJsonl: false);
        case '/api/logs.jsonl':
          await _serveApiLogs(request, asJsonl: true);
        case final path when path.startsWith('/api/replay/'):
          if (!_isTrustedLocalRequest(request)) {
            return _reply(request, HttpStatus.forbidden, 'API 只允许本机可信来源访问');
          }
          await replayApi.handle(request);
        default:
          await _reply(request, HttpStatus.notFound, 'not found');
      }
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  bool _isLocal(HttpRequest request) =>
      request.connectionInfo?.remoteAddress.isLoopback ?? false;

  bool _isLoopbackHost(String? host) {
    if (host == null || host.isEmpty) return false;
    final name = host.split('%').first.toLowerCase();
    return name == 'localhost' ||
        name == '127.0.0.1' ||
        name == '::1' ||
        name == '[::1]';
  }

  /// Reject cross-origin browser access to the local analyzer/API surface.
  bool _isTrustedLocalRequest(HttpRequest request) {
    if (!_isLocal(request)) return false;
    final hostHeader = request.headers.value(HttpHeaders.hostHeader);
    if (hostHeader != null && hostHeader.isNotEmpty) {
      final host = Uri.tryParse('http://$hostHeader')?.host ?? hostHeader;
      if (!_isLoopbackHost(host)) return false;
    }
    final origin = request.headers.value('origin');
    if (origin == null || origin.isEmpty || origin == 'null') return true;
    final originUri = Uri.tryParse(origin);
    return originUri != null && _isLoopbackHost(originUri.host);
  }

  Future<void> _servePage(HttpRequest request) async {
    if (!_isLocal(request)) {
      return _reply(request, HttpStatus.forbidden, '页面只允许本机访问');
    }
    _viewerHtml ??= await loadViewer();
    request.response
      ..headers.contentType = ContentType.html
      ..write(_viewerHtml!);
    await request.response.close();
  }

  Future<void> _acceptPeer(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _reply(request, HttpStatus.badRequest, '需要 WebSocket 连接');
    }
    const maxShareBytes = 64 * 1024 * 1024;
    final ip = request.connectionInfo?.remoteAddress.address ?? 'unknown';
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 40);
    _peers.add(ws);

    IncomingShareOffer? activeShare;
    final shareBuffer = BytesBuilder(copy: false);
    String? activeMirrorId;

    String safeShareName(String raw) {
      final base = raw
          .replaceAll('\\', '/')
          .split('/')
          .last
          .replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_')
          .trim();
      if (base.isEmpty || base == '.' || base == '..') return 'shared.jsonl';
      return base;
    }

    void cleanup({bool notifyDisconnect = true}) {
      _peers.remove(ws);
      final mid = activeMirrorId;
      if (mid != null && identical(_inboundMirrors[mid]?.socket, ws)) {
        final removed = _inboundMirrors.remove(mid);
        if (removed != null && notifyDisconnect) {
          onMirrorClosed?.call(mid, 'disconnected');
          _notify();
        }
      }
    }

    ws
        .asyncMap((data) async {
          if (data is! String) return;
          final Object? decoded;
          try {
            decoded = jsonDecode(data);
          } catch (_) {
            return;
          }
          if (decoded is! Map) return;
          final type = decoded['type'];
          if (type is! String) return;

          switch (type) {
            case 'share_file_offer':
              final declaredBytes = int.tryParse('${decoded['bytes']}') ?? -1;
              if (declaredBytes <= 0 || declaredBytes > maxShareBytes) {
                try {
                  ws.add(jsonEncode({'v': 1, 'type': 'share_reject'}));
                } catch (_) {}
                unawaited(ws.close().catchError((_) {}));
                return;
              }
              final offer = IncomingShareOffer(
                id: 'sh${++_nextReqId}',
                fromIp: ip,
                fromName: decoded['from']?.toString() ?? ip,
                deviceName: decoded['device']?.toString() ?? '',
                fileName: safeShareName(
                  decoded['fileName']?.toString() ?? 'shared.jsonl',
                ),
                bytes: declaredBytes,
              );
              var accepted = false;
              try {
                accepted =
                    await (onShareOffer?.call(offer) ?? Future.value(false));
              } catch (_) {
                // 弹窗/回调异常时拒绝本次 offer；具体错误由 UI 侧自行提示。
                accepted = false;
              }
              if (!_peers.contains(ws)) return;
              if (!accepted) {
                try {
                  ws.add(jsonEncode({'v': 1, 'type': 'share_reject'}));
                } catch (_) {}
                unawaited(ws.close().catchError((_) {}));
                return;
              }
              // 新 offer 覆盖旧传输：清空缓冲，避免新旧分片混杂。
              activeShare = offer;
              shareBuffer.clear();
              try {
                ws.add(jsonEncode({'v': 1, 'type': 'share_accept'}));
              } catch (_) {}
            case 'file_chunk':
              if (activeShare == null) return;
              final rawChunk = decoded['data'];
              if (rawChunk is! String) return;
              try {
                final chunk = base64Decode(rawChunk);
                if (shareBuffer.length + chunk.length > maxShareBytes) {
                  activeShare = null;
                  shareBuffer.clear();
                  unawaited(ws.close().catchError((_) {}));
                  return;
                }
                shareBuffer.add(chunk);
              } catch (_) {}
            case 'file_done':
              final offer = activeShare;
              if (offer == null) return;
              activeShare = null;
              final bytes = shareBuffer.takeBytes();
              if (bytes.length != offer.bytes) {
                try {
                  ws.add(
                    jsonEncode({
                      'v': 1,
                      'type': 'share_ack',
                      'ok': false,
                      'error': 'size_mismatch',
                    }),
                  );
                } catch (_) {}
                unawaited(ws.close().catchError((_) {}));
                return;
              }
              try {
                final receive = onShareFileReceived;
                if (receive == null) throw StateError('接收端没有文件处理器');
                await receive(offer, bytes);
                ws.add(jsonEncode({'v': 1, 'type': 'share_ack', 'ok': true}));
              } catch (error) {
                ws.add(
                  jsonEncode({
                    'v': 1,
                    'type': 'share_ack',
                    'ok': false,
                    'error': '$error',
                  }),
                );
              }
              unawaited(ws.close().catchError((_) {}));
            case 'mirror_offer':
              final mirrorId =
                  decoded['mirrorId']?.toString() ?? 'm${++_nextReqId}';
              final reconnect = decoded['reconnect'] == true;
              final offer = IncomingMirrorOffer(
                id: 'mo${++_nextReqId}',
                mirrorId: mirrorId,
                fromIp: ip,
                fromName: decoded['from']?.toString() ?? ip,
                deviceName: decoded['device']?.toString() ?? '',
                reconnect: reconnect,
              );
              var accepted = false;
              if (reconnect && _acceptedMirrorIds.contains(mirrorId)) {
                accepted = true;
              } else {
                try {
                  accepted =
                      await (onMirrorOffer?.call(offer) ?? Future.value(false));
                } catch (_) {
                  accepted = false;
                }
              }
              if (!_peers.contains(ws)) return;
              if (!accepted) {
                try {
                  ws.add(
                    jsonEncode({
                      'v': 1,
                      'type': 'mirror_reject',
                      'mirrorId': mirrorId,
                    }),
                  );
                } catch (_) {}
                unawaited(ws.close().catchError((_) {}));
                return;
              }
              _acceptedMirrorIds.add(mirrorId);
              activeMirrorId = mirrorId;
              final session = _InboundMirrorSession(
                mirrorId: mirrorId,
                socket: ws,
                fromIp: ip,
                fromName: offer.fromName,
                deviceName: offer.deviceName,
                connectedAt: DateTime.now(),
              );
              _inboundMirrors[mirrorId] = session;
              try {
                ws.add(
                  jsonEncode({
                    'v': 1,
                    'type': 'mirror_accept',
                    'seq': _mirrorSequences[mirrorId] ?? 0,
                    'mirrorId': mirrorId,
                  }),
                );
              } catch (_) {}
              await onMirrorStarted?.call(session.toSnapshot());
              _notify();
            case 'mirror_gap':
              if (activeMirrorId != null) {
                onMirrorGap?.call(
                  '镜像日志缺失：帧 ${decoded['from']}–${decoded['to']}（发送端缓存已淘汰）',
                );
              }
            case 'mirror_entries':
              final mid = activeMirrorId;
              if (mid == null) return;
              final sessionName = decoded['session']?.toString() ?? '';
              final entries = decoded['entries'];
              if (sessionName.isEmpty || entries is! List) return;
              final seq = decoded['seq'];
              if (seq is! int || seq > (_mirrorSequences[mid] ?? 0)) {
                final delivered = await _deliverMirrorEntries(
                  ws,
                  mid,
                  sessionName,
                  entries,
                );
                if (!delivered) return;
                if (seq is int) _mirrorSequences[mid] = seq;
              }
              if (seq is int) {
                ws.add(
                  jsonEncode({
                    'v': 1,
                    'type': 'mirror_ack',
                    'seq': _mirrorSequences[mid] ?? 0,
                  }),
                );
              }
            case 'mirror_stop':
              final mid = activeMirrorId;
              if (mid != null && identical(_inboundMirrors[mid]?.socket, ws)) {
                _acceptedMirrorIds.remove(mid);
                _mirrorSequences.remove(mid);
                _inboundMirrors.remove(mid);
                activeMirrorId = null;
                onMirrorClosed?.call(mid, 'peer_closed');
                _notify();
              }
              unawaited(ws.close().catchError((_) {}));
          }
        })
        .listen(
          (_) {},
          onDone: () => cleanup(),
          onError: (_) {
            cleanup();
            unawaited(ws.close().catchError((_) {}));
          },
          cancelOnError: true,
        );
  }

  Future<bool> _deliverMirrorEntries(
    WebSocket socket,
    String mirrorId,
    String session,
    List<dynamic> entries,
  ) async {
    bool active() =>
        _peers.contains(socket) &&
        socket.readyState == WebSocket.open &&
        identical(_inboundMirrors[mirrorId]?.socket, socket);
    // asyncMap retains this one frame until delivery succeeds. The sender's
    // acknowledgement window limits outstanding frames and retains replay data.
    for (var attempt = 0; attempt < 8 && active(); attempt++) {
      try {
        final receive = onMirrorEntries;
        if (receive == null) throw StateError('镜像分析器未就绪');
        await Future<void>.sync(
          () => receive(mirrorId, session, entries),
        ).timeout(const Duration(seconds: 3));
        return active();
      } catch (_) {
        if (!active()) return false;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (active()) {
      onMirrorGap?.call('镜像显示持续失败，未确认的数据保留在发送端，正在尝试重新连接');
      // Do not advance the cursor. Reconnect resumes from the last successful ACK.
      unawaited(socket.close(1011, 'viewer_unavailable').catchError((_) {}));
    }
    return false;
  }

  Future<void> _acceptPhone(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _reply(request, HttpStatus.badRequest, '需要 WebSocket 连接');
    }
    final ip = request.connectionInfo?.remoteAddress.address ?? 'unknown';
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 40);
    final session = _PhoneSession(
      connectionId: 'c${++_nextConnId}',
      socket: ws,
      ip: ip,
      connectedAt: DateTime.now(),
    );
    _phones.add(ws);
    _phoneSessions[ws] = session;
    // 同物理设备重连：立刻顶替旧会话、清掉断联条，不必等 hello。
    _retireSamePhysicalSessions(session);
    _clearDisconnectedMatch(session);
    _notify();
    ws.listen(
      (data) {
        if (data is String) _onPhoneMessage(session, data);
      },
      onDone: () => _dropPhone(ws),
      onError: (_) => _dropPhone(ws),
      cancelOnError: true,
    );
  }

  /// 顶替同 IP（及可匹配设备名）的旧在线会话，避免重叠重连出现双在线卡片。
  void _retireSamePhysicalSessions(_PhoneSession incoming) {
    final snap = incoming.toSnapshot();
    final stale = <WebSocket>[
      for (final e in _phoneSessions.entries)
        if (!identical(e.value, incoming) &&
            e.value.toSnapshot().isSamePhysicalDevice(snap))
          e.key,
    ];
    for (final old in stale) {
      _dropPhone(old, remember: false);
      unawaited(old.close(1000, 'replaced').catchError((_) {}));
    }
  }

  void _dropPhone(WebSocket ws, {bool remember = true}) {
    final removed = _phones.remove(ws);
    final session = _phoneSessions.remove(ws);
    if (session != null) {
      if (remember) _rememberDisconnected(session);
      final toFail = _pendingRequests.entries
          .where((e) => e.value.connectionId == session.connectionId)
          .map((e) => e.key)
          .toList();
      for (final reqId in toFail) {
        final pending = _pendingRequests.remove(reqId);
        pending?.timer.cancel();
        if (pending != null && !pending.completer.isCompleted) {
          pending.completer.completeError(StateError('设备已断开连接'));
        }
      }
    }
    if (removed || session != null) _notify();
  }

  void _rememberDisconnected(_PhoneSession session, {DateTime? at}) {
    final snap = session.toSnapshot(
      online: false,
      disconnectedAt: at ?? DateTime.now(),
    );
    final key = snap.identityKey;
    if (key.isEmpty) return;
    // 已有同物理设备在线（重叠重连旧连接晚关）时不要写回断联列表。
    final hasOnline = _phoneSessions.values.any(
      (s) => s.toSnapshot().isSamePhysicalDevice(snap),
    );
    if (hasOnline) return;
    // 同一 IP(+名) 只保留一条断联记录，避免多次重连刷出多台「历史设备」。
    _disconnectedDevices.removeWhere((_, d) => d.isSamePhysicalDevice(snap));
    _disconnectedDevices[key] = snap;
  }

  /// 同一设备再次上线：从断联列表移除所有匹配条目。
  void _clearDisconnectedMatch(_PhoneSession session) {
    final snap = session.toSnapshot();
    final before = _disconnectedDevices.length;
    _disconnectedDevices.removeWhere((_, d) => d.isSamePhysicalDevice(snap));
    if (_disconnectedDevices.length != before) _notify();
  }

  /// 从断联列表手动移除（不影响已缓存日志）。
  bool removeDisconnectedDevice(String identityKey) {
    if (identityKey.isEmpty) return false;
    final removed = _disconnectedDevices.remove(identityKey) != null;
    if (removed) _notify();
    return removed;
  }

  void _onPhoneMessage(_PhoneSession session, String raw) {
    final size = _utf8Length(raw);
    if (size > maxFrameBytes) {
      _rejectedCount++;
      _notify();
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      _rejectedCount++;
      _notify();
      return;
    }
    if (decoded is! Map) {
      _rejectedCount++;
      _notify();
      return;
    }
    final type = decoded['type'];
    if (type is String) {
      _handleControlFrame(session, type, decoded);
      return;
    }
    // 兼容旧版：日志数据帧里带 session，同步到设备表展示。
    final s = decoded['session'];
    if (s is String && session.session != s) {
      session.session = s;
      _clearDisconnectedMatch(session);
      _notify();
    }
    _onLogFrame(session, raw, size, decoded);
  }

  void _handleControlFrame(
    _PhoneSession session,
    String type,
    Map<dynamic, dynamic> msg,
  ) {
    final req = msg['req']?.toString() ?? '';
    final request = _pendingRequests[req];
    if (request != null && request.connectionId != session.connectionId) return;
    switch (type) {
      case 'hello':
        final dev = msg['device'];
        if (dev is Map) {
          session.deviceId = dev['id']?.toString() ?? '';
          session.name = dev['name']?.toString() ?? '';
          session.platform = dev['platform']?.toString() ?? '';
          session.model = dev['model']?.toString() ?? '';
          session.appVersion = dev['appVersion']?.toString() ?? '';
          session.loginAccount = dev['loginAccount']?.toString().trim();
          session.preferencesSupported = dev['preferencesSupported'] == true;
          session.appBuild = dev['appBuild']?.toString().trim() ?? '';
          session.buildId = dev['buildId']?.toString().trim() ?? '';
          session.env = dev['env']?.toString() ?? '';
          session.debugControlSupported = dev['debugControlSupported'] == true;
        }
        final rawDebugState = msg['debugState'];
        if (rawDebugState is Map) {
          session.debugState = rawDebugState.map(
            (k, v) => MapEntry(k.toString(), v),
          );
        }
        final s = msg['session'];
        if (s is String) session.session = s;
        // 部分客户端先发日志，随后才上报型号。
        final cached = _logDevices[session.session];
        if (cached != null) _rememberLogDevice(session, cached.lastSeq);
        _clearDisconnectedMatch(session);
        _notify();
      case 'debug_state':
        final rawState = msg['state'];
        final state = rawState is Map
            ? rawState.map((k, v) => MapEntry(k.toString(), v))
            : const <String, Object?>{};
        session.debugState = state;
        _notify();
        final pending = _pendingRequests.remove(req);
        if (pending == null) return;
        pending.timer.cancel();
        pending.completeSafely(state);
      case 'disconnect':
        _dropPhone(session.socket);
        unawaited(session.socket.close().catchError((_) {}));
      case 'preferences':
      case 'preference_deleted':
        final pending = _pendingRequests[req];
        if (pending == null || pending.connectionId != session.connectionId) return;
        _pendingRequests.remove(req);
        pending.timer.cancel();
        if (type == 'preference_deleted') {
          pending.completeSafely(msg['success']);
        } else {
          final values = msg['values'];
          if (values is! Map) {
            pending.completer.completeError(const FormatException('存储数据格式错误'));
          } else {
            pending.completeSafely(values.map<String, Object?>(
              (key, value) => MapEntry(key.toString(), value),
            ));
          }
        }
      case 'files':
        final pending = _pendingRequests.remove(req);
        if (pending == null) return;
        pending.timer.cancel();
        final list = <RemoteLogFile>[];
        final rawFiles = msg['files'];
        if (rawFiles is List) {
          for (final item in rawFiles) {
            if (item is! Map) continue;
            list.add(
              RemoteLogFile(
                name: item['name']?.toString() ?? '',
                bytes: int.tryParse('${item['bytes']}') ?? 0,
                modified: DateTime.tryParse('${item['modified']}'),
                isCurrent: item['current'] == true,
              ),
            );
          }
        }
        pending.completeSafely(list);
      case 'file_chunk':
      case 'screenshot_chunk':
        final pending = _pendingRequests[req];
        final data = msg['data'];
        if (pending == null || data is! String) return;
        // 下载日志 / 截屏与共享同级上限，避免异常分片把桌面内存打满。
        const maxPhoneTransferBytes = 64 * 1024 * 1024;
        try {
          final chunk = base64Decode(data);
          if (pending.chunks.length + chunk.length > maxPhoneTransferBytes) {
            _pendingRequests.remove(req);
            pending.timer.cancel();
            pending.chunks.clear();
            if (!pending.completer.isCompleted) {
              pending.completer.completeError(
                StateError(
                  '设备传输超过 ${maxPhoneTransferBytes ~/ (1024 * 1024)} MB 上限',
                ),
              );
            }
            return;
          }
          pending.chunks.add(chunk);
        } catch (error) {
          _pendingRequests.remove(req);
          pending.timer.cancel();
          if (!pending.completer.isCompleted) {
            pending.completer.completeError(error);
          }
        }
      case 'file_done':
        final pending = _pendingRequests.remove(req);
        if (pending == null) return;
        pending.timer.cancel();
        pending.completeSafely(pending.chunks.takeBytes());
      case 'screenshot_done':
        final pending = _pendingRequests.remove(req);
        if (pending == null) return;
        pending.timer.cancel();
        pending.completeSafely(
          RemoteScreenshot(
            bytes: pending.chunks.takeBytes(),
            width: int.tryParse('${msg['width']}') ?? 0,
            height: int.tryParse('${msg['height']}') ?? 0,
            capturedAt: DateTime.tryParse('${msg['capturedAt']}'),
            mime: msg['mime']?.toString() ?? 'image/png',
          ),
        );
      case 'error':
        final pending = _pendingRequests.remove(req);
        if (pending == null) return;
        pending.timer.cancel();
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(
            StateError(msg['error']?.toString() ?? '设备返回错误'),
          );
        }
    }
  }

  Future<void> _acceptViewer(HttpRequest request) async {
    if (!_isTrustedLocalRequest(request)) {
      return _reply(request, HttpStatus.forbidden, '只允许本机可信来源连接');
    }
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _reply(request, HttpStatus.badRequest, '需要 WebSocket 连接');
    }
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 40);
    _viewers.add(ws);
    _notify();
    try {
      // replay=0：网页已经收过之前的日志，只补发它断开期间漏掉的帧；否则回放整份缓存。
      final onlyMissed = request.uri.queryParameters['replay'] == '0';
      for (final frame in _frames) {
        if (onlyMissed && frame.seq <= _deliveredSeq) continue;
        ws.add(frame.raw);
      }
      _deliveredSeq = _seq;
    } catch (_) {
      _drop(_viewers, ws);
      return;
    }
    ws.listen(
      (data) {
        if (data == 'clear') clearData();
      },
      onDone: () => _drop(_viewers, ws),
      onError: (_) => _drop(_viewers, ws),
      cancelOnError: true,
    );
  }

  void _onLogFrame(
    _PhoneSession phone,
    String raw,
    int size,
    Map<dynamic, dynamic> decoded,
  ) {
    final entries = decoded['entries'];
    if (decoded['session'] is! String || entries is! List) {
      _rejectedCount++;
      _notify();
      return;
    }
    _frameCount++;
    _entryCount += entries.length;
    final seq = ++_seq;
    _rememberLogDevice(phone, seq);
    _frames.addLast((seq: seq, raw: raw, bytes: size, session: phone.session));
    _bufferBytes += size;
    while (_frames.isNotEmpty && _bufferBytes > maxBufferBytes) {
      final oldest = _frames.removeFirst();
      _bufferBytes -= oldest.bytes;
      if (_logDevices[oldest.session]?.lastSeq == oldest.seq) {
        _logDevices.remove(oldest.session);
      }
    }
    var delivered = false;
    for (final viewer in _viewers.toList()) {
      try {
        viewer.add(raw);
        delivered = true;
      } catch (_) {
        _viewers.remove(viewer);
      }
    }
    if (delivered) _deliveredSeq = seq;
    if (!_phoneLogFrames.isClosed) {
      _phoneLogFrames.add((
        session: decoded['session'] as String,
        entries: entries,
      ));
    }
    _notify();
  }

  /// UTF-8 字节数。日志以字符串保存，按编码后的长度计入 512MB 上限。
  static int _utf8Length(String text) {
    var bytes = 0;
    final units = text.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      if (unit <= 0x7F) {
        bytes += 1;
      } else if (unit <= 0x7FF) {
        bytes += 2;
      } else if (unit >= 0xD800 && unit <= 0xDBFF) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  void _drop(Set<WebSocket> set, WebSocket ws) {
    if (set.remove(ws)) _notify();
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  Future<void> _reply(HttpRequest request, int status, String message) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.text
      ..write(message);
    await request.response.close();
  }

  Future<void> _replyJson(
    HttpRequest request,
    int status,
    Object body, {
    String? contentType,
  }) async {
    final text = body is String ? body : jsonEncode(body);
    request.response
      ..statusCode = status
      ..headers.contentType = contentType != null
          ? ContentType.parse(contentType)
          : ContentType.json
      ..headers.set('Cache-Control', 'no-store')
      ..write(text);
    await request.response.close();
  }

  /// 供界面展示 / 一键复制的本机 AI 接口说明（含参数与响应示例）。
  Map<String, dynamic> apiCatalog() {
    final port = viewerPort;
    final base = port == null
        ? 'http://127.0.0.1:<viewerPort>'
        : 'http://127.0.0.1:$port';
    const logsQuery = {
      'source':
          '可选。live（默认，实时回放缓存）| viewer/current（工作台当前来源，含导入/镜像）| view（当前筛选结果）',
      'q': '可选。关键字，空格分隔表示同时包含；匹配 message/data/module/source/type/prefix',
      'level': '可选。日志级别：error | warning | info',
      'type':
          '可选。日志类型：app | http | socket | analytics | route | nfc | discover 等',
      'session': '可选。会话 id，精确匹配',
      'from': '可选。起始时间：ISO-8601（如 2026-12-01T10:00:00）或毫秒/秒时间戳',
      'to': '可选。结束时间：格式同 from',
      'limit': '可选。最多返回条数，默认 200，最大 5000',
      'offset': '可选。跳过前 N 条，默认 0，用于翻页',
    };
    const entryFields = {
      'id': '日志条目 id（同 session 内唯一；HTTP 可能同 id 更新）',
      'time': '日志时间字符串',
      'type': '类型，如 app / http / socket / analytics',
      'level': '级别：error / warning / info',
      'module': '模块名',
      'message': '主消息文本',
      'source': '来源',
      'prefix': '代码来源 / 前缀',
      'data': '附加数据（常为 JSON 字符串）',
      'session': '所属会话 id（API 展开时附加）',
      'http': 'HTTP 相关字段对象（仅 http 类型常见）',
      'tags': '标签对象',
      'sections': '额外分段内容',
      'truncated': '内容是否曾被截断',
    };
    return {
      'base': base,
      'note': '仅本机回环地址可访问，供本地 AI / 脚本读取实时日志缓存。',
      'endpoints': [
        {
          'method': 'GET',
          'path': '/api',
          'summary': '接口目录（本说明，含参数与响应示例）',
          'example': '$base/api',
          'responseExample': {
            'base': base,
            'note': '仅本机回环地址可访问…',
            'endpoints': '…',
          },
        },
        {
          'method': 'GET',
          'path': '/api/status',
          'summary': '监听状态、连接数、缓存条数与体积、设备列表',
          'example': '$base/api/status',
          'responseFields': {
            'listening': '是否正在监听手机推送',
            'listenPort': '手机连接端口；未听过则为 null',
            'viewerPort': '本机分析器 / API 端口',
            'phoneCount': '当前在线手机数',
            'viewerCount': '当前分析器 WebSocket 连接数',
            'frameCount': '回放缓存中的帧数',
            'entryCount': '累计收到的日志条目数',
            'bufferBytes': '当前缓存占用字节',
            'maxBufferBytes': '缓存上限字节（默认 512MB）',
            'rejectedCount': '被丢弃的无效帧数',
            'devices': '本轮设备列表（含在线/断联）',
            'devices[].connectionId': '本次连接 id，发命令用',
            'devices[].deviceId': '设备上报 id（展示用）',
            'devices[].name': '展示名；与 ip 一起作为跨重连去重键',
            'devices[].ip': '设备 IP；与 name 一起作为跨重连去重键',
            'devices[].session': '会话 id',
            'devices[].online': '是否在线',
            'devices[].disconnectedAt': '断联时间；在线为 null',
          },
          'responseExample': {
            'listening': true,
            'listenPort': 8787,
            'viewerPort': port ?? 54321,
            'phoneCount': 1,
            'viewerCount': 1,
            'frameCount': 12,
            'entryCount': 128,
            'bufferBytes': 65432,
            'maxBufferBytes': 536870912,
            'rejectedCount': 0,
            'devices': [
              {
                'connectionId': 'c1',
                'deviceId': 'device-1',
                'name': 'Pixel',
                'ip': '192.168.1.20',
                'session': 'android-…',
                'online': true,
                'disconnectedAt': null,
              },
            ],
          },
        },
        {
          'method': 'GET',
          'path': '/api/logs',
          'summary': '查询日志，返回 JSON（同一 session:id 保留最后一次）',
          'example':
              '$base/api/logs?source=viewer&limit=50 或 $base/api/logs?level=error&limit=50',
          'query': logsQuery,
          'responseFields': {
            'total': '筛选后的总条数（未受 limit 截断前）',
            'offset': '本次请求的 offset',
            'limit': '本次请求的 limit',
            'count': '本次实际返回条数',
            'entries': '日志对象数组',
            'entries[]': entryFields,
          },
          'responseExample': {
            'total': 1,
            'offset': 0,
            'limit': 50,
            'count': 1,
            'entries': [
              {
                'id': 2,
                'time': '2026-12-01T10:00:01.000',
                'type': 'http',
                'level': 'error',
                'module': 'net',
                'message': 'GET /api/user',
                'source': 'lib/net.dart',
                'prefix': '',
                'data': '{"code":500}',
                'session': 'api-s',
              },
            ],
          },
        },
        {
          'method': 'GET',
          'path': '/api/logs.jsonl',
          'summary': '同上筛选条件，返回 JSON Lines（每行一条日志对象）',
          'example': '$base/api/logs.jsonl?type=http&limit=100',
          'query': logsQuery,
          'responseFields': {'(每行)': entryFields},
          'responseExample':
              '{"id":2,"time":"2026-12-01T10:00:01.000","type":"http","level":"error","message":"GET /api/user","session":"api-s"}\n',
        },
      ],
    };
  }

  Future<void> _serveApiHelp(HttpRequest request) async {
    if (!_isTrustedLocalRequest(request)) {
      return _reply(request, HttpStatus.forbidden, 'API 只允许本机可信来源访问');
    }
    if (request.method != 'GET') {
      return _reply(request, HttpStatus.methodNotAllowed, '只支持 GET');
    }
    await _replyJson(request, HttpStatus.ok, apiCatalog());
  }

  Future<void> _serveApiStatus(HttpRequest request) async {
    if (!_isTrustedLocalRequest(request)) {
      return _reply(request, HttpStatus.forbidden, 'API 只允许本机可信来源访问');
    }
    if (request.method != 'GET') {
      return _reply(request, HttpStatus.methodNotAllowed, '只支持 GET');
    }
    await _replyJson(request, HttpStatus.ok, {
      'listening': isRunning,
      'listenPort': lastPort,
      'viewerPort': viewerPort,
      'phoneCount': phoneCount,
      'viewerCount': viewerCount,
      'frameCount': frameCount,
      'entryCount': entryCount,
      'bufferBytes': bufferBytes,
      'maxBufferBytes': maxBufferBytes,
      'rejectedCount': rejectedCount,
      'devices': [
        for (final d in allDevices)
          {
            'connectionId': d.connectionId,
            'deviceId': d.deviceId,
            'name': d.displayName,
            'ip': d.ip,
            'session': d.session,
            'online': d.online,
            'disconnectedAt': d.disconnectedAt?.toIso8601String(),
          },
      ],
    });
  }

  Future<void> _serveApiLogs(
    HttpRequest request, {
    required bool asJsonl,
  }) async {
    if (!_isTrustedLocalRequest(request)) {
      return _reply(request, HttpStatus.forbidden, 'API 只允许本机可信来源访问');
    }
    if (request.method != 'GET') {
      return _reply(request, HttpStatus.methodNotAllowed, '只支持 GET');
    }
    final q = request.uri.queryParameters;
    final limit = _clampInt(q['limit'], fallback: 200, min: 1, max: 5000);
    final offset = _clampInt(q['offset'], fallback: 0, min: 0, max: 1000000);
    final source = (q['source'] ?? 'live').trim().toLowerCase();
    // source=viewer|view：读工作台当前来源 / 当前筛选（含导入与镜像）。
    if (source == 'viewer' || source == 'view' || source == 'current') {
      final mode = source == 'view' ? 'view' : 'viewer';
      final raw = await (onApiViewerLogs?.call(mode) ?? Future<String?>.value());
      if (raw == null) {
        return _reply(
          request,
          HttpStatus.serviceUnavailable,
          '工作台日志尚未就绪',
        );
      }
      final entries = <Map<String, dynamic>>[];
      for (final line in raw.split('\n')) {
        if (line.trim().isEmpty) continue;
        try {
          final decoded = jsonDecode(line);
          if (decoded is Map) {
            entries.add({
              for (final e in decoded.entries) e.key.toString(): e.value,
            });
          }
        } catch (_) {}
      }
      final page = entries.skip(offset).take(limit).toList(growable: false);
      if (asJsonl) {
        final buf = StringBuffer();
        for (final row in page) {
          buf.writeln(jsonEncode(row));
        }
        await _replyJson(
          request,
          HttpStatus.ok,
          buf.toString(),
          contentType: 'application/x-ndjson; charset=utf-8',
        );
        return;
      }
      await _replyJson(request, HttpStatus.ok, {
        'total': entries.length,
        'offset': offset,
        'limit': limit,
        'count': page.length,
        'source': mode,
        'entries': page,
      });
      return;
    }
    final filtered = _queryApiEntries(
      keyword: q['q'],
      level: q['level'],
      type: q['type'],
      session: q['session'],
      from: _parseApiTime(q['from']),
      to: _parseApiTime(q['to']),
    );
    final page = filtered.skip(offset).take(limit).toList(growable: false);
    if (asJsonl) {
      final buf = StringBuffer();
      for (final row in page) {
        buf.writeln(jsonEncode(row));
      }
      await _replyJson(
        request,
        HttpStatus.ok,
        buf.toString(),
        contentType: 'application/x-ndjson; charset=utf-8',
      );
      return;
    }
    await _replyJson(request, HttpStatus.ok, {
      'total': filtered.length,
      'offset': offset,
      'limit': limit,
      'count': page.length,
      'entries': page,
    });
  }

  /// 把回放缓存里的帧展开为条目列表；同一 session:id 保留最后一次（与分析器合并规则一致）。
  List<Map<String, dynamic>> _apiEntriesLatest() {
    final latest = <String, Map<String, dynamic>>{};
    final order = <String>[];
    for (final frame in _frames) {
      Object? decoded;
      try {
        decoded = jsonDecode(frame.raw);
      } catch (_) {
        continue;
      }
      if (decoded is! Map) continue;
      final session = decoded['session']?.toString() ?? '';
      final entries = decoded['entries'];
      if (entries is! List) continue;
      for (final item in entries) {
        if (item is! Map) continue;
        final id = item['id'];
        final key = '$session:$id';
        final row = <String, dynamic>{
          for (final e in item.entries) e.key.toString(): e.value,
          'session': session,
        };
        if (!latest.containsKey(key)) order.add(key);
        latest[key] = row;
      }
    }
    return [for (final key in order) latest[key]!];
  }

  List<Map<String, dynamic>> _queryApiEntries({
    String? keyword,
    String? level,
    String? type,
    String? session,
    DateTime? from,
    DateTime? to,
  }) {
    final levelFilter = level?.trim().toLowerCase();
    final typeFilter = type?.trim().toLowerCase();
    final sessionFilter = session?.trim();
    final words = (keyword ?? '')
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList(growable: false);

    bool match(Map<String, dynamic> e) {
      if (levelFilter != null &&
          levelFilter.isNotEmpty &&
          (e['level']?.toString().toLowerCase() ?? '') != levelFilter) {
        return false;
      }
      if (typeFilter != null &&
          typeFilter.isNotEmpty &&
          (e['type']?.toString().toLowerCase() ?? '') != typeFilter) {
        return false;
      }
      if (sessionFilter != null &&
          sessionFilter.isNotEmpty &&
          (e['session']?.toString() ?? '') != sessionFilter) {
        return false;
      }
      final t = _entryTime(e);
      if (from != null && (t == null || t.isBefore(from))) return false;
      if (to != null && (t == null || t.isAfter(to))) return false;
      if (words.isEmpty) return true;
      final hay = [
        e['message'],
        e['data'],
        e['module'],
        e['source'],
        e['type'],
        e['prefix'],
      ].map((v) => v?.toString().toLowerCase() ?? '').join('\n');
      return words.every((w) => hay.contains(w));
    }

    return [
      for (final e in _apiEntriesLatest())
        if (match(e)) e,
    ];
  }

  static int _clampInt(
    String? raw, {
    required int fallback,
    required int min,
    required int max,
  }) {
    final v = int.tryParse(raw ?? '');
    if (v == null) return fallback;
    if (v < min) return min;
    if (v > max) return max;
    return v;
  }

  static DateTime? _parseApiTime(String? raw) {
    if (raw == null) return null;
    final text = raw.trim();
    if (text.isEmpty) return null;
    final asInt = int.tryParse(text);
    if (asInt != null) {
      // 秒级时间戳约 10 位，毫秒约 13 位。
      final ms = asInt < 100000000000 ? asInt * 1000 : asInt;
      return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: false);
    }
    return DateTime.tryParse(text);
  }

  static DateTime? _entryTime(Map<String, dynamic> e) {
    final raw = e['time']?.toString();
    if (raw == null || raw.isEmpty) return null;
    final cleaned = raw.replaceFirstMapped(
      RegExp(r'(\.\d{3})\d+'),
      (m) => m[1]!,
    );
    return DateTime.tryParse(cleaned);
  }
}
