import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/core/probe_attempt.dart';
import 'package:flutter_app_console/net_tools/http/http_chain.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/http/http_tool.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

String cell(ProbeLog table, ProbeRow row, String column) =>
    row.cells[table.columns.indexWhere((c) => c.$1 == column)];

void main() {
  testWidgets('日志列宽三档同步调整表头和内容，保留横向位置与原始值', (tester) async {
    const url = 'https://example.test/very/long/path?query=complete';
    final log =
        ProbeLog(const [
          ('轮次', 80),
          ('结果', 90),
          ('请求地址', 270),
          ('DNS', 100),
          ('详情', 760),
        ])..prepend([
          ProbeRow(NetState.ok, [
            '#1',
            '成功',
            url,
            TimingValue(TimingKind.dns, 8),
            '回复',
          ]),
        ]);
    addTearDown(log.dispose);
    final original = log.tsv();
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 300);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProbeLogTable(log, title: 'HTTP 请求日志', onClear: () {}),
        ),
      ),
    );

    double x(String text) => tester.getTopLeft(find.text(text)).dx;
    double columnWidth() {
      expect(x('请求地址'), closeTo(x(url), 0.01));
      expect(x('DNS'), closeTo(x('8.000 ms'), 0.01));
      return x('DNS') - x('请求地址');
    }

    Future<void> select(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    final normal = columnWidth();
    expect(normal, 270);
    final scroll = tester
        .widget<SingleChildScrollView>(
          find.byWidgetPredicate(
            (w) =>
                w is SingleChildScrollView &&
                w.scrollDirection == Axis.horizontal,
          ),
        )
        .controller!;
    scroll.jumpTo(180);
    await tester.pump();
    await select('紧凑');
    expect(columnWidth(), lessThan(normal));
    expect(scroll.offset, closeTo(180 * columnWidth() / normal, 0.01));
    await select('宽松');
    expect(columnWidth(), greaterThan(normal));
    expect(scroll.offset, closeTo(180 * columnWidth() / normal, 0.01));
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    await select('适中');
    expect(columnWidth(), normal);
    expect(scroll.offset, scroll.position.maxScrollExtent);

    tester.view.physicalSize = const Size(320, 300);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('表格列宽 · 适中'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(InkWell, '紧凑').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(columnWidth(), lessThan(normal));
    expect(find.byTooltip('表格列宽 · 紧凑'), findsOneWidget);
    expect(find.byTooltip('复制表格'), findsOneWidget);
    expect(log.tsv(), original);
  });

  for (final dark in [false, true]) {
    testWidgets('逐行详情对齐字段、保留重复响应头和 JSON 原文 dark=$dark', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = dark
          ? const Size(420, 370)
          : const Size(1000, 760);
      addTearDown(tester.view.reset);
      const raw = '{"id":90071992547409931234,"data":[{"ok":true}],"id":1.00}';
      final chain = HttpChain(ProbeRequest('https://example.test/path'))
        ..elapsedMs = 10;
      final timing = HttpTiming()
        ..headers.addAll([
          'X-Test: https://example.test:8443/',
          'X-Test: second',
        ])
        ..statusLine = 'HTTP/1.1 200 OK'
        ..totalMs = 10
        ..bodyPreview = raw;
      chain.hops.add((uri: chain.request.uri, timing: timing));
      final log = HttpRequestLog();
      addTearDown(log.dispose);
      final row = log
          .capture(chain, 1, 1, const NetStatus.ok('HTTP 200'))
          .single;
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
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? ThemeData.dark() : ThemeData.light(),
          home: Scaffold(body: ProbeLogTable(log, title: 'HTTP 请求日志')),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tap('1/1 · 1');
      final dialog = find.byType(Dialog);
      Finder value(String s) =>
          find.descendant(of: dialog, matching: find.text(s));
      expect(
        tester.getTopLeft(value('HTTP 200')).dx,
        tester.getTopLeft(value('https://example.test/path')).dx,
      );
      await tap('响应体');
      final span = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .textSpan!;
      expect(span.toPlainText(), contains('\n  "id": 90071992547409931234,'));
      expect(span.toPlainText(), contains('"id": 1.00'));
      expect(span.children!.where((s) => s.style?.color != null), isNotEmpty);
      await tap('查看原文');
      expect(find.text(raw), findsOneWidget);
      await tap('格式化 JSON');
      await tester.tap(find.byTooltip('复制响应体原文'));
      await tester.pumpAndSettle();
      expect(copied, raw);
      await tap('响应头');
      expect(value('X-Test'), findsNWidgets(2));
      expect(value('https://example.test:8443/'), findsOneWidget);
      expect(value('second'), findsOneWidget);
      await tap('链路详情');
      expect(find.textContaining('以下时间从当前一跳开始累计'), findsOneWidget);
      await tester.tap(find.byTooltip('复制详情'));
      await tester.pumpAndSettle();
      expect(copied, log.describe(row));
      expect(copied, endsWith(raw));
      expect(log.tsv(), isNot(contains(raw)));
      await tap('关闭');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('普通采样详情按内容收紧，字段和附加记录可展示 JSON', (tester) async {
    final log = ProbeLog(const [('序号', 80), ('结果', 92), ('回复', 220)])
      ..prepend([
        ProbeRow(NetState.ok, ['#1', '成功', '{"ok":true}']),
        ProbeRow(NetState.ok, [
          '#2',
          '成功',
          '完成',
        ], detail: '检测结束\n[{"name":"A  B"}]\n地址    127.0.0.1'),
      ]);
    addTearDown(log.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: '网络监测日志')),
      ),
    );
    await tester.tap(find.text('#1'));
    await tester.pumpAndSettle();
    expect(find.byType(TabBar), findsNothing);
    expect(find.text('{\n  "ok": true\n}'), findsOneWidget);
    expect(tester.getTopLeft(find.text('关闭')).dy, greaterThan(100));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('#2'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('补充信息'));
    await tester.pumpAndSettle();
    expect(find.textContaining('"name": "A  B"'), findsOneWidget);
    expect(find.text('127.0.0.1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('不完整的 JSON 预览原样展示', (tester) async {
    const raw = '{"data":[{"id":1},';
    final log = ProbeLog(const [('轮次', 90), ('结果', 100)])
      ..prepend([
        ProbeRow(NetState.ok, ['#1', '成功'], bodyPreview: raw),
      ]);
    addTearDown(log.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: 'HTTP 请求日志')),
      ),
    );
    await tester.tap(find.text('#1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('响应体'));
    await tester.pumpAndSettle();
    expect(find.text(raw), findsOneWidget);
    expect(find.text('查看原文'), findsNothing);
  });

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
      // 服务端收到请求时，客户端的 flush 可能还没返回（Windows 上常见），
      // 要等客户端进入「等待响应首字节」再停止。
      final waiting = Completer<void>();
      server.listen((request) async {
        await waiting.future;
        if (stop) attempt.cancel();
      });
      final limit = Duration(milliseconds: stop ? 3000 : 600);
      await expectLater(
        attempt.run(
          limit,
          () => chain.run(attempt, const Duration(seconds: 4), (t) {
            if (t.stage == '等待响应首字节' && !waiting.isCompleted) {
              waiting.complete();
            }
          }),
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

  testWidgets('HTTP 连跑两轮，切换模式后保留链路、逐行详情、表格复制、清除与独立的本地历史', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1360, 840);
    addTearDown(tester.view.reset);
    late Directory dir;
    late NetworkHistory history;
    late HttpServer server;
    var served = 0;
    late Completer<void> received, release;
    await tester.runAsync(() async {
      received = Completer<void>();
      release = Completer<void>();
      dir = await Directory.systemTemp.createTemp('probe-table');
      history = NetworkHistory(folder: dir);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final n = ++served;
        if (n == 1) {
          received.complete();
          await release.future;
        }
        request.response.headers.set('X-Private-Test', 'local-header-$n');
        request.response.write('local-preview-$n');
        await request.response.close();
      });
    });
    final reports = NetworkReports(history: history);
    final book = reports.book;
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
      await history.idle;
      reports.dispose();
      await dir.delete(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(body: NetToolsPage(active: true, reports: reports)),
      ),
    );
    await tester.tap(find.text('HTTP 诊断'));
    await tester.pumpAndSettle();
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
      await received.future.timeout(const Duration(seconds: 5));
    });
    await tester.pump();
    await tester.pump();
    expect(find.byTooltip('正在运行 · HTTP 跟踪'), findsOneWidget);
    await tester.tap(find.text('请求链路追踪'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      url,
    );
    expect(find.text('开始追踪'), findsOneWidget);
    await tester.runAsync(() async {
      release.complete();
      for (var i = 0; i < 125 && log.rows.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await history.idle;
      await history.load();
    });
    await tester.pumpAndSettle();
    expect(served, 2);
    expect(find.byTooltip('正在运行 · HTTP 跟踪'), findsNothing);
    await tester.tap(find.text('HTTP 跟踪'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ProbeLogTable>(find.byType(ProbeLogTable)).log,
      same(log),
    );
    await tester.tap(find.text('链路详情'));
    await tester.pumpAndSettle();
    expect(find.text('HTTP / TLS 链路详情'), findsOneWidget);
    await tester.tap(find.text('关闭'));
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
    await tester.tap(find.text('响应体'));
    await tester.pumpAndSettle();
    expect(find.text('local-preview-1'), findsOneWidget);
    expect(find.text('查看原文'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除'));
    await tester.pump();
    expect(log.rows, isEmpty);
    expect(history.entries, hasLength(2));
    expect(tester.takeException(), isNull);
  });
}
