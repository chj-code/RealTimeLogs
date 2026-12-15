import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _waitUntil(bool Function() cond) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('wait timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

void main() {
  late RelayServer server;

  setUp(() async {
    server = RelayServer(loadViewer: () async => '<html></html>');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  });

  tearDown(() async {
    await server.dispose();
  });

  test('在线设备上报 hello 后显示设备名和 IP，桌面主动断开会发送 disconnect 帧', () async {
    final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/ingest');
    final received = <Map<String, dynamic>>[];
    final done = Completer<void>();
    ws.listen(
      (data) {
        if (data is String) {
          received.add(jsonDecode(data) as Map<String, dynamic>);
        }
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );

    ws.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'session': 'iOS iPhone 15 · 10:00:00',
        'device': {
          'id': 'dev-1',
          'name': 'iOS iPhone 15',
          'platform': 'iOS',
          'model': 'iPhone 15',
          'appVersion': '1.2.0',
        },
      }),
    );
    await _waitUntil(
      () => server.devices.isNotEmpty && server.devices.first.name.isNotEmpty,
    );

    final dev = server.devices.single;
    expect(dev.name, 'iOS iPhone 15');
    expect(dev.ip, '127.0.0.1');
    expect(dev.appVersion, '1.2.0');
    expect(dev.loginAccount, isNull);
    expect(dev.appBuild, isEmpty);
    expect(dev.buildId, isEmpty);

    await server.disconnectDevice(dev.connectionId);
    await done.future.timeout(const Duration(seconds: 3));
    expect(received.any((m) => m['type'] == 'disconnect'), isTrue);
    expect(server.devices, isEmpty);
  });

  test('hello 构建信息兼容新旧客户端，断联快照保留构建信息', () async {
    final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/ingest');
    ws.listen((_) {});
    addTearDown(ws.close);
    final variants = <Map<String, Object?>>[
      {'appBuild': '30', 'buildId': '510364c3-2612141030', 'loginAccount': 'first@example.com'},
      {'appBuild': null, 'buildId': null, 'loginAccount': ''},
      {'appBuild': '', 'buildId': '  '},
      {},
      {'appBuild': 31, 'buildId': 'next-build', 'loginAccount': 'second@example.com'},
    ];
    for (var i = 0; i < variants.length; i++) {
      ws.add(jsonEncode({
        'v': 1,
        'type': 'hello',
        'device': {
          'id': 'dev-build',
          'name': 'phone-$i',
          'appVersion': '1.3.0',
          ...variants[i],
        },
      }));
      await _waitUntil(
        () => server.devices.isNotEmpty && server.devices.single.name == 'phone-$i',
      );
      final device = server.devices.single;
      expect(device.appVersion, '1.3.0');
      expect(device.loginAccount, variants[i]['loginAccount']);
      expect(device.appBuild, variants[i]['appBuild']?.toString().trim() ?? '');
      expect(device.buildId, variants[i]['buildId']?.toString().trim() ?? '');
      final copy = device.copyWith(online: false);
      expect(copy.loginAccount, device.loginAccount);
      expect(copy.appBuild, device.appBuild);
      expect(copy.buildId, device.buildId);
    }
    await ws.close();
    await _waitUntil(() => server.devices.isEmpty);
    expect(server.disconnectedDevices.single.appBuild, '31');
    expect(server.disconnectedDevices.single.buildId, 'next-build');
  });

  test('存储能力兼容旧 App，新 App 可读取和删除单个键', () async {
    final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/ingest');
    addTearDown(ws.close);
    final requests = <Map<String, dynamic>>[];
    ws.listen((raw) {
      final message = jsonDecode(raw as String) as Map<String, dynamic>;
      requests.add(message);
      if (message['type'] == 'list_preferences') {
        ws.add(jsonEncode({'v': 1, 'type': 'preferences', 'req': message['req'], 'values': {'appLocale': 'zh', 'flag': false}}));
      } else if (message['type'] == 'delete_preference') {
        ws.add(jsonEncode({'v': 1, 'type': 'preference_deleted', 'req': message['req'], 'key': message['key'], 'success': true}));
      }
    });
    ws.add(jsonEncode({'v': 1, 'type': 'hello', 'device': {'name': 'old'}}));
    await _waitUntil(() => server.devices.isNotEmpty && server.devices.single.name == 'old');
    final id = server.devices.single.connectionId;
    await expectLater(server.listDevicePreferences(id), throwsStateError);
    expect(requests, isEmpty);
    ws.add(jsonEncode({'v': 1, 'type': 'hello', 'device': {'name': 'new', 'preferencesSupported': true}}));
    await _waitUntil(() => server.devices.single.preferencesSupported);
    expect(await server.listDevicePreferences(id), {'appLocale': 'zh', 'flag': false});
    expect(await server.deleteDevicePreference(id, 'appLocale'), true);
    expect(requests.last['key'], 'appLocale');
    expect(requests.last['confirmed'], true);
  });

  test(
    'listDeviceFiles / downloadDeviceFile / captureDeviceScreen 完整联动',
    () async {
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/ingest',
      );
      final fileBytes = Uint8List.fromList(
        utf8.encode('{"id":1,"message":"hi"}\n'),
      );
      final shotBytes = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]);
      ws.listen((data) {
        if (data is! String) return;
        final msg = jsonDecode(data) as Map<String, dynamic>;
        final req = msg['req'] as String;
        switch (msg['type']) {
          case 'list_files':
            ws.add(
              jsonEncode({
                'v': 1,
                'type': 'files',
                'req': req,
                'files': [
                  {
                    'name': '202612041000.jsonl',
                    'bytes': fileBytes.length,
                    'modified': '2026-12-04T10:00:00.000',
                    'current': true,
                  },
                ],
              }),
            );
          case 'download_file':
            ws.add(
              jsonEncode({
                'v': 1,
                'type': 'file_chunk',
                'req': req,
                'file': msg['file'],
                'seq': 0,
                'data': base64Encode(fileBytes),
              }),
            );
            ws.add(
              jsonEncode({
                'v': 1,
                'type': 'file_done',
                'req': req,
                'file': msg['file'],
                'totalBytes': fileBytes.length,
              }),
            );
          case 'capture_screen':
            ws.add(
              jsonEncode({
                'v': 1,
                'type': 'screenshot_chunk',
                'req': req,
                'seq': 0,
                'data': base64Encode(shotBytes),
              }),
            );
            ws.add(
              jsonEncode({
                'v': 1,
                'type': 'screenshot_done',
                'req': req,
                'mime': 'image/png',
                'width': 390,
                'height': 844,
                'capturedAt': '2026-12-04T10:02:00.000',
                'totalBytes': shotBytes.length,
              }),
            );
        }
      });
      await _waitUntil(() => server.devices.isNotEmpty);
      final connId = server.devices.single.connectionId;

      final files = await server.listDeviceFiles(connId);
      expect(files.single.name, '202612041000.jsonl');
      expect(files.single.isCurrent, isTrue);

      final downloaded = await server.downloadDeviceFile(
        connId,
        '202612041000.jsonl',
      );
      expect(downloaded, fileBytes);

      final shot = await server.captureDeviceScreen(connId);
      expect(shot.bytes, shotBytes);
      expect(shot.width, 390);
      expect(shot.height, 844);

      await ws.close();
    },
  );
}
