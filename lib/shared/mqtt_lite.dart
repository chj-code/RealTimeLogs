import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum MqttTransport {
  tcp('mqtt://', 1883),
  tls('mqtts://', 8883),
  ws('ws://', 8083),
  wss('wss://', 8084);

  const MqttTransport(this.scheme, this.defaultPort);

  final String scheme;
  final int defaultPort;

  bool get secure => this == tls || this == wss;
  bool get web => this == ws || this == wss;
}

class MqttWill {
  const MqttWill(this.topic, this.payload, {this.qos = 0, this.retain = false});

  final String topic;
  final List<int> payload;
  final int qos;
  final bool retain;
}

class MqttMessage {
  const MqttMessage(
    this.topic,
    this.payload, {
    this.qos = 0,
    this.retained = false,
  });

  final String topic;
  final Uint8List payload;
  final int qos;
  final bool retained;
}

/// 同一代理恢复持久会话时，保留已交付但还未收到 PUBREL 的编号。
class MqttReceiveSession {
  final _delivered = <int>{};
  (String, String, String?)? _identity;

  void _start(String url, String id, String? username, bool resumed) {
    final identity = (url, id, username);
    if (!resumed || _identity != identity) _delivered.clear();
    _identity = identity;
  }
}

/// 调试用的 MQTT 3.1.1 客户端：QoS 0/1/2、异常断线通知、心跳，支持 TCP、TLS 与 WebSocket。
class MqttLiteClient {
  MqttLiteClient({
    required this.host,
    required this.port,
    required this.clientId,
    this.username,
    this.password,
    this.transport = MqttTransport.tcp,
    this.path = '/mqtt',
    this.keepAlive = 60,
    this.cleanSession = true,
    this.will,
    this.allowBadCertificate = false,
    this.timeout = const Duration(seconds: 8),
    this.onMetric,
    MqttReceiveSession? receiveSession,
  }) : _session = receiveSession ?? MqttReceiveSession();

  final MqttReceiveSession _session;

  final String host;
  final int port;
  final String clientId;
  final String? username;
  final String? password;
  final MqttTransport transport;

  /// WebSocket 路径，常见为 /mqtt。
  final String path;
  final int keepAlive;
  final bool cleanSession;
  final MqttWill? will;

  /// 自签证书的设备（如拓竹打印机局域网模式）需要放行。
  final bool allowBadCertificate;
  final Duration timeout;

  Socket? _socket;
  WebSocket? _ws;
  StreamSubscription<Object?>? _input;
  Timer? _ping;
  final void Function(String, double)? onMetric;
  Stopwatch? _heartbeat;
  void _elapsed(String name, Stopwatch watch) =>
      onMetric?.call(name, watch.elapsedMicroseconds / 1000);

  Future<Socket> _openSocket() async {
    final watch = Stopwatch()..start();
    final literal = InternetAddress.tryParse(host);
    final addresses = literal == null
        ? await InternetAddress.lookup(host).timeout(timeout)
        : [literal];
    if (literal == null) _elapsed('DNS', watch);
    if (_disposed) throw StateError('客户端已释放');
    if (addresses.isEmpty) throw const SocketException('无法解析 MQTT 地址');
    watch.reset();
    // 多地址保留系统原有双栈回退，不强制使用第一条地址。
    final socket = await Socket.connect(
      addresses.length == 1 ? addresses.single : host,
      port,
      timeout: timeout,
    );
    _elapsed(addresses.length == 1 ? 'TCP' : 'TCP（含多地址回退解析）', watch);
    if (!transport.secure) return socket;
    try {
      if (_disposed) throw StateError('客户端已释放');
      watch.reset();
      final tls = await SecureSocket.secure(
        socket,
        host: host,
        onBadCertificate: (_) => allowBadCertificate,
      ).timeout(timeout);
      _elapsed('TLS', watch);
      return tls;
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  Timer? _pongDeadline;
  bool _disposed = false;
  bool _resumed = false;
  bool get resumed => _resumed;
  bool _accepted = false;
  final _buffer = BytesBuilder();
  var _packetId = 1;
  Completer<void>? _connack;
  final _pending = <int, ({int type, Completer<List<int>> reply})>{};

  final _messages = StreamController<MqttMessage>.broadcast();
  final _events = StreamController<String>.broadcast();

  Stream<MqttMessage> get messages => _messages.stream;

  /// 连接状态与回执等文字事件。
  Stream<String> get events => _events.stream;
  bool get connected => (_socket != null || _ws != null) && _accepted;

  String get url =>
      '${transport.scheme}$host:$port${transport.web ? path : ''}';

  Future<void> connect() async {
    if (_disposed) throw StateError('客户端已释放');
    _buffer.clear();
    _accepted = false;
    _resumed = false;
    if (transport.web) {
      final dial = Stopwatch()..start();
      final client = HttpClient()
        ..connectionTimeout = timeout
        ..badCertificateCallback = (_, _, _) => allowBadCertificate;
      final WebSocket ws;
      try {
        ws = await WebSocket.connect(
          '${transport.secure ? 'wss' : 'ws'}://$host:$port$path',
          protocols: const ['mqtt'],
          customClient: client,
        ).timeout(timeout);
      } finally {
        client.close(force: true);
      }
      if (_disposed) {
        unawaited(ws.close());
        throw StateError('客户端已释放');
      }
      _elapsed('WebSocket 建连', dial);
      _ws = ws;
      _input = ws.listen(
        (data) {
          if (data is List<int>) _onData(Uint8List.fromList(data));
        },
        onError: (Object e) => _closed('连接出错：$e'),
        onDone: () => _closed('连接已关闭'),
        cancelOnError: true,
      );
    } else {
      final socket = await _openSocket();
      if (_disposed) {
        socket.destroy();
        throw StateError('客户端已释放');
      }
      _socket = socket;
      _input = socket.listen(
        _onData,
        onError: (Object e) => _closed('连接出错：$e'),
        onDone: () => _closed('连接已关闭'),
        cancelOnError: true,
      );
    }
    final hello = Stopwatch()..start();
    _send(0x10, connectBody());
    _connack = Completer<void>();
    await _connack!.future.timeout(
      timeout,
      onTimeout: () =>
          throw TimeoutException('代理未在 ${timeout.inSeconds} 秒内回复 CONNACK'),
    );
    if (!connected) throw StateError('MQTT 连接已关闭');
    _elapsed('CONNACK', hello);
    if (keepAlive > 0) {
      final interval = Duration(
        milliseconds: (keepAlive * 750).clamp(750, 600000),
      );
      _ping = Timer.periodic(interval, (_) {
        if (!connected || _pongDeadline != null) return;
        try {
          _heartbeat = Stopwatch()..start();
          _send(0xC0, const []);
          _pongDeadline = Timer(
            timeout,
            () => _closed('MQTT 心跳超时，未收到 PINGRESP'),
          );
        } catch (e) {
          _closed('发送心跳失败：$e');
        }
      });
    }
  }

  List<int> connectBody() {
    final payload = BytesBuilder()..add(_string(clientId));
    var flags = cleanSession ? 0x02 : 0;
    final will = this.will;
    if (will != null) {
      flags |= 0x04 | (will.qos.clamp(0, 2) << 3) | (will.retain ? 0x20 : 0);
      payload
        ..add(_string(will.topic))
        ..add([will.payload.length >> 8, will.payload.length & 0xFF])
        ..add(will.payload);
    }
    if (username != null && username!.isNotEmpty) {
      flags |= 0x80;
      payload.add(_string(username!));
      if (password != null && password!.isNotEmpty) {
        flags |= 0x40;
        payload.add(_string(password!));
      }
    }
    return [
      ..._string('MQTT'),
      0x04,
      flags,
      keepAlive >> 8,
      keepAlive & 0xFF,
      ...payload.toBytes(),
    ];
  }

  /// 返回代理授予的 QoS，0x80 表示被拒绝。
  Future<int> subscribe(String topic, {int qos = 0}) async {
    final id = _nextId();
    final body = await _request(id, 9, 0x82, [
      id >> 8,
      id & 0xFF,
      ..._string(topic),
      qos.clamp(0, 2),
    ]);
    final granted = body.length >= 3 ? body[2] : 0x80;
    _events.add(granted == 0x80 ? '订阅被拒绝：$topic' : '已订阅 $topic（QoS $granted）');
    return granted;
  }

  Future<void> unsubscribe(String topic) async {
    final id = _nextId();
    await _request(id, 11, 0xA2, [id >> 8, id & 0xFF, ..._string(topic)]);
    _events.add('已取消订阅 $topic');
  }

  /// QoS 1 等待 PUBACK，QoS 2 完成 PUBREC / PUBREL / PUBCOMP 握手后返回。
  Future<void> publish(
    String topic,
    List<int> payload, {
    int qos = 0,
    bool retain = false,
  }) async {
    qos = qos.clamp(0, 2);
    final header = 0x30 | (qos << 1) | (retain ? 1 : 0);
    if (qos == 0) {
      _send(header, [..._string(topic), ...payload]);
      return;
    }
    final id = _nextId();
    await _request(id, qos == 1 ? 4 : 5, header, [
      ..._string(topic),
      id >> 8,
      id & 0xFF,
      ...payload,
    ]);
    if (qos == 2) {
      await _request(id, 7, 0x62, [id >> 8, id & 0xFF]);
    }
  }

  Future<void> disconnect() async {
    if (_socket == null && _ws == null) return;
    try {
      _send(0xE0, const []);
      await _socket?.flush().timeout(timeout);
    } catch (_) {}
    _closed('已断开');
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _closed('客户端已释放');
    _messages.close();
    _events.close();
  }

  Future<List<int>> _request(
    int id,
    int expectedType,
    int header,
    List<int> body,
  ) {
    if (!connected) throw StateError('MQTT 未连接');
    final completer = Completer<List<int>>();
    _send(header, body);
    _pending[id] = (type: expectedType, reply: completer);
    final clock = Stopwatch()..start();
    return completer.future
        .then((value) {
          _elapsed(switch (expectedType) {
            4 => 'PUBACK',
            5 => 'PUBREC',
            7 => 'PUBCOMP',
            9 => 'SUBACK',
            _ => 'UNSUBACK',
          }, clock);
          return value;
        })
        .timeout(
          timeout,
          onTimeout: () {
            if (_pending[id]?.reply == completer) {
              _pending.remove(id);
            }
            throw TimeoutException('代理未在 ${timeout.inSeconds} 秒内回执');
          },
        );
  }

  // 不同请求的回执必须同时匹配类型和编号。迟到或重复的回执不能完成其他请求。
  void _resolve(int type, Uint8List body) {
    final id = (body[0] << 8) | body[1];
    final pending = _pending[id];
    if (pending == null) return;
    if (pending.type == type) {
      _pending.remove(id);
      pending.reply.complete(body);
    } else if (type == 5 && pending.type == 7) {
      // QoS 2 的 PUBREC 重发时再次发送 PUBREL，仍须等待 PUBCOMP。
      _send(0x62, body);
    }
  }

  void _failPending(String reason) {
    for (final c in _pending.values) {
      c.reply.completeError(StateError(reason));
    }
    _pending.clear();
  }

  int _nextId() {
    for (var n = 0; n < 65535; n++) {
      final id = _packetId;
      _packetId = _packetId >= 0xFFFF ? 1 : _packetId + 1;
      if (!_pending.containsKey(id)) return id;
    }
    throw StateError('MQTT 待确认请求过多');
  }

  void _closed(String reason) {
    if (_socket == null && _ws == null) return;
    final socket = _socket;
    final ws = _ws;
    _socket = null;
    _ws = null;
    _ping?.cancel();
    _pongDeadline?.cancel();
    _pongDeadline = null;
    _input?.cancel();
    socket?.destroy();
    ws?.close();
    final pending = _connack;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError(reason));
    }
    _failPending(reason);
    if (!_events.isClosed) _events.add(reason);
  }

  void _send(int header, List<int> body) {
    final bytes = [header, ...encodeLength(body.length), ...body];
    if (_ws != null) {
      _ws!.add(bytes);
    } else if (_socket != null) {
      _socket!.add(bytes);
    } else {
      throw StateError('MQTT 未连接');
    }
  }

  static List<int> _string(String value) {
    final bytes = utf8.encode(value);
    return [bytes.length >> 8, bytes.length & 0xFF, ...bytes];
  }

  static List<int> encodeLength(int length) {
    final out = <int>[];
    do {
      var byte = length % 128;
      length ~/= 128;
      if (length > 0) byte |= 0x80;
      out.add(byte);
    } while (length > 0);
    return out;
  }

  /// 主题过滤器匹配，支持 + 与 # 通配符。
  static bool topicMatches(String filter, String topic) {
    final f = filter.split('/');
    final t = topic.split('/');
    for (var i = 0; i < f.length; i++) {
      if (f[i] == '#') return !(i == 0 && topic.startsWith(r'$'));
      if (i >= t.length) return false;
      if (f[i] == '+') {
        if (i == 0 && t[0].startsWith(r'$')) return false;
        continue;
      }
      if (f[i] != t[i]) return false;
    }
    return f.length == t.length;
  }

  void _onData(Uint8List chunk) {
    if (_socket == null && _ws == null) return;
    try {
      _parse(chunk);
    } on FormatException catch (error) {
      _buffer.clear();
      _closed('MQTT 报文异常：${error.message}');
    }
  }

  void _parse(Uint8List chunk) {
    _buffer.add(chunk);
    final data = _buffer.toBytes();
    var offset = 0;
    while (data.length - offset >= 2) {
      var multiplier = 1;
      var length = 0;
      var index = offset + 1;
      var complete = false;
      while (index < data.length) {
        final byte = data[index++];
        length += (byte & 0x7F) * multiplier;
        if (index - offset == 5 && byte & 0x80 != 0) {
          throw const FormatException('剩余长度超过四字节');
        }
        multiplier *= 128;
        if (byte & 0x80 == 0) {
          complete = true;
          break;
        }
      }
      if (!complete || index + length > data.length) break;
      _handle(data[offset], Uint8List.sublistView(data, index, index + length));
      offset = index + length;
    }
    _buffer.clear();
    if (offset < data.length) _buffer.add(data.sublist(offset));
  }

  void _handle(int header, Uint8List body) {
    final type = header >> 4;
    if (!_accepted && type != 2) throw const FormatException('缺少 CONNACK');
    if (type != 3 && (header & 15) != (type == 6 ? 2 : 0)) {
      throw const FormatException('固定报头标志无效');
    }
    if (const {4, 5, 6, 7, 9, 11}.contains(type)) {
      if (body.length != (type == 9 ? 3 : 2) ||
          (body[0] == 0 && body[1] == 0)) {
        throw const FormatException('回执长度或编号无效');
      }
      if (type == 9 && !const {0, 1, 2, 128}.contains(body[2])) {
        throw const FormatException('订阅回执无效');
      }
    }
    switch (type) {
      case 2:
        if (_connack!.isCompleted ||
            body.length != 2 ||
            body[0] > 1 ||
            (body[0] == 1 && (cleanSession || body[1] != 0))) {
          throw const FormatException('CONNACK 无效');
        }
        final code = body[1];
        if (code == 0) {
          _resumed = body[0] == 1;
          _session._start(url, clientId, username, _resumed);
          _accepted = true;
          _connack?.complete();
          _events.add('已连接 $url');
        } else {
          final reason = switch (code) {
            1 => '协议版本不被接受',
            2 => 'Client ID 被拒绝',
            3 => '服务不可用',
            4 => '用户名或密码错误',
            5 => '未授权',
            _ => '未知错误 $code',
          };
          _connack?.completeError(StateError('代理拒绝连接：$reason'));
        }
      case 3:
        final qos = (header >> 1) & 0x03;
        if (qos == 3 || body.length < 2 || (qos == 0 && header & 8 != 0)) {
          throw const FormatException('PUBLISH 报头无效');
        }
        final topicLength = (body[0] << 8) | body[1];
        if (topicLength == 0 ||
            2 + topicLength + (qos > 0 ? 2 : 0) > body.length) {
          throw const FormatException('主题长度或消息编号无效');
        }
        final topic = utf8.decode(body.sublist(2, 2 + topicLength));
        if (topic.contains(RegExp(r'[+#\x00]'))) {
          throw const FormatException('主题无效');
        }
        var start = 2 + topicLength;
        if (qos > 0) {
          final id = [body[start], body[start + 1]];
          final packetId = (id[0] << 8) | id[1];
          if (packetId == 0) throw const FormatException('消息编号不能为零');
          start += 2;
          _send(qos == 1 ? 0x40 : 0x50, id);
          if (qos == 2 && !_session._delivered.add(packetId)) return;
        }
        _messages.add(
          MqttMessage(
            topic,
            Uint8List.fromList(body.sublist(start)),
            qos: qos,
            retained: header & 0x01 == 1,
          ),
        );
      case 4 || 5 || 7 || 9 || 11:
        _resolve(type, body);
      case 6:
        _session._delivered.remove((body[0] << 8) | body[1]);
        _send(0x70, body);
      case 13:
        if (body.isNotEmpty) throw const FormatException('PINGRESP 长度无效');
        if (_heartbeat case final watch?) _elapsed('心跳', watch);
        _heartbeat = null;
        _pongDeadline?.cancel();
        _pongDeadline = null;
      default:
        throw const FormatException('不支持的报文类型');
    }
  }
}
