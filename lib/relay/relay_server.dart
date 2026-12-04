import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 已连接的手机设备信息（用于桌面端实时在线列表展示与交互命令路由）。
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
    this.env = '',
    this.debugControlSupported = false,
    this.debugState = const {},
  });

  /// 本次 WebSocket 连接的唯一标识，用于向该连接发命令。
  final String connectionId;
  final String deviceId;
  final String name;
  final String platform;
  final String model;
  final String appVersion;
  final String ip;
  final String session;
  final DateTime connectedAt;
  final String env;
  final bool debugControlSupported;
  final Map<String, Object?> debugState;

  String get displayName =>
      name.isNotEmpty ? name : (session.isNotEmpty ? session : ip);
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
  String session = '';
  String env = '';
  bool debugControlSupported = false;
  Map<String, Object?> debugState = const {};

  ConnectedDevice toSnapshot() => ConnectedDevice(
    connectionId: connectionId,
    deviceId: deviceId,
    name: name,
    platform: platform,
    model: model,
    appVersion: appVersion,
    ip: ip,
    session: session,
    connectedAt: connectedAt,
    env: env,
    debugControlSupported: debugControlSupported,
    debugState: Map<String, Object?>.unmodifiable(debugState),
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
  });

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
  final Set<WebSocket> _peers = {};
  final Map<String, _InboundMirrorSession> _inboundMirrors = {};
  final Set<String> _acceptedMirrorIds = {};
  final Map<String, _PendingRequest<dynamic>> _pendingRequests = {};
  int _nextConnId = 0;
  int _nextReqId = 0;
  final Set<WebSocket> _viewers = {};
  final ListQueue<({int seq, String raw})> _frames = ListQueue();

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

  /// 当前活跃的入站实时镜像会话列表。
  List<ActiveInboundMirror> get inboundMirrors => [
    for (final m in _inboundMirrors.values) m.toSnapshot(),
  ];

  /// 收到他人共享本地日志请求时的确认回调（返回 true 接受，false 拒绝）。
  Future<bool> Function(IncomingShareOffer offer)? onShareOffer;

  /// 本地日志共享传输完成回调。
  void Function(IncomingShareOffer offer, Uint8List bytes)? onShareFileReceived;

  /// 收到他人实时镜像请求时的确认回调（返回 true 接受，false 拒绝）。
  Future<bool> Function(IncomingMirrorOffer offer)? onMirrorOffer;

  /// 实时镜像建立回调（用于打开独立 Tab）。
  void Function(ActiveInboundMirror mirror)? onMirrorStarted;

  /// 收到实时镜像日志条目回调。
  void Function(String mirrorId, String session, List<dynamic> entries)?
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
  List<ConnectedDevice> get devices => [
    for (final s in _phoneSessions.values) s.toSnapshot(),
  ];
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
  Future<void> stop() async {
    final server = _server;
    if (server == null) return;
    _server = null;
    final sockets = [..._phones];
    _phones.clear();
    _phoneSessions.clear();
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
    await server.close(force: true);
    _notify();
  }

  /// 接收方主动断开某条入站实时镜像：先发 mirror_stop 通知对端直接断开。
  Future<void> stopInboundMirror(String mirrorId) async {
    final session = _inboundMirrors.remove(mirrorId);
    _acceptedMirrorIds.remove(mirrorId);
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
    Duration timeout = const Duration(seconds: 10),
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
    Duration timeout = const Duration(seconds: 10),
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
  static Future<List<String>> lanAddresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    return [
      for (final interface in interfaces)
        for (final address in interface.addresses) address.address,
    ];
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      switch (request.uri.path) {
        case '/ingest':
          await _acceptPhone(request);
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

  /// 本机分析器服务只提供页面和 `/view`，其它路径一律 404。
  Future<void> _handleViewer(HttpRequest request) async {
    try {
      switch (request.uri.path) {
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

  bool _isLocal(HttpRequest request) =>
      request.connectionInfo?.remoteAddress.isLoopback ?? false;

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

    ws.listen(
      (data) async {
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
            final declaredBytes = int.tryParse('${decoded['bytes']}') ?? 0;
            if (declaredBytes < 0 || declaredBytes > maxShareBytes) {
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
              fileName: decoded['fileName']?.toString() ?? 'shared.jsonl',
              bytes: declaredBytes,
            );
            var accepted = false;
            try {
              accepted =
                  await (onShareOffer?.call(offer) ?? Future.value(false));
            } catch (_) {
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
            activeShare = offer;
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
            if (offer.bytes > 0 && bytes.length != offer.bytes) {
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
            onShareFileReceived?.call(offer, bytes);
            try {
              ws.add(jsonEncode({'v': 1, 'type': 'share_ack', 'ok': true}));
            } catch (_) {}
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
                  'mirrorId': mirrorId,
                }),
              );
            } catch (_) {}
            onMirrorStarted?.call(session.toSnapshot());
            _notify();
          case 'mirror_entries':
            final mid = activeMirrorId;
            if (mid == null) return;
            final sessionName = decoded['session']?.toString() ?? '';
            final entries = decoded['entries'];
            if (sessionName.isEmpty || entries is! List) return;
            onMirrorEntries?.call(mid, sessionName, entries);
          case 'mirror_stop':
            final mid = activeMirrorId;
            if (mid != null && identical(_inboundMirrors[mid]?.socket, ws)) {
              _acceptedMirrorIds.remove(mid);
              _inboundMirrors.remove(mid);
              activeMirrorId = null;
              onMirrorClosed?.call(mid, 'peer_closed');
              _notify();
            }
            unawaited(ws.close().catchError((_) {}));
        }
      },
      onDone: () => cleanup(),
      onError: (_) => cleanup(),
      cancelOnError: true,
    );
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

  void _dropPhone(WebSocket ws) {
    final removed = _phones.remove(ws);
    final session = _phoneSessions.remove(ws);
    if (session != null) {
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
    }
    _onLogFrame(raw, size, decoded);
  }

  void _handleControlFrame(
    _PhoneSession session,
    String type,
    Map<dynamic, dynamic> msg,
  ) {
    final req = msg['req']?.toString() ?? '';
    switch (type) {
      case 'hello':
        final dev = msg['device'];
        if (dev is Map) {
          session.deviceId = dev['id']?.toString() ?? '';
          session.name = dev['name']?.toString() ?? '';
          session.platform = dev['platform']?.toString() ?? '';
          session.model = dev['model']?.toString() ?? '';
          session.appVersion = dev['appVersion']?.toString() ?? '';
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
        try {
          pending.chunks.add(base64Decode(data));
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
    if (!_isLocal(request)) {
      return _reply(request, HttpStatus.forbidden, '只允许本机连接');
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

  void _onLogFrame(String raw, int size, Map<dynamic, dynamic> decoded) {
    final entries = decoded['entries'];
    if (decoded['session'] is! String || entries is! List) {
      _rejectedCount++;
      _notify();
      return;
    }
    _frameCount++;
    _entryCount += entries.length;
    final seq = ++_seq;
    _frames.addLast((seq: seq, raw: raw));
    _bufferBytes += size;
    while (_frames.isNotEmpty && _bufferBytes > maxBufferBytes) {
      _bufferBytes -= _utf8Length(_frames.removeFirst().raw);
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
}
