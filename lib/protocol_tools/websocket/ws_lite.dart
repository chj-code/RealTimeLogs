import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// RFC 6455 操作码。
abstract final class WsOpcode {
  static const continuation = 0x0;
  static const text = 0x1;
  static const binary = 0x2;
  static const close = 0x8;
  static const ping = 0x9;
  static const pong = 0xA;

  static String label(int opcode) => switch (opcode) {
    text => 'TEXT',
    binary => 'BINARY',
    close => 'CLOSE',
    ping => 'PING',
    pong => 'PONG',
    continuation => 'CONT',
    _ => 'OP $opcode',
  };

  static bool isControl(int opcode) => opcode >= 0x8;
}

class WsFrame {
  const WsFrame(this.opcode, this.payload, {this.fin = true});

  final int opcode;
  final Uint8List payload;
  final bool fin;
}

/// 常见关闭码说明。
String wsCloseLabel(int? code) => switch (code) {
  null => '无关闭码',
  1000 => '正常关闭',
  1001 => '离开',
  1002 => '协议错误',
  1003 => '不支持的数据',
  1005 => '未提供关闭码',
  1006 => '异常断开',
  1007 => '数据格式错误',
  1008 => '违反策略',
  1009 => '消息过大',
  1010 => '缺少扩展',
  1011 => '服务器内部错误',
  1012 => '服务重启',
  1013 => '稍后重试',
  1015 => 'TLS 握手失败',
  _ => '自定义',
};

/// 帧编解码，客户端发送时需要掩码。
abstract final class WsCodec {
  static Uint8List encode(
    int opcode,
    List<int> payload, {
    required bool mask,
    bool fin = true,
    Random? random,
  }) {
    final length = payload.length;
    final out = BytesBuilder(copy: false)
      ..addByte((fin ? 0x80 : 0) | (opcode & 0x0F));
    final maskBit = mask ? 0x80 : 0;
    if (length < 126) {
      out.addByte(maskBit | length);
    } else if (length < 0x10000) {
      out
        ..addByte(maskBit | 126)
        ..add([length >> 8, length & 0xFF]);
    } else {
      final bytes = ByteData(8)..setUint64(0, length);
      out
        ..addByte(maskBit | 127)
        ..add(bytes.buffer.asUint8List());
    }
    if (!mask) {
      out.add(payload);
      return out.toBytes();
    }
    final rnd = random ?? Random.secure();
    final key = List<int>.generate(4, (_) => rnd.nextInt(256));
    out.add(key);
    final masked = Uint8List(length);
    for (var i = 0; i < length; i++) {
      masked[i] = payload[i] ^ key[i & 3];
    }
    out.add(masked);
    return out.toBytes();
  }
}

/// 增量解析收到的字节流。
class WsDecoder {
  final _buffer = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);

  List<WsFrame> add(List<int> chunk) {
    _buffer
      ..add(_pending)
      ..add(chunk);
    final data = _buffer.takeBytes();
    final frames = <WsFrame>[];
    var offset = 0;
    while (true) {
      if (data.length - offset < 2) break;
      final b0 = data[offset];
      final b1 = data[offset + 1];
      var length = b1 & 0x7F;
      var header = 2;
      if (length == 126) {
        if (data.length - offset < 4) break;
        length = (data[offset + 2] << 8) | data[offset + 3];
        header = 4;
      } else if (length == 127) {
        if (data.length - offset < 10) break;
        length = ByteData.sublistView(
          data,
          offset + 2,
          offset + 10,
        ).getUint64(0);
        header = 10;
      }
      final masked = b1 & 0x80 != 0;
      final keyStart = offset + header;
      final payloadStart = keyStart + (masked ? 4 : 0);
      if (data.length < payloadStart + length) break;
      final payload = Uint8List.fromList(
        data.sublist(payloadStart, payloadStart + length),
      );
      if (masked) {
        for (var i = 0; i < length; i++) {
          payload[i] ^= data[keyStart + (i & 3)];
        }
      }
      frames.add(WsFrame(b0 & 0x0F, payload, fin: b0 & 0x80 != 0));
      offset = payloadStart + length;
    }
    _pending = Uint8List.fromList(data.sublist(offset));
    return frames;
  }
}

/// 握手用的 SHA-1。
List<int> wsSha1(List<int> message) {
  final ml = message.length * 8;
  final bytes = [
    ...message,
    0x80,
    ...List.filled((55 - message.length % 64) % 64, 0),
    ...List.generate(8, (i) => (ml >> (56 - 8 * i)) & 0xFF),
  ];
  var h0 = 0x67452301, h1 = 0xEFCDAB89, h2 = 0x98BADCFE;
  var h3 = 0x10325476, h4 = 0xC3D2E1F0;
  int rotl(int x, int n) => ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF;
  final w = List<int>.filled(80, 0);
  for (var chunk = 0; chunk < bytes.length; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      final j = chunk + i * 4;
      w[i] =
          (bytes[j] << 24) |
          (bytes[j + 1] << 16) |
          (bytes[j + 2] << 8) |
          bytes[j + 3];
    }
    for (var i = 16; i < 80; i++) {
      w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      final (f, k) = i < 20
          ? ((b & c) | (~b & d), 0x5A827999)
          : i < 40
          ? (b ^ c ^ d, 0x6ED9EBA1)
          : i < 60
          ? ((b & c) | (b & d) | (c & d), 0x8F1BBCDC)
          : (b ^ c ^ d, 0xCA62C1D6);
      final temp = (rotl(a, 5) + (f & 0xFFFFFFFF) + e + k + w[i]) & 0xFFFFFFFF;
      e = d;
      d = c;
      c = rotl(b, 30);
      b = a;
      a = temp;
    }
    h0 = (h0 + a) & 0xFFFFFFFF;
    h1 = (h1 + b) & 0xFFFFFFFF;
    h2 = (h2 + c) & 0xFFFFFFFF;
    h3 = (h3 + d) & 0xFFFFFFFF;
    h4 = (h4 + e) & 0xFFFFFFFF;
  }
  return [
    for (final h in [h0, h1, h2, h3, h4]) ...[
      (h >> 24) & 0xFF,
      (h >> 16) & 0xFF,
      (h >> 8) & 0xFF,
      h & 0xFF,
    ],
  ];
}

String wsAcceptKey(String key) => base64.encode(
  wsSha1(ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11')),
);

/// 连接上发生的事件。
sealed class WsEvent {
  WsEvent() : time = DateTime.now();
  final DateTime time;
}

class WsMessageEvent extends WsEvent {
  WsMessageEvent(this.opcode, this.payload, {required this.incoming});
  final int opcode;
  final Uint8List payload;
  final bool incoming;
}

class WsControlEvent extends WsEvent {
  WsControlEvent(
    this.opcode,
    this.payload, {
    required this.incoming,
    this.rttMs,
  });
  final int opcode;
  final Uint8List payload;
  final bool incoming;

  /// 收到的 PONG 与此前 PING 匹配时的往返时间。
  final double? rttMs;
}

class WsCloseEvent extends WsEvent {
  WsCloseEvent(this.code, this.reason, {required this.incoming});
  final int? code;
  final String reason;
  final bool incoming;
}

class WsDoneEvent extends WsEvent {
  WsDoneEvent(this.error);
  final String? error;
}

/// 已完成握手的一条 WebSocket 连接，客户端与服务端共用。
class WsConnection {
  /// [subscription] 是握手阶段对 socket 的订阅，由连接接管后续数据。
  WsConnection(
    this._socket,
    StreamSubscription<List<int>> subscription, {
    required this.isClient,
    required this.peer,
    List<int> leftover = const [],
    this.autoPong = true,
  }) : _sub = subscription {
    _sub
      ..onData(_onData)
      ..onError((Object e) => _finish('$e'))
      ..onDone(() => _finish(null));
    _socket.done.catchError((_) {});
    if (leftover.isNotEmpty) scheduleMicrotask(() => _onData(leftover));
  }

  final Socket _socket;
  final bool isClient;
  final String peer;
  bool autoPong;

  final _events = StreamController<WsEvent>.broadcast();
  Stream<WsEvent> get events => _events.stream;

  final StreamSubscription<List<int>> _sub;
  final _decoder = WsDecoder();
  final _pings = <String, int>{};
  int? _fragmentOpcode;
  final _fragments = BytesBuilder(copy: false);
  bool _closeSent = false;
  bool _done = false;
  Timer? _autoPing;
  int _pingSeq = 0;

  bool get isOpen => !_done;

  final _doneCompleter = Completer<String?>();

  /// 连接结束时完成，值为错误信息（正常关闭为 null）。
  Future<String?> get done => _doneCompleter.future;

  void _emit(WsEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  void _write(int opcode, List<int> payload) {
    if (_done) throw StateError('连接已关闭');
    _socket.add(WsCodec.encode(opcode, payload, mask: isClient));
  }

  void _onData(List<int> chunk) {
    final List<WsFrame> frames;
    try {
      frames = _decoder.add(chunk);
    } catch (e) {
      _finish('帧解析失败：$e');
      return;
    }
    for (final f in frames) {
      switch (f.opcode) {
        case WsOpcode.ping:
          _emit(WsControlEvent(WsOpcode.ping, f.payload, incoming: true));
          if (autoPong && !_closeSent) {
            _write(WsOpcode.pong, f.payload);
            _emit(WsControlEvent(WsOpcode.pong, f.payload, incoming: false));
          }
        case WsOpcode.pong:
          final sent = _pings.remove(latin1.decode(f.payload));
          _emit(
            WsControlEvent(
              WsOpcode.pong,
              f.payload,
              incoming: true,
              rttMs: sent == null
                  ? null
                  : (DateTime.now().microsecondsSinceEpoch - sent) / 1000,
            ),
          );
        case WsOpcode.close:
          final code = f.payload.length >= 2
              ? (f.payload[0] << 8) | f.payload[1]
              : null;
          final reason = f.payload.length > 2
              ? utf8.decode(f.payload.sublist(2), allowMalformed: true)
              : '';
          _emit(WsCloseEvent(code, reason, incoming: true));
          if (!_closeSent) {
            _closeSent = true;
            try {
              _write(
                WsOpcode.close,
                f.payload.length >= 2 ? f.payload.sublist(0, 2) : const [],
              );
            } catch (_) {}
          }
          _socket.destroy();
          _finish(null);
          return;
        case WsOpcode.text || WsOpcode.binary:
          if (f.fin) {
            _emit(WsMessageEvent(f.opcode, f.payload, incoming: true));
          } else {
            _fragmentOpcode = f.opcode;
            _fragments.add(f.payload);
          }
        case WsOpcode.continuation:
          _fragments.add(f.payload);
          if (f.fin && _fragmentOpcode != null) {
            _emit(
              WsMessageEvent(
                _fragmentOpcode!,
                _fragments.takeBytes(),
                incoming: true,
              ),
            );
            _fragmentOpcode = null;
          }
        default:
          _emit(WsControlEvent(f.opcode, f.payload, incoming: true));
      }
    }
  }

  void sendText(String text) {
    final bytes = utf8.encode(text);
    _write(WsOpcode.text, bytes);
    _emit(WsMessageEvent(WsOpcode.text, bytes, incoming: false));
  }

  void sendBinary(List<int> bytes) {
    _write(WsOpcode.binary, bytes);
    _emit(
      WsMessageEvent(
        WsOpcode.binary,
        Uint8List.fromList(bytes),
        incoming: false,
      ),
    );
  }

  /// 控制帧载荷最多 125 字节；留空时自动生成序号便于匹配 PONG。
  void ping([List<int>? payload]) {
    final body = payload == null || payload.isEmpty
        ? utf8.encode('ping-${++_pingSeq}')
        : payload;
    if (body.length > 125) throw const FormatException('PING 载荷不能超过 125 字节');
    _pings[latin1.decode(body)] = DateTime.now().microsecondsSinceEpoch;
    if (_pings.length > 50) _pings.remove(_pings.keys.first);
    _write(WsOpcode.ping, body);
    _emit(
      WsControlEvent(WsOpcode.ping, Uint8List.fromList(body), incoming: false),
    );
  }

  void pong([List<int> payload = const []]) {
    if (payload.length > 125) throw const FormatException('PONG 载荷不能超过 125 字节');
    _write(WsOpcode.pong, payload);
    _emit(
      WsControlEvent(
        WsOpcode.pong,
        Uint8List.fromList(payload),
        incoming: false,
      ),
    );
  }

  void setAutoPing(Duration? interval) {
    _autoPing?.cancel();
    _autoPing = interval == null || interval == Duration.zero
        ? null
        : Timer.periodic(interval, (_) {
            if (_done) return;
            try {
              ping();
            } catch (_) {}
          });
  }

  /// 发送关闭帧，对方未回应时 3 秒后强制断开。
  Future<void> close([int? code = 1000, String reason = '']) async {
    if (_done) return;
    if (!_closeSent) {
      _closeSent = true;
      final reasonBytes = utf8.encode(reason);
      final payload = code == null
          ? <int>[]
          : [code >> 8, code & 0xFF, ...reasonBytes.take(123)];
      try {
        _write(WsOpcode.close, payload);
        _emit(WsCloseEvent(code, reason, incoming: false));
      } catch (_) {}
    }
    await done.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        _finish(null);
        return null;
      },
    );
  }

  void destroy() {
    _socket.destroy();
    _finish(null);
  }

  void _finish(String? error) {
    if (_done) return;
    _done = true;
    _autoPing?.cancel();
    _sub.cancel();
    _socket.destroy();
    _emit(WsDoneEvent(error));
    _events.close();
    _doneCompleter.complete(error);
  }
}

/// 握手请求与响应，用于界面展示。
class WsHandshake {
  WsHandshake(this.request, this.status, this.reason, this.headers);

  final String request;
  final int status;
  final String reason;
  final Map<String, String> headers;

  String? get protocol => headers['sec-websocket-protocol'];
  String? get extensions => headers['sec-websocket-extensions'];
}

class WsHandshakeException implements Exception {
  WsHandshakeException(this.message, [this.handshake]);
  final String message;
  final WsHandshake? handshake;
  @override
  String toString() => message;
}

/// 自己完成 HTTP Upgrade 握手，可携带任意请求头，可观察 PING / PONG。
abstract final class WsClient {
  static Future<(WsConnection, WsHandshake)> connect(
    Uri uri, {
    Map<String, String> headers = const {},
    List<String> protocols = const [],
    Duration timeout = const Duration(seconds: 10),
    bool allowBadCertificate = false,
    bool autoPong = true,
  }) async {
    if (uri.scheme != 'ws' && uri.scheme != 'wss') {
      throw const FormatException('地址需以 ws:// 或 wss:// 开头');
    }
    final secure = uri.scheme == 'wss';
    final port = uri.hasPort ? uri.port : (secure ? 443 : 80);
    final Socket socket = secure
        ? await SecureSocket.connect(
            uri.host,
            port,
            timeout: timeout,
            onBadCertificate: (_) => allowBadCertificate,
          )
        : await Socket.connect(uri.host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);

    final rnd = Random.secure();
    final key = base64.encode(List.generate(16, (_) => rnd.nextInt(256)));
    final defaultPort = (secure && port == 443) || (!secure && port == 80);
    final lower = {for (final k in headers.keys) k.toLowerCase()};
    final lines = <String>[
      'GET ${uri.path.isEmpty ? '/' : uri.path}${uri.hasQuery ? '?${uri.query}' : ''} HTTP/1.1',
      if (!lower.contains('host'))
        'Host: ${uri.host}${defaultPort ? '' : ':$port'}',
      'Upgrade: websocket',
      'Connection: Upgrade',
      'Sec-WebSocket-Key: $key',
      'Sec-WebSocket-Version: 13',
      if (protocols.isNotEmpty && !lower.contains('sec-websocket-protocol'))
        'Sec-WebSocket-Protocol: ${protocols.join(', ')}',
      if (!lower.contains('user-agent')) 'User-Agent: FlutterAppConsole',
      for (final e in headers.entries) '${e.key}: ${e.value}',
    ];
    final request = '${lines.join('\r\n')}\r\n\r\n';
    socket.add(utf8.encode(request));

    final completer = Completer<(int, List<int>)>();
    final buffer = <int>[];
    late StreamSubscription<List<int>> sub;
    sub = socket.listen(
      (chunk) {
        buffer.addAll(chunk);
        final end = _headerEnd(buffer);
        if (end >= 0 && !completer.isCompleted) {
          completer.complete((end, buffer));
        }
        if (buffer.length > 65536 && !completer.isCompleted) {
          completer.completeError(const FormatException('握手响应过大'));
        }
      },
      onError: (Object e) {
        if (!completer.isCompleted) completer.completeError(e);
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.completeError(
            WsHandshakeException(
              buffer.isEmpty ? '服务器关闭了连接' : '握手响应不完整：${latin1.decode(buffer)}',
            ),
          );
        }
      },
    );
    final int end;
    try {
      (end, _) = await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException('握手超时'),
      );
    } catch (_) {
      await sub.cancel();
      socket.destroy();
      rethrow;
    }
    sub.pause();

    final head = latin1.decode(buffer.sublist(0, end)).split('\r\n');
    final statusParts = head.first.split(' ');
    final status = statusParts.length > 1
        ? int.tryParse(statusParts[1]) ?? 0
        : 0;
    final reason = statusParts.length > 2
        ? statusParts.sublist(2).join(' ')
        : '';
    final responseHeaders = <String, String>{};
    for (final line in head.skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final k = line.substring(0, colon).trim().toLowerCase();
      final v = line.substring(colon + 1).trim();
      responseHeaders[k] = responseHeaders.containsKey(k)
          ? '${responseHeaders[k]}, $v'
          : v;
    }
    final handshake = WsHandshake(request, status, reason, responseHeaders);
    String? problem;
    if (status != 101) {
      final body = latin1
          .decode(buffer.sublist(end + 4).take(300).toList())
          .trim();
      problem = 'HTTP $status $reason${body.isEmpty ? '' : '：$body'}';
    } else if (responseHeaders['upgrade']?.toLowerCase() != 'websocket') {
      problem = '响应缺少 Upgrade: websocket';
    } else if (responseHeaders['sec-websocket-accept'] != wsAcceptKey(key)) {
      problem = 'Sec-WebSocket-Accept 校验失败';
    }
    if (problem != null) {
      await sub.cancel();
      socket.destroy();
      throw WsHandshakeException('握手失败：$problem', handshake);
    }
    final connection = WsConnection(
      socket,
      sub..resume(),
      isClient: true,
      peer: '${uri.host}:$port',
      leftover: buffer.sublist(end + 4),
      autoPong: autoPong,
    );
    return (connection, handshake);
  }

  static int _headerEnd(List<int> b) {
    for (var i = 3; i < b.length; i++) {
      if (b[i - 3] == 13 && b[i - 2] == 10 && b[i - 1] == 13 && b[i] == 10) {
        return i - 3;
      }
    }
    return -1;
  }
}

/// 本地 WebSocket 服务端，接受任意路径，可选回显。
class WsServer {
  WsServer._(this._server, this.protocols);

  final ServerSocket _server;
  final List<String> protocols;
  int get port => _server.port;

  final _clients = StreamController<(WsConnection, WsHandshake)>.broadcast();
  Stream<(WsConnection, WsHandshake)> get clients => _clients.stream;

  static Future<WsServer> bind(
    int port, {
    List<String> protocols = const [],
  }) async {
    final server = WsServer._(
      await ServerSocket.bind(InternetAddress.anyIPv4, port),
      protocols,
    );
    server._server.listen(server._accept, onError: (_) {});
    return server;
  }

  void _accept(Socket socket) {
    final buffer = <int>[];
    late StreamSubscription<List<int>> sub;
    final peer = '${socket.remoteAddress.address}:${socket.remotePort}';
    final timer = Timer(const Duration(seconds: 10), socket.destroy);
    sub = socket.listen(
      (chunk) async {
        buffer.addAll(chunk);
        final end = WsClient._headerEnd(buffer);
        if (end < 0) {
          if (buffer.length > 65536) socket.destroy();
          return;
        }
        timer.cancel();
        final text = latin1.decode(buffer.sublist(0, end));
        final lines = text.split('\r\n');
        final headers = <String, String>{};
        for (final line in lines.skip(1)) {
          final colon = line.indexOf(':');
          if (colon > 0) {
            headers[line.substring(0, colon).trim().toLowerCase()] = line
                .substring(colon + 1)
                .trim();
          }
        }
        final key = headers['sec-websocket-key'];
        if (key == null || headers['upgrade']?.toLowerCase() != 'websocket') {
          socket.add(
            utf8.encode(
              'HTTP/1.1 426 Upgrade Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
            ),
          );
          await sub.cancel();
          await socket.flush();
          socket.destroy();
          return;
        }
        final offered = (headers['sec-websocket-protocol'] ?? '')
            .split(',')
            .map((p) => p.trim())
            .where((p) => p.isNotEmpty);
        final chosen = offered.where(protocols.contains).firstOrNull;
        final response = [
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          'Sec-WebSocket-Accept: ${wsAcceptKey(key)}',
          if (chosen != null) 'Sec-WebSocket-Protocol: $chosen',
        ].join('\r\n');
        socket.add(utf8.encode('$response\r\n\r\n'));
        final connection = WsConnection(
          socket,
          sub,
          isClient: false,
          peer: peer,
          leftover: buffer.sublist(end + 4),
        );
        if (!_clients.isClosed) {
          _clients.add((connection, WsHandshake(text, 101, '', headers)));
        }
      },
      onError: (_) => socket.destroy(),
      cancelOnError: true,
    );
  }

  Future<void> close() async {
    await _server.close();
    await _clients.close();
  }
}
