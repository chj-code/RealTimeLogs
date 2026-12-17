import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../app_support_paths.dart';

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

/// 本地日志单次共享客户端：发起确认请求，对方确认后分片发送。
class PeerShareClient {
  static const int _chunkSize = 256 * 1024;

  /// 向目标桌面端发送一份本地日志文件；对方拒绝或超时时抛出异常。
  static Future<void> shareFile({
    required PeerTarget target,
    required String fromName,
    required String deviceName,
    required String fileName,
    required Uint8List bytes,
    Duration connectTimeout = const Duration(seconds: 8),
    Duration confirmTimeout = const Duration(seconds: 60),
  }) async {
    final ws = await WebSocket.connect(target.wsUri.toString()).timeout(
      connectTimeout,
      onTimeout: () => throw TimeoutException('连接 ${target.display} 超时'),
    );
    final acceptCompleter = Completer<bool>();
    final ackCompleter = Completer<void>();
    var awaitingAck = false;
    Object? closedError;

    final sub = ws.listen(
      (data) {
        if (data is! String) return;
        final Object? decoded;
        try {
          decoded = jsonDecode(data);
        } catch (_) {
          return;
        }
        if (decoded is! Map) return;
        switch (decoded['type']) {
          case 'share_accept':
            if (!acceptCompleter.isCompleted) acceptCompleter.complete(true);
          case 'share_reject':
            if (!acceptCompleter.isCompleted) acceptCompleter.complete(false);
          case 'share_ack':
            if (!ackCompleter.isCompleted) {
              if (decoded['ok'] == false) {
                final err = StateError(
                  '对方接收或保存失败：${decoded['error'] ?? 'unknown'}',
                );
                if (awaitingAck) {
                  ackCompleter.completeError(err);
                } else {
                  closedError ??= err;
                }
              } else {
                ackCompleter.complete();
              }
            }
        }
      },
      onDone: () {
        if (!acceptCompleter.isCompleted) {
          acceptCompleter.completeError(StateError('对方已断开连接'));
        }
        final err = StateError('对方在确认接收前已断开连接');
        if (awaitingAck && !ackCompleter.isCompleted) {
          ackCompleter.completeError(err);
        } else {
          closedError ??= err;
        }
      },
      onError: (Object error) {
        if (!acceptCompleter.isCompleted) acceptCompleter.completeError(error);
        if (awaitingAck && !ackCompleter.isCompleted) {
          ackCompleter.completeError(error);
        } else {
          closedError ??= error;
        }
      },
      cancelOnError: true,
    );

    try {
      ws.add(
        jsonEncode({
          'v': 1,
          'type': 'share_file_offer',
          'from': fromName,
          'device': deviceName,
          'fileName': fileName,
          'bytes': bytes.length,
        }),
      );

      final accepted = await acceptCompleter.future.timeout(
        confirmTimeout,
        onTimeout: () => throw TimeoutException('等待对方确认超时'),
      );
      if (!accepted) {
        throw StateError('对方拒绝了日志共享');
      }

      for (var offset = 0; offset < bytes.length; offset += _chunkSize) {
        final end = offset + _chunkSize > bytes.length
            ? bytes.length
            : offset + _chunkSize;
        ws.add(
          jsonEncode({
            'v': 1,
            'type': 'file_chunk',
            'data': base64Encode(bytes.sublist(offset, end)),
          }),
        );
        await Future<void>.delayed(Duration.zero);
      }
      ws.add(jsonEncode({'v': 1, 'type': 'file_done'}));
      if (!ackCompleter.isCompleted && closedError != null) {
        throw closedError!;
      }
      awaitingAck = true;
      await ackCompleter.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => throw TimeoutException('等待对方接收回执超时'),
      );
    } finally {
      // 对端回执后常会立刻关连接；此处若同步死等 close，发送端会一直卡在「共享中…」，
      // 不关本地日志页就无法再次共享（对方也收不到第二次）。
      try {
        await sub.cancel().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      try {
        await ws.close().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    }
  }
}

enum OutboundMirrorStatus { idle, waitingConfirm, active, retrying }

/// 出站实时镜像控制器：
/// - 主动调用 [stop] 或收到对端 `mirror_stop` 时直接断开，不重连；
/// - 发生意外断线时自动重试 1 次（带相同 mirrorId 续接，对方无需重复弹窗）；
/// - 重试仍失败则彻底停止。
class PeerMirrorClient {
  PeerMirrorClient({
    this.retryDelay = const Duration(seconds: 1),
    this.confirmTimeout = const Duration(seconds: 60),
    this.onNotify,
    this.onChanged,
  });

  final Duration retryDelay;
  final Duration confirmTimeout;
  final void Function(String message)? onNotify;
  final void Function()? onChanged;

  final _replay = ListQueue<({int seq, String raw, int bytes})>();
  int _sequence = 0, _acknowledged = 0, _replayBytes = 0, _sentSequence = 0;
  static const replayLimit = 16 * 1024 * 1024;
  bool _receipts = false;

  void _record(({String session, List<dynamic> entries}) frame) {
    final seq = ++_sequence;
    final raw = jsonEncode({
      'v': 1,
      'type': 'mirror_entries',
      'mirrorId': _mirrorId,
      'seq': seq,
      'session': frame.session,
      'entries': frame.entries,
    });
    final bytes = utf8.encode(raw).length;
    _replay.addLast((seq: seq, raw: raw, bytes: bytes));
    _replayBytes += bytes;
    while (_replayBytes > replayLimit || _replay.length > 4000) {
      _replayBytes -= _replay.removeFirst().bytes;
    }
    _drain();
  }

  void _drain() {
    final socket = _socket;
    if (_status != OutboundMirrorStatus.active ||
        socket?.readyState != WebSocket.open) {
      return;
    }
    final first = _replay.isEmpty ? _sequence + 1 : _replay.first.seq;
    try {
      if (first > _acknowledged + 1) {
        socket!.add(
          jsonEncode({
            'v': 1,
            'type': 'mirror_gap',
            'from': _acknowledged + 1,
            'to': first - 1,
          }),
        );
        onNotify?.call('镜像缓存已淘汰部分日志，已通知对端存在缺失');
        _acknowledged = first - 1;
        if (_sentSequence < _acknowledged) _sentSequence = _acknowledged;
      }
      for (final frame in _replay) {
        if (frame.seq <= _sentSequence) continue;
        if (_receipts && frame.seq > _acknowledged + 32) break;
        socket!.add(frame.raw);
        _sentSequence = frame.seq;
      }
    } catch (_) {
      // Keep frames until acknowledged; closing sockets trigger the reconnect path.
    }
  }

  void _ack(int sequence) {
    if (sequence < _acknowledged || sequence > _sequence) return;
    _acknowledged = sequence;
    while (_replay.isNotEmpty && _replay.first.seq <= sequence) {
      _replayBytes -= _replay.removeFirst().bytes;
    }
    _drain();
  }

  void _endReplay() {
    unawaited(_logSub?.cancel());
    _logSub = null;
    _replay.clear();
    _replayBytes = 0;
  }

  OutboundMirrorStatus _status = OutboundMirrorStatus.idle;
  PeerTarget? _target;
  String? _mirrorId;
  String _fromName = '';
  String _deviceLabel = '';

  WebSocket? _socket;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<({String session, List<dynamic> entries})>? _logSub;
  Timer? _retryTimer;

  bool _stoppedByCommand = false;
  bool _retried = false;
  int _generation = 0;

  OutboundMirrorStatus get status => _status;
  PeerTarget? get target => _target;
  String? get mirrorId => _mirrorId;
  bool get isActive => _status != OutboundMirrorStatus.idle;

  /// 发起实时镜像：等待对方确认后开始流式转发。
  Future<void> start({
    required PeerTarget target,
    required String fromName,
    required String deviceLabel,
    required Stream<({String session, List<dynamic> entries})> source,
    Iterable<({String session, List<dynamic> entries})> history = const [],
  }) async {
    if (isActive) {
      await stop(notifyPeer: true, silent: true);
    }
    _stoppedByCommand = false;
    _retried = false;
    _target = target;
    _fromName = fromName;
    _deviceLabel = deviceLabel;
    _sequence = 0;
    _acknowledged = 0;
    _sentSequence = 0;
    _receipts = false;
    _mirrorId =
        'm_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(0xFFFF).toRadixString(16)}';

    final gen = ++_generation;
    _setStatus(OutboundMirrorStatus.waitingConfirm);
    for (final frame in history) {
      _record(frame);
    }
    _logSub = source.listen(_record);
    await _connectAndRun(gen, reconnect: false);
  }

  /// 主动停止镜像：先下发 `mirror_stop` 命令给对端再断开，不重连。
  Future<void> stop({bool notifyPeer = true, bool silent = false}) async {
    _stoppedByCommand = true;
    _endReplay();
    _generation++;
    _retryTimer?.cancel();
    _retryTimer = null;

    final ws = _socket;
    final mid = _mirrorId;
    if (notifyPeer && ws != null) {
      try {
        ws.add(
          jsonEncode({
            'v': 1,
            'type': 'mirror_stop',
            'mirrorId': mid ?? '',
            'reason': 'peer_closed',
          }),
        );
      } catch (_) {}
    }

    await _cleanupSocket();
    final prevTarget = _target;
    _target = null;
    _mirrorId = null;
    _setStatus(OutboundMirrorStatus.idle);
    if (!silent && prevTarget != null) {
      onNotify?.call('已停止实时镜像（${prevTarget.display}）');
    }
  }

  Future<void> dispose() => stop(notifyPeer: true, silent: true);

  Future<void> _connectAndRun(int gen, {required bool reconnect}) async {
    final target = _target;
    final mirrorId = _mirrorId;
    if (target == null || mirrorId == null || gen != _generation) return;

    WebSocket ws;
    try {
      ws = await WebSocket.connect(target.wsUri.toString()).timeout(
        const Duration(seconds: 8),
        onTimeout: () => throw TimeoutException('连接 ${target.display} 超时'),
      );
    } catch (error) {
      if (gen != _generation) return;
      _handleUnexpectedDisconnect(gen, '连接失败：$error');
      return;
    }

    if (gen != _generation) {
      await ws.close().catchError((_) {});
      return;
    }

    ws.pingInterval = const Duration(seconds: 40);
    _socket = ws;
    final acceptCompleter = Completer<bool>();

    _wsSub = ws.listen(
      (data) {
        if (gen != _generation || data is! String) return;
        final Object? decoded;
        try {
          decoded = jsonDecode(data);
        } catch (_) {
          return;
        }
        if (decoded is! Map) return;
        switch (decoded['type']) {
          case 'mirror_ack':
            if (decoded['seq'] is int) _ack(decoded['seq'] as int);
          case 'mirror_accept':
            _receipts = decoded['seq'] is int;
            if (_receipts) _ack(decoded['seq'] as int);
            if (!acceptCompleter.isCompleted) acceptCompleter.complete(true);
          case 'mirror_reject':
            if (!acceptCompleter.isCompleted) acceptCompleter.complete(false);
          case 'mirror_stop':
            // 对端下发断开命令：直接断开，不重连。
            _handleStoppedByPeer(gen);
        }
      },
      onDone: () {
        if (gen != _generation) return;
        if (!acceptCompleter.isCompleted) {
          acceptCompleter.completeError(StateError('连接已断开'));
          return;
        }
        _handleUnexpectedDisconnect(gen, '连接意外断开');
      },
      onError: (Object error) {
        if (gen != _generation) return;
        if (!acceptCompleter.isCompleted) {
          acceptCompleter.completeError(error);
          return;
        }
        _handleUnexpectedDisconnect(gen, '连接异常：$error');
      },
      cancelOnError: true,
    );

    try {
      ws.add(
        jsonEncode({
          'v': 1,
          'type': 'mirror_offer',
          'mirrorId': mirrorId,
          'from': _fromName,
          'device': _deviceLabel,
          'reconnect': reconnect,
        }),
      );
    } catch (error) {
      if (gen == _generation) {
        _handleUnexpectedDisconnect(gen, '发送请求失败：$error');
      }
      return;
    }

    bool accepted;
    try {
      accepted = await acceptCompleter.future.timeout(
        confirmTimeout,
        onTimeout: () => throw TimeoutException('等待对方确认超时'),
      );
    } catch (error) {
      if (gen != _generation) return;
      if (reconnect) {
        _handleUnexpectedDisconnect(gen, '$error');
      } else {
        await stop(notifyPeer: false, silent: true);
        onNotify?.call('实时镜像未建立：$error');
      }
      return;
    }

    if (gen != _generation) return;
    if (!accepted) {
      await stop(notifyPeer: false, silent: true);
      onNotify?.call('对方拒绝了实时镜像请求');
      return;
    }

    _sentSequence = _acknowledged;
    _setStatus(OutboundMirrorStatus.active);
    onNotify?.call(
      reconnect ? '实时镜像重连成功（${target.display}）' : '实时镜像已开始（${target.display}）',
    );

    if (!_receipts) {
      onNotify?.call('对端为旧版本，镜像可继续，但无法确认断线补发完整性');
    }
    _drain();
  }

  void _handleStoppedByPeer(int gen) {
    if (gen != _generation) return;
    _stoppedByCommand = true;
    _endReplay();
    _generation++;
    _retryTimer?.cancel();
    _retryTimer = null;
    final prev = _target;
    unawaited(_cleanupSocket());
    _target = null;
    _mirrorId = null;
    _setStatus(OutboundMirrorStatus.idle);
    onNotify?.call('对方已断开实时镜像${prev != null ? '（${prev.display}）' : ''}');
  }

  void _handleUnexpectedDisconnect(int gen, String reason) {
    if (gen != _generation || _stoppedByCommand) return;
    unawaited(_cleanupSocket());

    if (!_retried) {
      _retried = true;
      _setStatus(OutboundMirrorStatus.retrying);
      onNotify?.call('实时镜像意外断开，正在重试（1/1）…');
      _retryTimer?.cancel();
      _retryTimer = Timer(retryDelay, () {
        if (gen != _generation || _stoppedByCommand) return;
        unawaited(_connectAndRun(gen, reconnect: true));
      });
      return;
    }

    _generation++;
    _endReplay();
    final prev = _target;
    _target = null;
    _mirrorId = null;
    _setStatus(OutboundMirrorStatus.idle);
    onNotify?.call(
      '实时镜像已断开（重试失败：$reason）${prev != null ? ' · ${prev.display}' : ''}',
    );
  }

  Future<void> _cleanupSocket() async {
    final wsSub = _wsSub;
    _wsSub = null;
    await wsSub?.cancel();
    final ws = _socket;
    _socket = null;
    await ws?.close().catchError((_) {});
  }

  void _setStatus(OutboundMirrorStatus next) {
    if (_status == next) return;
    _status = next;
    onChanged?.call();
  }
}
