import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/diagnostic_report.dart';
import 'package:flutter_app_console/net_tools/http_chain.dart';
import 'package:flutter_app_console/net_tools/http_request.dart';
import 'package:flutter_app_console/net_tools/net_probes.dart';
import 'package:flutter_app_console/net_tools/net_system.dart';
import 'package:flutter_app_console/net_tools/net_ui.dart';
import 'package:flutter_app_console/net_tools/network_history.dart';
import 'package:flutter_app_console/net_tools/probe_attempt.dart';
import 'package:flutter_app_console/net_tools/probe_log.dart';
import 'package:flutter_app_console/net_tools/tools_query.dart';
import 'package:flutter_test/flutter_test.dart';

String cell(ProbeLog table, ProbeRow row, String column) =>
    row.cells[table.columns.indexWhere((c) => c.$1 == column)];

void main() {
  test('分段耗时只计算各自阶段，TLS、等待和 TTFB 不重复相加', () {
    final chain = HttpChain(
      ProbeRequest('https://example.test:8443/list?page=1'),
    );
    final t = HttpTiming()
      ..stage = '完成'
      ..dnsMs = 3
      ..connectMs = 8
      ..tlsMs = 15
      ..requestSentMs = 17
      ..firstByteMs = 28
      ..headersMs = 30
      ..totalMs = 43
      ..statusLine = 'HTTP/1.1 200 OK'
      ..bodyBytes = 23
      ..resolvedAddress = '192.0.2.4';
    chain.hops.add((uri: chain.request.uri, timing: t));
    chain.elapsedMs = 44;
    final log = HttpRequestLog();
    final row = log.capture(chain, 1, 1, const NetStatus.ok('HTTP 200')).single;
    for (final pair in {
      'DNS': 3,
      'TCP': 5,
      'TLS': 7,
      '请求写入': 2,
      '首字节等待': 11,
      'TTFB': 28,
      '响应头耗时': 2,
      '正文耗时': 13,
      '本跳耗时': 43,
      '本轮耗时': 44,
    }.entries) {
      expect(
        cell(log, row, pair.key),
        '${pair.value}.000 ms',
        reason: pair.key,
      );
    }
    expect(cell(log, row, '端口'), '8443');
    expect(cell(log, row, '已读正文 B'), '23');
  });

  test('本机同源重定向逐跳保留 URL、解析结果、连接端点及各跳的响应', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final r = request.response;
      if (request.uri.path == '/from') {
        r.statusCode = 302;
        r.headers.set('Location', '/to?q=2');
      } else {
        r.statusCode = 503;
        r.headers.set('Server-Timing', 'db;dur=2');
        r.write('preview-only');
      }
      await r.close();
    });
    final chain = HttpChain(
      ProbeRequest('http://127.0.0.1:${server.port}/from', follow: true),
    );
    final attempt = ProbeAttempt();
    const limit = Duration(seconds: 3);
    await attempt.run(limit, () => chain.run(attempt, limit, (_) {}));
    final log = HttpRequestLog();
    final rows = log.capture(chain, 2, 4, const NetStatus.warn('HTTP 503'));
    expect(rows.map((r) => r.state), [NetState.warn, NetState.error]);
    expect(cell(log, rows.first, '重定向地址'), '/to?q=2');
    expect(cell(log, rows.last, '请求地址'), endsWith('/to?q=2'));
    expect(cell(log, rows.last, 'Server-Timing'), 'db;dur=2');
    for (final r in rows) {
      expect(cell(log, r, '连接 IP'), '127.0.0.1');
      expect(cell(log, r, '本地端点'), startsWith('127.0.0.1:'));
      expect(cell(log, r, 'TLS'), '不适用');
      for (final column in ['DNS', 'TCP', '首字节等待', 'TTFB', '本跳耗时']) {
        expect(cell(log, r, column), endsWith(' ms'));
      }
    }
    expect(log.describe(rows.last), contains('preview-only'));
    expect(log.tsv(), isNot(contains('preview-only')));
    expect(chain.trace, isNot(contains('preview-only')));
  });

  for (final stop in [true, false]) {
    test('${stop ? "手动停止" : "超时"}保留已完成阶段与未完成阶段的实际用时', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final attempt = ProbeAttempt();
      final chain = HttpChain(
        ProbeRequest('http://127.0.0.1:${server.port}/slow'),
      );
      server.listen((request) {
        if (stop) attempt.cancel();
      });
      final limit = Duration(milliseconds: stop ? 3000 : 600);
      await expectLater(
        attempt.run(
          limit,
          () => chain.run(attempt, const Duration(seconds: 4), (_) {}),
        ),
        throwsA(stop ? isA<StateError>() : isA<TimeoutException>()),
      );
      final log = HttpRequestLog();
      final r = log
          .capture(
            chain,
            1,
            1,
            stop ? const NetStatus.warn('手动停止') : const NetStatus.error('检测超时'),
          )
          .single;
      expect(cell(log, r, '结果'), stop ? '已停止' : '超时');
      expect(cell(log, r, '阶段'), '等待响应首字节');
      expect(cell(log, r, '首字节等待'), '—');
      expect(cell(log, r, '中断阶段已用'), endsWith(' ms'));
      expect(cell(log, r, 'TCP'), endsWith(' ms'));
      expect(cell(log, r, '本轮耗时'), endsWith(' ms'));
      expect(cell(log, r, '已读正文 B'), '—');
    });
  }

  test('Ping 最近 500 条含原始回复，复制不会被多行回复拆错行', () {
    final log = PingLog();
    for (var i = 1; i <= 501; i++) {
      log.sample(
        i,
        DateTime.now(),
        'localhost',
        i == 501
            ? const PingResult(null, null, '请求超时\n没有回复')
            : const PingResult(1, 64, 'ok'),
        Stopwatch(),
        timeout: 200,
        interval: 500,
        size: 32,
      );
    }
    expect(log.rows.length, 500);
    expect(log.rows.first.state, NetState.timeout);
    expect(log.rows.last.cells.first, '#2');
    expect(log.tsv().split('\n'), hasLength(501));
    expect(log.describe(log.rows.first), contains('没有回复'));
  });

  testWidgets('独立日志窗口可编辑并跟踪请求，提交前仍需确认', (tester) async {
    final book = ReportBook();
    addTearDown(book.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showLogHttpTrace(
                context,
                {
                  'url': 'https://example.test/orders',
                  'method': 'POST',
                  'headers': {'Content-Type': 'application/json'},
                  'body': '{"quantity":2}',
                },
                book,
                null,
              ),
              child: const Text('跟踪链路'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('跟踪链路'));
    await tester.pumpAndSettle();
    expect(find.text('{"quantity":2}'), findsOneWidget);
    await tester.tap(find.text('应用到检查页'));
    await tester.pumpAndSettle();
    expect(find.text('https://example.test/orders'), findsOneWidget);
    expect(find.byType(HttpTool), findsOneWidget);
    await tester.tap(find.text('发送并跟踪'));
    await tester.pumpAndSettle();
    expect(find.text('确认发送 1 次 POST 请求？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('返回 App端日志'));
    await tester.pumpAndSettle();
    expect(find.byType(HttpTool), findsNothing);
    expect(book.titles, isEmpty);
  });

  testWidgets('HTTP 连跑两轮，逐行详情、表格复制、清除与独立的本地历史', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1120, 750);
    addTearDown(tester.view.reset);
    late Directory dir;
    late NetworkHistory history;
    late HttpServer server;
    var served = 0;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('probe-table');
      history = NetworkHistory(folder: dir);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final n = ++served;
        request.response.headers.set('X-Private-Test', 'local-header-$n');
        request.response.write('local-preview-$n');
        await request.response.close();
      });
    });
    final book = ReportBook(history: history);
    addTearDown(() async {
      await server.close(force: true);
      await history.idle;
      book.dispose();
      history.dispose();
      await dir.delete(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: ReportScope(book: book, child: const HttpTool()),
        ),
      ),
    );
    final fields = find.byType(TextField);
    final url = 'http://127.0.0.1:${server.port}/test?p=9';
    await tester.enterText(fields.first, url);
    await tester.enterText(fields.at(1), '2');
    await tester.enterText(fields.at(2), '0.25');
    final start = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '检查'),
    );
    final log = tester.widget<ProbeLogTable>(find.byType(ProbeLogTable)).log;
    await tester.runAsync(() async {
      start.onPressed!();
      for (var i = 0; i < 125 && log.rows.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await history.idle;
      await history.load();
    });
    await tester.pumpAndSettle();
    expect(log.rows, hasLength(2));
    expect(history.entries, hasLength(2));
    expect(book.render(), contains('首字节等待'));
    for (final record in history.entries) {
      expect(record.text, contains(url));
      expect(record.text, contains('TCP'));
      expect(record.text, isNot(contains('local-preview')));
      expect(record.text, isNot(contains('local-header')));
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byTooltip('复制表格'));
    await tester.pump();
    expect(copied, log.tsv());
    await tester.tap(find.text('1/2 · 1'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text,
      contains('local-preview-1'),
    );
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除'));
    await tester.pump();
    expect(log.rows, isEmpty);
    expect(history.entries, hasLength(2));
    expect(tester.takeException(), isNull);
  });
}
