import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/relay/peer_client.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/shared/peer_target.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('连续共享两次都应成功', () async {
    final receiver = RelayServer(loadViewer: () async => '<html></html>');
    await receiver.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(receiver.dispose);

    var count = 0;
    final first = Completer<void>();
    final second = Completer<void>();
    receiver.onShareOffer = (_) async => true;
    receiver.onShareFileReceived = (offer, bytes) async {
      count++;
      if (count == 1) first.complete();
      if (count == 2) second.complete();
    };

    final target = PeerTarget(host: '127.0.0.1', port: receiver.port);
    final a = Uint8List.fromList(utf8.encode('{"id":1}\n'));
    final b = Uint8List.fromList(utf8.encode('{"id":2}\n'));

    await PeerShareClient.shareFile(
      target: target,
      fromName: 'MacA',
      deviceName: 'Pixel',
      fileName: 'a.jsonl',
      bytes: a,
    );
    await first.future.timeout(const Duration(seconds: 5));

    await PeerShareClient.shareFile(
      target: target,
      fromName: 'MacA',
      deviceName: 'Pixel',
      fileName: 'b.jsonl',
      bytes: b,
    );
    await second.future.timeout(const Duration(seconds: 5));
    expect(count, 2);
  });
}
