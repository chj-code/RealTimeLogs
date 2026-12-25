import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/protocol_tools/websocket/ws_lite.dart';
import 'package:flutter_test/flutter_test.dart';

Future<T> _next<T extends WsEvent>(
  WsConnection c, [
  bool Function(T e)? where,
]) => c.events
    .where((e) => e is T && (where?.call(e) ?? true))
    .cast<T>()
    .first
    .timeout(const Duration(seconds: 5));

void main() {
  test('SHA-1 与握手密钥', () {
    String hex(List<int> b) =>
        b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    expect(hex(wsSha1([])), 'da39a3ee5e6b4b0d3255bfef95601890afd80709');
    expect(
      hex(wsSha1(ascii.encode('abc'))),
      'a9993e364706816aba3e25717850c26c9cd0d89d',
    );
    expect(
      hex(wsSha1(ascii.encode('a' * 1000))),
      '291e9a6c66994949b57ba5e650361e98fc36b1ba',
    );
    expect(
      wsAcceptKey('dGhlIHNhbXBsZSBub25jZQ=='),
      's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
    );
  });

  test('帧编解码：长度分级、掩码与分片输入', () {
    for (final length in [0, 5, 125, 126, 65535, 65536]) {
      final payload = List<int>.generate(length, (i) => i & 0xFF);
      for (final mask in [true, false]) {
        final bytes = WsCodec.encode(WsOpcode.binary, payload, mask: mask);
        final decoder = WsDecoder();
        final frames = <WsFrame>[];
        for (var i = 0; i < bytes.length; i += 7000) {
          frames.addAll(
            decoder.add(bytes.sublist(i, (i + 7000).clamp(0, bytes.length))),
          );
        }
        expect(frames, hasLength(1), reason: '$length $mask');
        expect(frames.single.opcode, WsOpcode.binary);
        expect(frames.single.payload, payload);
      }
    }
    final two = [
      ...WsCodec.encode(WsOpcode.text, utf8.encode('a'), mask: false),
      ...WsCodec.encode(WsOpcode.ping, utf8.encode('p'), mask: true),
    ];
    final frames = WsDecoder().add(two);
    expect(frames.map((f) => f.opcode), [WsOpcode.text, WsOpcode.ping]);
  });

  test('客户端对接 dart:io 服务端：自定义请求头、子协议、PING/PONG、关闭码', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seenHeaders = Completer<HttpHeaders>();
    server.listen((request) async {
      seenHeaders.complete(request.headers);
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (p) => p.last,
      );
      ws.listen((data) {
        if (data == 'bye') {
          ws.close(4001, 'done');
        } else {
          ws.add(data);
        }
      });
    });
    final (c, handshake) = await WsClient.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/echo?x=1'),
      headers: {'Authorization': 'Bearer abc', 'X-Trace': '42'},
      protocols: ['v1', 'v2'],
    );
    final headers = await seenHeaders.future;
    expect(headers.value('authorization'), 'Bearer abc');
    expect(headers.value('x-trace'), '42');
    expect(handshake.status, 101);
    expect(handshake.protocol, 'v2');
    expect(handshake.request, contains('GET /echo?x=1 HTTP/1.1'));

    c.sendText('你好');
    final echo = await _next<WsMessageEvent>(c, (e) => e.incoming);
    expect(utf8.decode(echo.payload), '你好');
    c.sendBinary([1, 2, 3]);
    final bin = await _next<WsMessageEvent>(c, (e) => e.incoming);
    expect(bin.opcode, WsOpcode.binary);
    expect(bin.payload, [1, 2, 3]);

    c.ping();
    final pong = await _next<WsControlEvent>(
      c,
      (e) => e.incoming && e.opcode == WsOpcode.pong,
    );
    expect(pong.rttMs, isNotNull);
    expect(utf8.decode(pong.payload), 'ping-1');

    c.sendText('bye');
    final close = await _next<WsCloseEvent>(c, (e) => e.incoming);
    expect(close.code, 4001);
    expect(close.reason, 'done');
    await c.done.timeout(const Duration(seconds: 5));
    expect(c.isOpen, isFalse);
    await server.close(force: true);
  });

  test('本地服务端对接 dart:io 客户端，并回应 PING、收发分片消息', () async {
    final server = await WsServer.bind(0, protocols: ['chat']);
    final accepted = server.clients.first;
    final client = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/any',
      protocols: ['chat'],
      headers: {'X-Id': '7'},
    );
    final (peer, handshake) = await accepted;
    expect(client.protocol, 'chat');
    expect(handshake.headers['x-id'], '7');
    final received = <dynamic>[];
    final done = Completer<void>();
    client.listen(received.add, onDone: done.complete);

    client.add('hello');
    final msg = await _next<WsMessageEvent>(peer);
    expect(utf8.decode(msg.payload), 'hello');
    peer.sendText('world');
    peer.sendBinary([9, 8]);
    await peer.close(1000, 'ok');
    await done.future.timeout(const Duration(seconds: 5));
    expect(received.first, 'world');
    expect(received[1], [9, 8]);
    expect(client.closeCode, 1000);
    expect(client.closeReason, 'ok');
    await server.close();
  });

  test('本地客户端与本地服务端：分片重组与自动 PONG', () async {
    final server = await WsServer.bind(0);
    final accepted = server.clients.first;
    final (c, _) = await WsClient.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/'),
    );
    final (peer, _) = await accepted;
    final rtt = _next<WsControlEvent>(
      peer,
      (e) => e.incoming && e.opcode == WsOpcode.pong,
    );
    peer.ping(utf8.encode('hi'));
    expect((await rtt).rttMs, isNotNull);

    final socket = await Socket.connect('127.0.0.1', server.port);
    socket.write(
      'GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n',
    );
    final raw = await server.clients.first;
    final reassembled = _next<WsMessageEvent>(raw.$1);
    socket.add(
      WsCodec.encode(WsOpcode.text, utf8.encode('ab'), mask: true, fin: false),
    );
    socket.add(
      WsCodec.encode(WsOpcode.continuation, utf8.encode('cd'), mask: true),
    );
    expect(utf8.decode((await reassembled).payload), 'abcd');
    socket.destroy();

    c.destroy();
    await server.close();
    expect(Uint8List(0), isEmpty);
  });

  test('握手失败时返回状态码', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      r.response
        ..statusCode = 403
        ..write('forbidden')
        ..close();
    });
    await expectLater(
      WsClient.connect(Uri.parse('ws://127.0.0.1:${server.port}/')),
      throwsA(
        isA<WsHandshakeException>()
            .having((e) => e.handshake?.status, 'status', 403)
            .having((e) => e.message, 'message', contains('forbidden')),
      ),
    );
    await server.close(force: true);
  });
}
