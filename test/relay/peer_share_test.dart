import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/relay/peer_client.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/shared/peer_target.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('共享回执必须等待接收端持久化完成', () async {
    final server = RelayServer(loadViewer: () async => '');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(server.dispose);
    final stored = Completer<void>();
    final entered = Completer<void>();
    server.onShareOffer = (_) async => true;
    server.onShareFileReceived = (_, _) async {
      entered.complete();
      await stored.future;
    };
    var completed = false;
    final sending = PeerShareClient.shareFile(
      target: PeerTarget(host: '127.0.0.1', port: server.port),
      fromName: 'a',
      deviceName: 'b',
      fileName: 'a.jsonl',
      bytes: Uint8List.fromList(utf8.encode('{}')),
    ).then((_) => completed = true);
    await entered.future;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final early = completed;
    stored.complete();
    await sending;
    expect(early, false);
  });

  test('镜像等待确认期间的日志在连接后补发', () async {
    final server = RelayServer(loadViewer: () async => '');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    final client = PeerMirrorClient();
    addTearDown(() async {
      await client.dispose();
      await source.close();
      await server.dispose();
    });
    final confirm = Completer<bool>();
    final offered = Completer<void>();
    server.onMirrorOffer = (_) {
      offered.complete();
      return confirm.future;
    };
    final received = <dynamic>[];
    server.onMirrorEntries = (_, _, entries) => received.addAll(entries);
    final starting = client.start(
      target: PeerTarget(host: '127.0.0.1', port: server.port),
      fromName: 'a',
      deviceLabel: 'b',
      source: source.stream,
    );
    await offered.future;
    source.add((
      session: 's',
      entries: [
        {'id': 1},
      ],
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    confirm.complete(true);
    await starting;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(received, [
      {'id': 1},
    ]);
  });
  test('镜像断线重连按接收游标补发且不重复已确认帧', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <WebSocket>[];
    final frames = <int>[];
    final disconnected = Completer<void>(), finished = Completer<void>();
    var ack = 0;
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(request);
      sockets.add(ws);
      var closing = false;
      ws.listen((raw) {
        if (closing || ws.readyState != WebSocket.open) return;
        final data = jsonDecode(raw as String) as Map;
        if (data['type'] == 'mirror_offer') {
          ws.add(jsonEncode({'type': 'mirror_accept', 'seq': ack}));
        }
        if (data['type'] == 'mirror_entries') {
          frames.add(data['seq'] as int);
          ack = data['seq'] as int;
          ws.add(jsonEncode({'type': 'mirror_ack', 'seq': ack}));
          if (ack == 1 && !disconnected.isCompleted) {
            Future<void>.delayed(const Duration(milliseconds: 30), () async {
              closing = true;
              await ws.close();
              disconnected.complete();
            });
          } else if (ack == 2 && !finished.isCompleted) {
            finished.complete();
          }
        }
      });
    });
    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    final client = PeerMirrorClient(
      retryDelay: const Duration(milliseconds: 100),
    );
    addTearDown(() async {
      await client.dispose();
      await source.close();
      for (final ws in sockets) {
        await ws.close();
      }
      await server.close(force: true);
    });
    await client.start(
      target: PeerTarget(host: '127.0.0.1', port: server.port),
      fromName: 'a',
      deviceLabel: 'b',
      source: source.stream,
    );
    source.add((
      session: 's',
      entries: [
        {'id': 1},
      ],
    ));
    await disconnected.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => throw StateError(
        'disconnect timeout frames=$frames sockets=${sockets.length} status=${client.status}',
      ),
    );
    source.add((
      session: 's',
      entries: [
        {'id': 2},
      ],
    ));
    await finished.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => throw StateError(
        'replay timeout frames=$frames sockets=${sockets.length} status=${client.status}',
      ),
    );
    expect(frames, [1, 2]);
  });

  test('接收端持久化失败不能返回成功回执', () async {
    final server = RelayServer(loadViewer: () async => '');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(server.dispose);
    server.onShareOffer = (_) async => true;
    server.onShareFileReceived = (_, _) async {
      throw const FileSystemException('disk full');
    };
    await expectLater(
      PeerShareClient.shareFile(
        target: PeerTarget(host: '127.0.0.1', port: server.port),
        fromName: 'a',
        deviceName: 'b',
        fileName: 'a.jsonl',
        bytes: Uint8List.fromList([1]),
      ),
      throwsStateError,
    );
  });
  test('慢接收端最多同时发送32帧，收到回执后继续', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    late WebSocket peer;
    var received = 0;
    final connected = Completer<void>();
    server.listen((r) async {
      peer = await WebSocketTransformer.upgrade(r);
      peer.listen((raw) {
        final data = jsonDecode(raw as String);
        if (data['type'] == 'mirror_offer') {
          peer.add(jsonEncode({'type': 'mirror_accept', 'seq': 0}));
          connected.complete();
        }
        if (data['type'] == 'mirror_entries') received++;
      });
    });
    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    final client = PeerMirrorClient();
    addTearDown(() async {
      await client.dispose();
      await source.close();
      await peer.close();
      await server.close(force: true);
    });
    await client.start(
      target: PeerTarget(host: '127.0.0.1', port: server.port),
      fromName: 'a',
      deviceLabel: 'b',
      source: source.stream,
    );
    await connected.future;
    for (var i = 0; i < 50; i++) {
      source.add((
        session: 's',
        entries: [
          {'id': i},
        ],
      ));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(received, 32);
    peer.add(jsonEncode({'type': 'mirror_ack', 'seq': 32}));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(received, 50);
  });
  test('PeerTarget.tryParse 支持仅填 IP 与 IP:端口', () {
    final a = PeerTarget.tryParse('192.168.1.88');
    expect(a, isNotNull);
    expect(a!.host, '192.168.1.88');
    expect(a.port, 8787);

    final b = PeerTarget.tryParse('192.168.1.88:9001');
    expect(b, isNotNull);
    expect(b!.port, 9001);

    expect(PeerTarget.tryParse('192.168.'), isNull);
    expect(PeerTarget.tryParse('192.168.1.88:80'), isNull);
  });

  test('本地日志共享：对方确认后完整接收字节，对方拒绝时失败', () async {
    final receiver = RelayServer(loadViewer: () async => '<html></html>');
    await receiver.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(receiver.dispose);

    final received = Completer<(IncomingShareOffer, Uint8List)>();
    receiver.onShareOffer = (offer) async => true;
    receiver.onShareFileReceived = (offer, bytes) {
      if (!received.isCompleted) received.complete((offer, bytes));
    };

    final payload = Uint8List.fromList(
      utf8.encode(
        List.generate(200, (i) => '{"id":$i,"message":"line-$i"}').join('\n'),
      ),
    );
    final target = PeerTarget(host: '127.0.0.1', port: receiver.port);

    await PeerShareClient.shareFile(
      target: target,
      fromName: 'MacA',
      deviceName: 'Pixel',
      fileName: '20261204.jsonl',
      bytes: payload,
    );

    final (offer, bytes) = await received.future.timeout(
      const Duration(seconds: 5),
    );
    expect(offer.fileName, '20261204.jsonl');
    expect(offer.deviceName, 'Pixel');
    expect(bytes, payload);

    // 对方拒绝时抛出异常
    receiver.onShareOffer = (_) async => false;
    await expectLater(
      PeerShareClient.shareFile(
        target: target,
        fromName: 'MacA',
        deviceName: 'Pixel',
        fileName: 'reject.jsonl',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('实时镜像：确认后实时转发日志，接收方主动断开后发送方直接断开不重连', () async {
    final receiver = RelayServer(loadViewer: () async => '<html></html>');
    await receiver.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(receiver.dispose);

    final started = Completer<ActiveInboundMirror>();
    final gotEntries = Completer<(String, List<dynamic>)>();
    receiver.onMirrorOffer = (_) async => true;
    receiver.onMirrorStarted = (m) {
      if (!started.isCompleted) started.complete(m);
    };
    receiver.onMirrorEntries = (mid, session, entries) {
      if (!gotEntries.isCompleted) gotEntries.complete((session, entries));
    };

    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    addTearDown(source.close);

    final client = PeerMirrorClient(
      retryDelay: const Duration(milliseconds: 80),
    );
    addTearDown(client.dispose);

    await client.start(
      target: PeerTarget(host: '127.0.0.1', port: receiver.port),
      fromName: 'MacA',
      deviceLabel: 'iPhone 15',
      source: source.stream,
    );

    final mirror = await started.future.timeout(const Duration(seconds: 5));
    expect(client.status, OutboundMirrorStatus.active);
    expect(receiver.inboundMirrors.length, 1);

    source.add((
      session: 'iPhone 15 · 15:00:00 #abcd',
      entries: [
        {'id': 1, 'time': '2026-12-04T15:00:00', 'message': 'hello mirror'},
      ],
    ));

    final (session, entries) = await gotEntries.future.timeout(
      const Duration(seconds: 5),
    );
    expect(session, 'iPhone 15 · 15:00:00 #abcd');
    expect(entries.length, 1);

    // 接收方下发断开命令：发送方直接断开且不重连
    await receiver.stopInboundMirror(mirror.mirrorId);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(client.status, OutboundMirrorStatus.idle);
    expect(receiver.inboundMirrors, isEmpty);
  });

  test('实时镜像：发送方主动断开后接收方同步断开', () async {
    final receiver = RelayServer(loadViewer: () async => '<html></html>');
    await receiver.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(receiver.dispose);

    final closedReason = Completer<String>();
    receiver.onMirrorOffer = (_) async => true;
    receiver.onMirrorClosed = (_, reason) {
      if (!closedReason.isCompleted) closedReason.complete(reason);
    };

    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    addTearDown(source.close);

    final client = PeerMirrorClient(
      retryDelay: const Duration(milliseconds: 80),
    );
    addTearDown(client.dispose);

    await client.start(
      target: PeerTarget(host: '127.0.0.1', port: receiver.port),
      fromName: 'MacA',
      deviceLabel: 'Android',
      source: source.stream,
    );
    expect(client.status, OutboundMirrorStatus.active);

    await client.stop();
    final reason = await closedReason.future.timeout(
      const Duration(seconds: 5),
    );
    expect(reason, 'peer_closed');
    expect(receiver.inboundMirrors, isEmpty);
  });

  test('实时镜像：意外断开时自动重试 1 次，重试失败后停止', () async {
    // 模拟一个故意异常断线的 peer 服务端：第 1 次接受后立刻异常关闭，第 2 次拒绝连接。
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var connectCount = 0;
    server.listen((req) async {
      connectCount++;
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((data) {
        final msg = jsonDecode(data as String) as Map<String, dynamic>;
        if (msg['type'] == 'mirror_offer') {
          if (connectCount == 1) {
            ws.add(jsonEncode({'v': 1, 'type': 'mirror_accept'}));
            // 不发 mirror_stop，直接异常关闭触发意外断开
            Future<void>.delayed(
              const Duration(milliseconds: 40),
              () => ws.close(),
            );
          } else {
            // 第 2 次（重试）也异常关闭，不再继续重试
            ws.close();
          }
        }
      });
    });

    final statuses = <OutboundMirrorStatus>[];
    final source =
        StreamController<({String session, List<dynamic> entries})>.broadcast();
    addTearDown(source.close);

    late final PeerMirrorClient client;
    client = PeerMirrorClient(
      retryDelay: const Duration(milliseconds: 80),
      onChanged: () => statuses.add(client.status),
    );
    addTearDown(client.dispose);

    await client.start(
      target: PeerTarget(host: '127.0.0.1', port: server.port),
      fromName: 'MacA',
      deviceLabel: 'Android',
      source: source.stream,
    );

    // 等待意外断开 -> 重试 1 次 -> 最终停止
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(connectCount, 2);
    expect(statuses, contains(OutboundMirrorStatus.retrying));
    expect(client.status, OutboundMirrorStatus.idle);
  });

  test('本地日志共享：对方接受后未发 share_ack 即断开，必须报失败', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((data) {
        final msg = jsonDecode(data as String) as Map<String, dynamic>;
        if (msg['type'] == 'share_file_offer') {
          ws.add(jsonEncode({'v': 1, 'type': 'share_accept'}));
        } else if (msg['type'] == 'file_done') {
          // 故意不发 share_ack 直接断开
          ws.close();
        }
      });
    });

    await expectLater(
      PeerShareClient.shareFile(
        target: PeerTarget(host: '127.0.0.1', port: server.port),
        fromName: 'MacA',
        deviceName: 'Pixel',
        fileName: 'incomplete.jsonl',
        bytes: Uint8List.fromList([1, 2, 3, 4]),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('本地日志共享：实际字节数与声明不符时拒绝导入并返回错误回执', () async {
    final receiver = RelayServer(loadViewer: () async => '<html></html>');
    await receiver.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(receiver.dispose);

    var receivedCalled = false;
    receiver.onShareOffer = (_) async => true;
    receiver.onShareFileReceived = (_, _) => receivedCalled = true;

    final ws = await WebSocket.connect('ws://127.0.0.1:${receiver.port}/peer');
    addTearDown(() => ws.close().catchError((_) {}));

    final ackCompleter = Completer<Map<String, dynamic>>();
    ws.listen((data) {
      final msg = jsonDecode(data as String) as Map<String, dynamic>;
      if (msg['type'] == 'share_accept') {
        ws.add(
          jsonEncode({
            'v': 1,
            'type': 'file_chunk',
            'data': base64Encode([1, 2, 3]),
          }),
        );
        ws.add(jsonEncode({'v': 1, 'type': 'file_done'}));
      } else if (msg['type'] == 'share_ack') {
        if (!ackCompleter.isCompleted) ackCompleter.complete(msg);
      }
    });

    ws.add(
      jsonEncode({
        'v': 1,
        'type': 'share_file_offer',
        'from': 'MacA',
        'device': 'Pixel',
        'fileName': 'bad.jsonl',
        'bytes': 100, // 声明 100 字节，实际只发 3 字节
      }),
    );

    final ack = await ackCompleter.future.timeout(const Duration(seconds: 5));
    expect(ack['ok'], isFalse);
    expect(ack['error'], 'size_mismatch');
    expect(receivedCalled, isFalse);
  });
}
