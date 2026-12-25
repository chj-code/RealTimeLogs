import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late RelayServer server;

  setUp(() async {
    server = RelayServer(loadViewer: () async => '<html>viewer</html>');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  });

  tearDown(() async {
    await server.dispose();
  });

  test('手机无需配对码即可连接，帧会转发给网页，新网页连接时回放缓存', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    const frame = '{"session":"s1","entries":[{"id":1},{"id":2}]}';
    phone.add(frame);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(server.phoneCount, 1);
    expect(server.frameCount, 1);
    expect(server.entryCount, 2);

    final received = Completer<String>();
    final viewer = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/view',
    );
    viewer.listen((message) {
      if (!received.isCompleted) received.complete(message as String);
    });
    expect(await received.future.timeout(const Duration(seconds: 2)), frame);

    await phone.close();
    await viewer.close();
  });

  test('无效帧被丢弃并计数，不影响后续帧', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone.add('不是 JSON');
    phone.add('{"session":"s1"}');
    phone.add('{"session":"s1","entries":[{"id":3}]}');
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(server.rejectedCount, 2);
    expect(server.frameCount, 1);
    await phone.close();
  });

  test('分析器页面只返回给本机', () async {
    final client = HttpClient();
    addTearDown(client.close);
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/'),
    );
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    expect(response.statusCode, HttpStatus.ok);
    expect(body, contains('viewer'));
  });

  test('端口被占用时启动失败，抛出 SocketException', () async {
    final blocker = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    addTearDown(blocker.close);
    final other = RelayServer(loadViewer: () async => '');
    addTearDown(other.dispose);

    await expectLater(
      other.start(port: blocker.port),
      throwsA(isA<SocketException>()),
    );
    expect(other.isRunning, isFalse);
  });

  test('暂停监听后日志保留，继续监听时新网页能回放', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    const frame = '{"session":"s1","entries":[{"id":1}]}';
    phone.add(frame);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final listenedPort = server.port;
    await server.stop();
    expect(server.isRunning, isFalse);
    expect(server.phoneCount, 0);
    expect(server.entryCount, 1);
    expect(server.lastPort, listenedPort);

    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    final received = Completer<String>();
    final viewer = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/view',
    );
    viewer.listen((message) {
      if (!received.isCompleted) received.complete(message as String);
    });
    expect(await received.future.timeout(const Duration(seconds: 2)), frame);
    await viewer.close();
  });

  test('网页发送 clear 后缓存和统计被清空，新网页不再收到旧日志', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone.add('{"session":"s1","entries":[{"id":1}]}');
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final viewer = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/view',
    );
    viewer.add('clear');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.frameCount, 0);
    expect(server.entryCount, 0);

    final messages = <String>[];
    final another = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/view',
    );
    another.listen((message) => messages.add(message as String));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(messages, isEmpty);

    await viewer.close();
    await another.close();
    await phone.close();
  });

  test('默认把日志回放缓存限制在 512MB，并报告当前大小', () {
    expect(server.maxBufferBytes, 512 * 1024 * 1024);
    expect(server.bufferBytes, 0);
  });

  test('回放缓存超过上限后丢掉最旧的帧', () async {
    final capped = RelayServer(loadViewer: () async => '', maxBufferBytes: 40);
    await capped.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(capped.dispose);

    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${capped.port}/ingest',
    );
    addTearDown(phone.close);
    const older = '{"session":"s","entries":[{"id":1}]}';
    const newer = '{"session":"s","entries":[{"id":2}]}';
    phone.add(older);
    phone.add(newer);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(older.length + newer.length, greaterThan(40));
    expect(capped.bufferBytes, newer.length);
    expect(capped.bufferBytes, lessThanOrEqualTo(40));

    final messages = <String>[];
    final viewer = await WebSocket.connect(
      'ws://127.0.0.1:${capped.port}/view',
    );
    addTearDown(viewer.close);
    viewer.listen((message) => messages.add(message as String));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(messages, [newer]);
  });

  test('没开始监听也能打开分析器页面，暂停和换端口不影响页面连接', () async {
    final viewerOnly = RelayServer(
      loadViewer: () async => '<html>viewer</html>',
    );
    addTearDown(viewerOnly.dispose);
    expect(viewerOnly.viewerPort, isNull);
    final viewerPort = await viewerOnly.startViewer();
    expect(await viewerOnly.startViewer(), viewerPort, reason: '重复调用端口不变');
    expect(viewerOnly.isRunning, isFalse, reason: '页面服务不算监听手机');
    expect(viewerOnly.lastPort, isNull);

    final client = HttpClient();
    addTearDown(client.close);
    final page = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:$viewerPort/'),
    )).close();
    expect(page.statusCode, HttpStatus.ok);
    final ingest = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:$viewerPort/ingest'),
    )).close();
    expect(ingest.statusCode, HttpStatus.notFound, reason: '页面服务不接收手机');

    // 页面先连上，再开始监听：手机推来的帧仍能到页面。
    final messages = <String>[];
    final viewer = await WebSocket.connect('ws://127.0.0.1:$viewerPort/view');
    addTearDown(viewer.close);
    viewer.listen((message) => messages.add(message as String));

    await viewerOnly.start(port: 0, address: InternetAddress.loopbackIPv4);
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${viewerOnly.port}/ingest',
    );
    addTearDown(phone.close);
    const first = '{"session":"s","entries":[{"id":1}]}';
    phone.add(first);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(messages, [first]);

    // 暂停：手机断开，页面连接保留，页面端口不变。
    await viewerOnly.stop();
    expect(viewerOnly.phoneCount, 0);
    expect(viewerOnly.viewerCount, 1);
    expect(viewerOnly.viewerPort, viewerPort);

    // 换一个端口继续：同一个页面连接继续收到新日志。
    await viewerOnly.start(port: 0, address: InternetAddress.loopbackIPv4);
    final phone2 = await WebSocket.connect(
      'ws://127.0.0.1:${viewerOnly.port}/ingest',
    );
    addTearDown(phone2.close);
    const second = '{"session":"s","entries":[{"id":2}]}';
    phone2.add(second);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(messages, [first, second]);
  });

  test('网页断开期间漏掉的帧：replay=0 重连只补发漏掉的，默认重连回放全部', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone.close);
    const f1 = '{"session":"s","entries":[{"id":1}]}';
    const f2 = '{"session":"s","entries":[{"id":2}]}';

    Future<List<String>> connect(String query) async {
      final got = <String>[];
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/view$query',
      );
      addTearDown(ws.close);
      ws.listen((message) => got.add(message as String));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return got;
    }

    final first = await connect('');
    phone.add(f1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(first, [f1]);

    // 全部已送达，replay=0 重连不再重复回放。
    expect(await connect('?replay=0'), isEmpty);

    // 所有网页断开后手机又推了一帧：replay=0 重连只补这一帧。
    await server.dispose();
    server = RelayServer(loadViewer: () async => '');
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    final phone2 = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone2.close);
    phone2.add(f1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    phone2.add(f2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.viewerCount, 0);
    expect(await connect('?replay=0'), [f1, f2], reason: '从没送达过任何网页，漏掉的帧都要补发');
    phone2.add('{"session":"s","entries":[{"id":3}]}');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await connect('?replay=0'), isEmpty);
    expect((await connect('')).length, 3, reason: '默认连接回放全部');
  });

  test('停止后可以换一个端口重新启动', () async {
    final oldPort = server.port;
    await server.stop();
    expect(server.isRunning, isFalse);

    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    expect(server.isRunning, isTrue);
    expect(server.port, isNot(oldPort));

    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone.add('{"session":"s2","entries":[]}');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.frameCount, 1);
    await phone.close();
  });

  test('设备断联后进入断联列表，同 deviceId 再上线后移出', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'session': 'sess-a',
        'device': {
          'id': 'device-1',
          'name': 'Pixel',
          'platform': 'android',
          'model': 'Pixel 8',
          'appVersion': '1.0.0',
        },
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));
    expect(server.disconnectedDevices, isEmpty);

    await phone.close();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, isEmpty);
    expect(server.disconnectedDevices, hasLength(1));
    expect(server.disconnectedDevices.single.deviceId, 'device-1');
    expect(server.disconnectedDevices.single.online, isFalse);

    final phone2 = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone2.close);
    phone2.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'session': 'sess-b',
        'device': {
          'id': 'device-1',
          'name': 'Pixel',
          'platform': 'android',
          'model': 'Pixel 8',
          'appVersion': '1.0.1',
        },
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));
    expect(server.devices.single.deviceId, 'device-1');
    expect(server.disconnectedDevices, isEmpty);
  });

  test('重连接入时立即移出断联列表，无需等待 hello', () async {
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'session': 'sess-a',
        'device': {
          'id': 'device-1',
          'name': 'Pixel',
          'platform': 'android',
          'model': 'Pixel 8',
          'appVersion': '1.0.0',
        },
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await phone.close();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.disconnectedDevices, hasLength(1));

    final phone2 = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone2.close);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));
    expect(server.disconnectedDevices, isEmpty);
  });

  test('重叠重连时旧连接关闭不会重新写入断联列表', () async {
    final phone1 = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    phone1.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'session': 'sess-a',
        'device': {
          'id': 'device-1',
          'name': 'Pixel',
          'platform': 'android',
          'model': 'Pixel 8',
          'appVersion': '1.0.0',
        },
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));

    final phone2 = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone2.close);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));
    expect(server.disconnectedDevices, isEmpty);

    await phone1.close();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.devices, hasLength(1));
    expect(server.disconnectedDevices, isEmpty);
  });

  test('本机 HTTP API 可查询状态与日志，并按 level 过滤', () async {
    final viewerPort = await server.startViewer();
    final phone = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/ingest',
    );
    addTearDown(phone.close);
    phone.add(
      jsonEncode({
        'session': 'api-s',
        'entries': [
          {
            'id': 1,
            'time': '2026-12-01T10:00:00.000',
            'level': 'info',
            'type': 'app',
            'message': 'hello',
          },
          {
            'id': 2,
            'time': '2026-12-01T10:00:01.000',
            'level': 'error',
            'type': 'http',
            'message': 'boom',
          },
        ],
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final client = HttpClient();
    addTearDown(client.close);

    Future<Map<String, dynamic>> getJson(String path) async {
      final res = await (await client.getUrl(
        Uri.parse('http://127.0.0.1:$viewerPort$path'),
      )).close();
      expect(res.statusCode, HttpStatus.ok);
      final body = await res.transform(utf8.decoder).join();
      return jsonDecode(body) as Map<String, dynamic>;
    }

    final help = await getJson('/api');
    expect(help['base'], 'http://127.0.0.1:$viewerPort');
    expect((help['endpoints'] as List).length, greaterThanOrEqualTo(3));

    final status = await getJson('/api/status');
    expect(status['viewerPort'], viewerPort);
    expect(status['entryCount'], 2);

    final logs = await getJson('/api/logs?level=error&limit=10');
    expect(logs['total'], 1);
    expect(logs['count'], 1);
    final entries = logs['entries'] as List;
    expect(entries.single['message'], 'boom');
    expect(entries.single['session'], 'api-s');

    final catalog = server.apiCatalog();
    expect(catalog['base'], contains('$viewerPort'));
  });
}
