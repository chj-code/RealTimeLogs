import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/connectivity/tools_watch.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/history/diagnostic_report.dart';
import 'package:flutter_app_console/net_tools/http/tools_compare.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/net_tools/query/tools_bandwidth.dart';
import 'package:flutter_app_console/protocol_tools/mqtt/traffic_insights.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/app_toast.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
  test('监测记录实际目标，超时保留地址，解析失败不会沿用旧 IP', () {
    final history = LinkHistory(3, host: 'service.test');
    const first = PingResult(2, 64, 'ok', targetIp: '192.0.2.1');
    const timeout = PingResult(null, null, '请求超时', targetIp: '192.0.2.1');
    const unresolved = PingResult(null, null, '域名解析失败');
    const changed = PingResult(4, 60, 'ok', targetIp: '2001:db8::2');
    history.add(now, first);
    history.add(now, timeout);
    expect(history.ipLabel, '192.0.2.1');
    history.add(now, unresolved);
    expect(history.diagnosis, contains('未执行 Ping'));
    expect(history.ipLabel, '未解析');
    history.add(now, changed);
    history.add(now, changed);
    expect(history.ipLabel, '2001:db8::2');
    expect(
      history.events.where((s) => s.contains('目标 IP 变更')).single,
      contains('192.0.2.1 → 2001:db8::2'),
    );
    expect(history.interruptions, 0);
    final direct = LinkHistory(3, host: '192.0.2.1')..add(now, first);
    expect(direct.events, isEmpty);
  });

  testWidgets('网络监测使用本机域名，概览、采样、报告和历史保留同一 IP', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1120, 820);
    addTearDown(tester.view.reset);
    late Directory dir;
    late NetworkHistory history;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('fac-link');
      history = NetworkHistory(folder: dir);
    });
    final book = ReportBook(history: history);
    addTearDown(() async {
      await history.idle;
      book.dispose();
      history.dispose();
      await dir.delete(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportScope(book: book, child: const StabilityTool()),
        ),
      ),
    );
    final fields = find.byType(TextField);
    await tester.enterText(fields.first, 'localhost');
    await tester.enterText(fields.at(4), '1');
    final start = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '开始监测'),
    );
    await tester.runAsync(() async {
      start.onPressed!();
      for (var i = 0; i < 100 && book.render().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await history.idle;
      await history.load();
    });
    await tester.pumpAndSettle();
    final table = tester.widget<ProbeLogTable>(find.byType(ProbeLogTable));
    final log = table.log;
    final ip =
        log.rows.single.cells[log.columns.indexWhere((e) => e.$1 == '目标 IP')];
    expect(InternetAddress.tryParse(ip)?.isLoopback, isTrue);
    expect(
      tester
          .widgetList<NetStat>(find.byType(NetStat))
          .singleWhere((s) => s.label == '目标 IP')
          .value,
      ip,
    );
    expect(book.render(), contains('localhost · 目标 IP $ip'));
    expect(log.tsv(), contains('localhost\t$ip\t'));
    expect(history.entries.single.text, contains('localhost\t$ip\t'));
    final data = log.rows.single;
    expect(log.describe(data), contains('结束时间'));
    expect(data.detail, contains('系统解析'));
    expect(data.detail, contains('命令输出'));
    final row = find.descendant(
      of: find.byType(ProbeLogTable),
      matching: find.text('#1'),
    );
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(Tab, '采样详情'));
    await tester.pumpAndSettle();
    expect(find.text('本轮判断'), findsOneWidget);
    expect(find.text('系统解析'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(history.entries.single.text, contains('采样详情'));
    final point = history.entries.single.samples.single;
    expect(point.values['DNS']?.ms, isNotNull);
    expect(point.values['命令耗时']?.ms, isNotNull);
    expect(
      point.values['执行耗时']!.ms!,
      greaterThanOrEqualTo(point.values['命令耗时']!.ms!),
    );
    expect(tester.takeException(), isNull);
  });

  test('连续丢包达到阈值才记为中断，恢复和再次中断单独累计', () {
    final history = LinkHistory(2);
    const lost = PingResult(null, null, 'timeout');
    const ok = PingResult(1.5, 64, 'ok');
    for (final (i, result) in [
      lost,
      ok,
      lost,
      lost,
      lost,
      ok,
      lost,
      lost,
    ].indexed) {
      history.add(now.add(Duration(seconds: i)), result);
    }
    expect(history.offline, isTrue);
    expect(history.interruptions, 2);
    expect(history.recoveredTime.inSeconds, 3);
    expect(
      history.unavailable(now.add(const Duration(seconds: 9))).inSeconds,
      6,
    );
    expect(history.latency.lost, 6);
    expect(history.events.join(), contains('恢复响应'));
    for (var i = 0; i < 300; i++) {
      history.log(now, 'tick');
    }
    expect(history.events.length, 200);
  });
  test('证书临界天数、过期、未生效和不受信任', () {
    NetState state(int days, {bool trusted = true, int begin = -1}) =>
        certificateStatus(
          start: now.add(Duration(days: begin)),
          expiry: now.add(Duration(days: days)),
          now: now,
          days: 30,
          trusted: trusted,
        ).state;
    expect(state(31), NetState.ok);
    expect(state(30), NetState.warn);
    expect(state(0), NetState.error);
    expect(state(90, begin: 1), NetState.error);
    expect(state(90, trusted: false), NetState.error);
    expect(parseEndpoint('host.test:8443').port, 8443);
    expect(
      () => parseEndpoint('http://localhost', tlsOnly: true),
      throwsFormatException,
    );
    expect(
      () => parseEndpoint('https://user:pass@host.test'),
      throwsFormatException,
    );
    expect(() => parseEndpoint(''), throwsFormatException);
  });

  testWidgets('网址对比增删环境、拦截重复网址，六个环境并行检测并写入报告', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(750, 650);
    addTearDown(tester.view.reset);
    final book = ReportBook();
    addTearDown(book.dispose);
    late HttpServer server;
    final requests = <HttpRequest>[];
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(requests.add);
    });
    addTearDown(() => server.close(force: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        builder: AppToast.builder,
        home: Scaffold(
          body: ReportScope(book: book, child: const CompareTool()),
        ),
      ),
    );
    final fields = find.byType(NetField);
    final add = find.widgetWithText(NetButton, '添加环境');
    final start = find.widgetWithText(NetButton, '开始对比');
    String url(int i) => 'http://127.0.0.1:${server.port}/$i';
    Future<void> enter(int i, String value) async {
      final input = find.descendant(
        of: fields.at(i),
        matching: find.byType(TextField),
      );
      await tester.ensureVisible(input);
      await tester.enterText(input, value);
    }

    expect(fields, findsNWidgets(2));
    expect(find.byTooltip('移除环境 A'), findsNothing);
    for (var i = 2; i < 6; i++) {
      await tester.tap(add);
      await tester.pumpAndSettle();
    }
    expect(fields, findsNWidgets(6));
    expect(tester.widget<NetButton>(add).onPressed, isNull);
    for (var i = 0; i < 6; i++) {
      await enter(i, url(i));
    }
    await enter(5, url(2));
    await tester.tap(start);
    await tester.pump();
    expect(find.textContaining('环境 F 与环境 C'), findsOneWidget);
    expect(requests, isEmpty);
    await enter(5, url(5));
    final begin = tester.widget<NetButton>(start).onPressed!;
    await tester.runAsync(() async {
      begin();
      for (var i = 0; i < 100 && requests.length < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    expect(requests, hasLength(6));
    expect(find.text('已返回 0/6'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(
              of: find.byTooltip('移除环境 C'),
              matching: find.byType(IconButton),
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.runAsync(() async {
      for (final request in requests) {
        request.response.statusCode = request.uri.path == '/5' ? 503 : 204;
        await request.response.close();
      }
      for (var i = 0; i < 100 && book.render().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('1 个环境异常'), findsOneWidget);
    expect(book.render(), contains('环境 F\n目标  ${url(5)}'));
    expect(book.render(), contains('503'));
    final metric = find.text('结果');
    final x = tester.getTopLeft(metric).dx;
    final scroll = tester
        .widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .singleWhere((v) => v.scrollDirection == Axis.horizontal);
    scroll.controller!.jumpTo(scroll.controller!.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(metric).dx, closeTo(x, 1));
    await tester.tap(find.byTooltip('移除环境 C'));
    await tester.pumpAndSettle();
    expect(fields, findsNWidgets(5));
    expect(tester.widget<NetField>(fields.at(2)).controller.text, url(3));
    expect(tester.widget<NetButton>(add).onPressed, isNotNull);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  test('本机环境对比保留成功与失败结果，支持停止', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = Completer<void>();
    server.listen((req) async {
      expect(req.method, 'HEAD');
      if (req.uri.path == '/wait') {
        seen.complete();
        return;
      }
      req.response.statusCode = req.uri.path == '/ok' ? 204 : 503;
      await req.response.close();
    });
    EndpointResult result(String path) =>
        EndpointResult(parseEndpoint('http://127.0.0.1:${server.port}/$path'));
    final a = result('ok'), b = result('fail'), c = result('wait');
    const timeout = Duration(seconds: 3);
    await Future.wait([a.run(timeout), b.run(timeout)]);
    expect(a.warning, isFalse);
    expect(a.rows()['结果'], contains('204'));
    expect(b.warning, isTrue);
    expect(b.rows()['解析地址'], '127.0.0.1');
    final pending = c.run(timeout);
    await seen.future.timeout(timeout);
    c.attempt.cancel();
    await pending.timeout(const Duration(seconds: 1));
    expect(c.error, isNotNull);
  });

  test('MQTT 按主题汇总方向、载荷和最近一分钟频率', () {
    final data = TrafficSnapshot(now)
      ..add('a', now, false, 4)
      ..add('a', now.subtract(const Duration(seconds: 60)), true, 5)
      ..add('b', now, true, 10);
    expect(data.total.count, 3);
    expect(data.total.bytes, 19);
    expect(data.total.recent, 2);
    expect(data.sorted.first.key, 'a');
    expect(data.byTopic['a']!.txBytes, 5);
    expect(data.report, contains('15 B'));
  });

  test('带宽换算区分比特、十进制及二进制，拒绝无效输入', () {
    final transfer = TransferEstimate(100e6, 1e9, 100);
    expect(transfer.effective, 12.5e6);
    expect(transfer.seconds, 80);
    expect(transfer.duration, '1 分 20 秒');
    expect(TransferEstimate(8388608, 1048576, 50).seconds, 2);
    expect(() => TransferEstimate(0, 10, 50), throwsFormatException);
    expect(() => TransferEstimate(1, 10, double.nan), throwsFormatException);
  });

  testWidgets('带宽换算实时更新并在输入无效时禁用复制', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: BandwidthTool())),
    );
    expect(find.text('1 分 20 秒'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '50');
    await tester.pump();
    expect(find.text('2 分 40 秒'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '0');
    await tester.pump();
    expect(find.text('2 分 40 秒'), findsNothing);
    expect(tester.widget<NetButton>(find.byType(NetButton)).onPressed, isNull);
  });

  testWidgets('JSON 数组按层展开与收起', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: JsonBranch(
            label: 'root',
            value: {
              'items': [123],
            },
          ),
        ),
      ),
    );
    expect(find.textContaining('123'), findsNothing);
    await tester.tap(find.text('items'));
    await tester.pump();
    expect(find.textContaining('123'), findsOneWidget);
    await tester.tap(find.text('items'));
    await tester.pump();
    expect(find.textContaining('123'), findsNothing);
  });

  testWidgets('报告分项更新、取消勾选和清空后预览同步', (tester) async {
    final book = ReportBook()
      ..record('Ping', '旧结果')
      ..record('DNS', 'example.test')
      ..record('Ping', '新结果');
    addTearDown(book.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DiagnosticReportTool(book: book)),
      ),
    );
    expect(book.render(), isNot(contains('旧结果')));
    await tester.tap(find.text('DNS'));
    await tester.pump();
    expect(book.render(), isNot(contains('example.test')));
    expect(book.render(), contains('新结果'));
    await tester.tap(find.text('清空报告'));
    await tester.pump();
    expect(book.render(), isEmpty);
  });
}
