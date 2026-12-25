import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/query/dns_client.dart';
import 'package:flutter_app_console/shared/mqtt_lite.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/net_tools/diagnostics/health_engine.dart';
import 'package:flutter_app_console/net_tools/diagnostics/tools_health.dart';
import 'package:flutter_app_console/shared/diagnostics/observations.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  test('监测计划支持域名、完整网址、指定 TCP 服务，拒绝无效配置', () {
    expect(
      parseTargets(
        'example.test\nhttp://localhost:1234/ok\ntcp://[::1]:123\nping://localhost',
      ).first.scheme,
      'https',
    );
    for (final text in [
      '',
      'tcp://localhost',
      'ftp://example.test',
      'https://a:b@server',
      'tcp://localhost:70000',
      'https://localhost\nhttps://localhost',
    ]) {
      expect(() => parseTargets(text), throwsFormatException);
    }
  });
  test('重复告警只触发一次，恢复单独记录，各对象独立', () {
    final ledger = HealthLedger(2);
    Observation result(String name, bool fail) =>
        Observation(DateTime.now(), name, fail ? '异常' : '成功', failed: fail);
    ledger.add([result('a', true), result('b', false)]);
    expect(ledger.alerts, isEmpty);
    ledger.add([result('a', true)]);
    ledger.add([result('a', true)]);
    expect(ledger.alerts.length, 1);
    ledger.add([result('a', false)]);
    expect(ledger.alerts.last, contains('恢复'));
  });
  test('本机服务可用性与 HTTP 错误响应分开判断', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      req.response.statusCode = req.uri.path == '/ok' ? 200 : 404;
      req.response.close();
    });
    try {
      final host = '127.0.0.1:${server.port}';
      final run = HealthRun();
      final result = await run.check(
        parseTargets('http://$host/ok\nhttp://$host/bad\ntcp://$host'),
        const Duration(seconds: 3),
        dual: false,
      );
      expect(result.length, 3);
      expect(result.where((r) => r.failed).single.status, contains('404'));
      expect(result.first.facts['目标 IP'], '127.0.0.1');
      expect(result.first.bars, isNotEmpty);
    } finally {
      await server.close(force: true);
    }
  });
  testWidgets('体检面板在窄窗口可使用', (tester) async {
    tester.view.physicalSize = const Size(600, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: HealthTool())),
    );
    await tester.pumpAndSettle();
    expect(find.text('一键体检'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('加密解析端点限制协议和端口，拒绝附带凭据', () {
    expect(
      DnsClient.encryptedServer('https://resolver.test/dns-query')?.scheme,
      'https',
    );
    expect(DnsClient.encryptedServer('tls://resolver.test:853')?.port, 853);
    for (final name in [
      'http://example.com',
      'tls://a:b@host',
      'tls://host/path',
      'not-a-server',
    ]) {
      expect(DnsClient.encryptedServer(name), isNull);
    }
  });
  test('使用当前连接测量 TCP、连接确认、消息确认和心跳，不额外建连', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final metrics = <String, double>{};
    final client = MqttLiteClient(
      host: '127.0.0.1',
      port: server.port,
      clientId: 'test',
      keepAlive: 1,
      onMetric: (k, v) => metrics[k] = v,
    );
    final ready = client.connect();
    final peer = await server.first;
    try {
      peer.listen((packet) {
        if (packet.first == 0x10) peer.add([32, 2, 0, 0]);
        if (packet.first == 0xC0) peer.add([208, 0]);
        if (packet.first == 0x82) peer.add([144, 3, packet[2], packet[3], 0]);
      }, onError: (Object e) {});
      await ready;
      await client.subscribe('test');
      for (int i = 0; i < 30 && !metrics.containsKey('心跳'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(metrics.keys, containsAll(['TCP', 'CONNACK', '心跳', 'SUBACK']));
      expect(metrics.values.every((v) => v >= 0), isTrue);
    } finally {
      client.dispose();
      peer.destroy();
      await server.close();
    }
  });

  test(
    'WebSocket 体检完成握手后关闭，不发布业务消息',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      server.transform(WebSocketTransformer()).listen((s) {
        sockets.add(s);
        s.listen((_) => fail('unexpected application data'));
      });
      try {
        final rows = await HealthRun().check(
          parseTargets('ws://127.0.0.1:${server.port}/socket'),
          const Duration(seconds: 3),
          dual: true,
        );
        expect(rows.single.failed, isFalse, reason: rows.single.detail);
        expect(rows.single.metrics['握手总耗时 ms'], isNotNull);
      } finally {
        for (final s in sockets) {
          await s.close();
        }
        await server.close(force: true);
      }
    }, _LoopbackHttp()),
  );
  test(
    '空闲与负载采样共用本机 HTTP 连接，测速结束后可释放',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final ports = <int>{};
      server.listen((req) {
        ports.add(req.connectionInfo!.remotePort);
        req.response.statusCode = 200;
        req.response.close();
      });
      final client = HttpClient();
      try {
        final uri = Uri.parse('http://127.0.0.1:${server.port}/latency');
        for (final i in [3, 1, 1]) {
          expect(
            await SpeedTest.latency(uri, samples: i, sharedClient: client),
            greaterThanOrEqualTo(0),
          );
        }
        expect(ports, hasLength(1));
      } finally {
        client.close(force: true);
        await server.close(force: true);
      }
    }, _LoopbackHttp()),
  );
}
