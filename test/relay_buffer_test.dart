import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('中文帧缓存淘汰、镜像回放和清空保持一致', () async {
    String frame(int id) => jsonEncode({
      'session': '手机',
      'entries': [
        {'id': id, 'message': '中文😀日志'},
      ],
    });
    final bytes = utf8.encode(frame(1)).length;
    final server = RelayServer(
      loadViewer: () async => '',
      maxBufferBytes: bytes * 2,
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(server.dispose);
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(socket.close);
    final received = server.changes.firstWhere((_) => server.frameCount == 3);
    for (var id = 1; id <= 3; id++) {
      socket.add(frame(id));
    }
    await received.timeout(const Duration(seconds: 3));
    expect(server.bufferBytes, bytes * 2);
    expect(
      server.mirrorHistory().expand((f) => f.entries).map((e) => e['id']),
      [2, 3],
    );
    server.clearData();
    expect(server.bufferBytes, 0);
    expect(server.mirrorHistory(), isEmpty);
  });
}
