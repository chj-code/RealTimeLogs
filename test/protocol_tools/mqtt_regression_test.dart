import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/protocol_tools/mqtt/mqtt_archive.dart';
import 'package:flutter_app_console/shared/mqtt_lite.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(MqttLiteClient, Socket)> _pair({int keepAlive = 0}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  final client = MqttLiteClient(
    host: '127.0.0.1',
    port: server.port,
    clientId: 'local',
    keepAlive: keepAlive,
    timeout: const Duration(seconds: 1),
  );
  addTearDown(client.dispose);
  final pending = client.connect();
  final peer = await server.first;
  addTearDown(peer.destroy);
  peer.listen((_) {}, onError: (Object _) {});
  peer.add([32, 2, 0, 0]);
  await pending;
  return (client, peer);
}

void main() {
  test('WebSocket 订阅接收及 QoS 2 重复 PUBREC 仍等待最终确认', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final ready = Completer<WebSocket>();
    final complete = Completer<void>();
    var releases = 0;
    server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (_) => 'mqtt',
      );
      ready.complete(ws);
      ws.listen((data) {
        final packet = data as List<int>;
        switch (packet.first) {
          case 16:
            ws.add([32, 2, 0, 0]);
          case 130:
            ws.add([144, 3, packet[2], packet[3], 0]);
          case 52:
            ws.add([80, 2, packet[5], packet[6]]);
          case 98:
            if (++releases == 1) {
              ws.add([80, 2, packet[2], packet[3]]);
            } else if (releases == 2) {
              complete.complete();
            }
        }
      });
    });
    final client = MqttLiteClient(
      host: '127.0.0.1',
      port: server.port,
      clientId: 'local',
      keepAlive: 0,
      transport: MqttTransport.ws,
      timeout: const Duration(seconds: 3),
    );
    addTearDown(client.dispose);
    await client.connect();
    final peer = await ready.future;
    addTearDown(peer.close);
    expect(await client.subscribe('a'), 0);
    final msg = client.messages.first;
    peer.add([48, 4, 0, 1, 97, 88]);
    expect((await msg.timeout(const Duration(seconds: 2))).payload, [88]);
    var sent = false;
    final publish = client.publish('a', [1], qos: 2).then((_) {
      sent = true;
    });
    await complete.future.timeout(const Duration(seconds: 2));
    expect(sent, isFalse);
    peer.add([112, 2, 0, 2]);
    await publish;
    expect(sent, isTrue);
    await client.disconnect();
    expect(client.connected, isFalse);
  });
  test('混合乱序、重复及同编号异类回执，拒绝只影响对应频道', () async {
    final (client, peer) = await _pair();
    final results = Future.wait([
      client.subscribe('a'),
      client.subscribe('b'),
      client.subscribe('c', qos: 1),
    ]);
    peer.add([
      64,
      2,
      0,
      1,
      144,
      3,
      0,
      3,
      1,
      144,
      3,
      0,
      3,
      128,
      144,
      3,
      0,
      2,
      128,
      144,
      3,
      0,
      1,
      0,
    ]);
    expect(await results, [0, 128, 1]);
    await client.disconnect();
  });

  test('等待心跳回复时连接静默，必须通知断开', () async {
    final (client, _) = await _pair(keepAlive: 1);
    final event = await client.events.first.timeout(const Duration(seconds: 4));
    expect(event, contains('心跳'));
    expect(client.connected, isFalse);
  });

  test('持续回复心跳保持在线，主动断开只发一次事件', () async {
    final (client, peer) = await _pair(keepAlive: 1);
    final events = <String>[];
    client.events.listen(events.add);
    final timer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => peer.add([208, 0]),
    );
    addTearDown(timer.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    timer.cancel();
    expect(client.connected, isTrue);
    await client.disconnect();
    await Future<void>.delayed(Duration.zero);
    expect(events, ['已断开']);
  });

  test('等待 CONNACK 时释放客户端立即取消握手', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final client = MqttLiteClient(
      host: '127.0.0.1',
      port: server.port,
      clientId: 'cancel',
    );
    final pending = client.connect();
    final peer = await server.first;
    addTearDown(peer.destroy);
    final ready = Completer<void>();
    peer.listen((_) {
      if (!ready.isCompleted) ready.complete();
    }, onError: (Object _) {});
    await ready.future.timeout(const Duration(seconds: 2));
    final check = expectLater(
      pending.timeout(const Duration(seconds: 1)),
      throwsStateError,
    );
    client.dispose();
    await check;
    expect(client.connected, isFalse);
  });

  test('单个日志文件短暂写入失败，不影响其他连接，恢复后不重复不漏写', () async {
    final dir = await Directory.systemTemp.createTemp('日志 空格');
    addTearDown(() => dir.delete(recursive: true));
    final store = MqttArchive(dir);
    final a = store.start('甲');
    final b = store.start('乙');
    await store.flush();
    final backup = await a.file.rename('${a.file.path}.tmp');
    final blocked = await Directory(a.file.path).create();
    store.add(a, MqttLogEntry.note('消息一'));
    store.add(b, MqttLogEntry.note('消息二'));
    await store.flush();
    expect((await b.read()).rows.single.note, '消息二');
    expect(store.error, isNotNull);
    await blocked.delete();
    await backup.rename(a.file.path);
    store.add(a, MqttLogEntry.note('消息三'));
    await store.flush();
    expect((await a.read()).rows.map((r) => r.note), ['消息一', '消息三']);
    expect((await b.read()).rows.length, 1);
    expect(store.error, isNull);
    final moved = await a.file.rename('${a.file.path}.bak');
    store.add(a, MqttLogEntry.note('消息四'));
    await store.flush();
    expect(await a.file.exists(), isFalse);
    await moved.rename(a.file.path);
    // 没有新消息或手动刷新时，也应在短暂故障解除后补写。
    for (var i = 0; i < 80 && store.error != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect((await a.read()).rows.map((r) => r.note), ['消息一', '消息三', '消息四']);
    expect(store.error, isNull);
  });

  test('历史遭遇末尾半条记录，正常消息分页保持顺序', () async {
    final dir = await Directory.systemTemp.createTemp('mqtt');
    addTearDown(() => dir.delete(recursive: true));
    final store = MqttArchive(dir);
    final run = store.start('分批写入');
    for (var i = 0; i < 501; i++) {
      store.add(run, MqttLogEntry('频道', utf8.encode('$i')));
    }
    await store.flush();
    await run.file.writeAsString('{"time":', mode: FileMode.append);
    final rows = <MqttLogEntry>[];
    int? before;
    do {
      final page = await run.read(before: before);
      expect(page.rows.length, lessThanOrEqualTo(250));
      before = page.before;
      rows.insertAll(0, page.rows);
    } while (before > 0);
    expect(
      rows.where((r) => r.note == null).map((r) => utf8.decode(r.payload)),
      List.generate(501, (i) => '$i'),
    );
  });
}
