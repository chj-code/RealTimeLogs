import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/relay/peer_client.dart';
import 'package:flutter_app_console/shared/peer_target.dart';
import 'package:flutter_test/flutter_test.dart';

/// 模拟接收端：回执后故意拖延 WebSocket 关闭握手，验证发送端不会卡死。
void main() {
  test('对端拖关闭连接时，连续共享仍能在超时内返回', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);

    var offers = 0;
    server.listen((request) async {
      if (request.uri.path != '/peer') {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(request);
      ws.listen((raw) async {
        if (raw is! String) return;
        final msg = jsonDecode(raw) as Map<String, dynamic>;
        switch (msg['type']) {
          case 'share_file_offer':
            offers++;
            ws.add(jsonEncode({'v': 1, 'type': 'share_accept'}));
          case 'file_done':
            ws.add(jsonEncode({'v': 1, 'type': 'share_ack', 'ok': true}));
            // 故意拖延关闭，旧实现会在 await ws.close() 上卡住。
            await Future<void>.delayed(const Duration(seconds: 3));
            await ws.close();
        }
      });
    });

    final target = PeerTarget(host: '127.0.0.1', port: server.port);
    final bytes = Uint8List.fromList(utf8.encode('{"ok":true}\n'));

    await PeerShareClient.shareFile(
      target: target,
      fromName: 'A',
      deviceName: 'Phone',
      fileName: 'a.jsonl',
      bytes: bytes,
    ).timeout(const Duration(seconds: 2));

    await PeerShareClient.shareFile(
      target: target,
      fromName: 'A',
      deviceName: 'Phone',
      fileName: 'b.jsonl',
      bytes: bytes,
    ).timeout(const Duration(seconds: 2));

    expect(offers, 2);
  });
}
