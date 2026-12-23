import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/diagnostic_report.dart';
import 'package:flutter_app_console/net_tools/net_system.dart';
import 'package:flutter_app_console/net_tools/tools_bandwidth.dart';
import 'package:flutter_app_console/net_tools/tools_compare.dart';
import 'package:flutter_app_console/net_tools/tools_watch.dart';
import 'package:flutter_app_console/net_tools/net_ui.dart';
import 'package:flutter_app_console/net_tools/traffic_insights.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 1);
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
