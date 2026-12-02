import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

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

  /// 状态变化（连接数、收到的帧数等）时通知，界面据此刷新。
  Stream<void> get changes => _changes.stream;
  bool get isRunning => _server != null;
  int get port => _server?.port ?? 0;

  /// 暂停后仍是上次监听的端口；还没成功监听过则为空。
  int? get lastPort => _lastPort;

  /// 本机分析器服务的端口；还没调用 [startViewer] 时为空。
  int? get viewerPort => _viewerServer?.port;
  int get phoneCount => _phones.length;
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
    final server =
        await HttpServer.bind(address ?? InternetAddress.anyIPv4, port);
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
    for (final ws in sockets) {
      unawaited(ws.close());
    }
    await server.close(force: true);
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
    await _changes.close();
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

  Future<void> _acceptPhone(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _reply(request, HttpStatus.badRequest, '需要 WebSocket 连接');
    }
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 20);
    _phones.add(ws);
    _notify();
    ws.listen(
      (data) {
        if (data is String) _onFrame(data);
      },
      onDone: () => _drop(_phones, ws),
      onError: (_) => _drop(_phones, ws),
      cancelOnError: true,
    );
  }

  Future<void> _acceptViewer(HttpRequest request) async {
    if (!_isLocal(request)) {
      return _reply(request, HttpStatus.forbidden, '只允许本机连接');
    }
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _reply(request, HttpStatus.badRequest, '需要 WebSocket 连接');
    }
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 20);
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

  void _onFrame(String raw) {
    final size = _utf8Length(raw);
    final entries = size > maxFrameBytes ? -1 : _entriesIn(raw);
    if (entries < 0) {
      _rejectedCount++;
      _notify();
      return;
    }
    _frameCount++;
    _entryCount += entries;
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

  /// 帧格式：`{"session": "...", "entries": [...]}`。返回帧内记录数，不合法返回 -1。
  int _entriesIn(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return -1;
      final entries = decoded['entries'];
      if (decoded['session'] is! String || entries is! List) return -1;
      return entries.length;
    } catch (_) {
      return -1;
    }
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
