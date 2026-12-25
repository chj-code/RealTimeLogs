import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/diagnostics/network_lab.dart';
import 'package:flutter_app_console/net_tools/query/net_time.dart';
import 'package:flutter_app_console/net_tools/query/registration_lookup.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/timeout_defaults.dart';
import 'package:flutter_test/flutter_test.dart';

class _LoopbackHttp extends HttpOverrides {}

class _Defaults extends TimeoutDefaults {
  _Defaults() : super(Directory.systemTemp);
  final values = <String, int?>{};
  @override
  int? read(String key) => values[key];
  @override
  Future<void> save(String key, int? milliseconds) async {
    values[key] = milliseconds;
  }
}

void main() {
  test('只保存各工具自己的毫秒值，损坏、越界及重置回退到初始值', () async {
    final folder = await Directory.systemTemp.createTemp('net-timeout-');
    addTearDown(() => folder.delete(recursive: true));
    final prefs = TimeoutDefaults(folder);
    NetNumber load(String name) {
      final field = NetNumber.time(
        '超时',
        '15',
        timeoutKey: name,
        defaults: TimeoutDefaults(folder),
      );
      addTearDown(field.dispose);
      return field;
    }

    await prefs.save('trace', 375);
    expect(load('trace').text, '0.375');
    expect(load('http').text, '15');
    await prefs.save('trace', 999999);
    expect(load('trace').text, '15');
    await File.fromUri(folder.uri.resolve('trace.ms')).writeAsString('oops');
    expect(load('trace').text, '15');
    await prefs.save('trace', null);
    expect(prefs.read('trace'), isNull);
  });

  testWidgets('手动输入仅对当前页面生效，菜单可保存或恢复默认值', (t) async {
    final store = _Defaults();
    final field = NetNumber.time(
      '阶段超时',
      '15',
      timeoutKey: 'trace',
      defaults: store,
    );
    addTearDown(field.dispose);
    await t.pumpWidget(
      MaterialApp(home: Scaffold(body: field.field(enabled: true))),
    );
    Future<void> pick(String text) async {
      await t.tap(find.byTooltip('选择阶段超时'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text(text));
      await t.pumpAndSettle();
      await t.tap(find.text(text));
      await t.pumpAndSettle();
    }

    await t.enterText(find.byType(TextField), '375ms');
    expect(store.values, isEmpty);
    await pick('将当前值设为默认超时');
    expect(store.read('trace'), 375);
    await t.enterText(find.byType(TextField), '0');
    await pick('将当前值设为默认超时');
    expect(store.read('trace'), 375);
    await pick('恢复初始值（15 秒）');
    expect(store.read('trace'), isNull);
    expect(field.text, '15');
  });

  test('注册查询超时后不再发起兜底请求', () async {
    final never = Completer<Map<String, dynamic>?>();
    var fallback = false;
    final service = RegistrationLookup(
      fetch: (_) => never.future,
      whois: (_) async {
        fallback = true;
        return (server: 'test', text: 'none');
      },
    );
    await expectLater(
      service.lookup('example.com', timeout: const Duration(milliseconds: 80)),
      throwsA(isA<TimeoutException>()),
    );
    expect(fallback, isFalse);
  });

  test(
    '慢响应服务会触发自定义 HTTP 授时和测速等待超时',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((_) {});
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      const wait = Duration(milliseconds: 150);
      final sample = await inspectTime(
        TimeSource.custom('$uri'),
        timeout: wait,
      ).timeout(const Duration(seconds: 3));
      expect(sample.best, isNull);
      expect(sample.log, contains('150 ms'));
      expect(sample.error, contains('超时'));
      await expectLater(
        SpeedTest.latency(uri, samples: 1, timeout: wait),
        throwsA(isA<TimeoutException>()),
      );
    }, _LoopbackHttp()),
  );

  test(
    '公网 IP 响应体停滞时按指定时限转到备用服务',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        if (request.uri.path == '/slow') {
          request.response.write('127.');
          await request.response.flush();
          return;
        }
        request.response.write('192.0.2.1');
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final sample = await PublicIp.lookup(
        timeout: const Duration(milliseconds: 250),
        services: ['$base/slow', '$base/next'],
      ).timeout(const Duration(seconds: 3));
      expect(paths, ['/slow', '/next']);
      expect(sample.ip, '192.0.2.1');
    }, _LoopbackHttp()),
  );

  test('连接对比的两次请求均使用小数秒时限', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    int hits = 0;
    server.listen((_) {
      hits++;
    });
    final rows = await compareConnections(
      Uri.parse('http://127.0.0.1:${server.port}'),
      NetProcesses(),
      proxy: null,
      timeout: const Duration(milliseconds: 250),
    ).timeout(const Duration(seconds: 4));
    expect(hits, 2);
    expect(rows.length, 2);
    expect(rows.every((r) => r.failed && r.facts['请求超时'] == '250 ms'), isTrue);
  }, skip: !(Platform.isMacOS || Platform.isWindows));

  testWidgets('链路表单的阶段超时真正控制首字节等待，独立于每跳超时', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1400, 950);
    addTearDown(t.view.reset);
    final book = ReportBook();
    addTearDown(book.dispose);
    late HttpServer server;
    int hits = 0;
    await t.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((_) {
        hits++;
      });
    });
    addTearDown(() => server.close(force: true));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportScope(book: book, child: const RequestTraceTool()),
        ),
      ),
    );
    Finder field(String label) => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == label,
    );
    await t.enterText(field('URL'), 'http://127.0.0.1:${server.port}');
    await t.enterText(field('阶段超时（秒）'), '0.25');
    await t.tap(find.text('节点追踪'));
    await t.pumpAndSettle();
    expect(find.text('探测设置'), findsNothing);
    final start = t.widget<NetButton>(find.widgetWithText(NetButton, '开始追踪'));
    await t.runAsync(() async {
      start.onPressed!();
      for (var i = 0; i < 120 && book.render().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    });
    await t.pumpAndSettle();
    expect(hits, 1);
    expect(book.render(), contains('阶段超时 250 ms'));
    expect(book.render(), contains('失败 · 超时'));
    expect(t.takeException(), isNull);
  });
}
