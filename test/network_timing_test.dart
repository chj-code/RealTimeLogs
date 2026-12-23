import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/http_chain.dart';
import 'package:flutter_app_console/net_tools/http_request.dart';
import 'package:flutter_app_console/net_tools/net_probes.dart';
import 'package:flutter_app_console/net_tools/net_ui.dart';
import 'package:flutter_app_console/net_tools/probe_log.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('各阶段参考区间包含边界，累计首字节独立判断', () {
    for (final kind in TimingKind.values) {
      expect(kind.grade(kind.good.toDouble()), '正常');
      expect(kind.grade(kind.good + 0.01), '偏慢');
      expect(kind.grade(kind.slow.toDouble()), '偏慢');
      expect(kind.grade(kind.slow + 0.01), '很慢');
    }
    expect(TimingKind.ttfb.grade(800), '正常');
    expect(TimingKind.ttfb.grade(1800), '偏慢');
    expect(TimingKind.dns.grade(800), '很慢');
  });
  test('手动停止保留原始记录并排除未完成的测量', () {
    final row = ProbeRow(NetState.warn, const [
      TimingValue(TimingKind.dns, 123),
    ], interrupted: true);
    expect(row.cells.single, '123.000 ms');
    expect(row.sample(0), isNull);
  });
  for (final dark in [false, true]) {
    testWidgets('耗时趋势保留真实零值，显示断点、峰谷、P95，支持实时刷新和切换指标 dark=$dark', (
      tester,
    ) async {
      final log = ProbeLog(const [
        ('序号', 84),
        ('状态', 96),
        ('DNS', 106),
        ('TLS', 106),
      ]);
      void add(int i, double? ms, {bool failed = false}) => log.prepend([
        ProbeRow(failed ? NetState.timeout : NetState.ok, [
          '#$i',
          failed ? '超时' : '成功',
          TimingValue(TimingKind.dns, ms),
          const TimingValue(TimingKind.tls, null, empty: '不适用'),
        ]),
      ]);
      add(1, 0);
      add(2, 2000, failed: true);
      add(3, 120);
      add(4, 180);
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? ShellTheme.dark() : ShellTheme.light(),
          home: Scaffold(body: ProbeLogTable(log, title: '采样')),
        ),
      );
      final context = tester.element(find.byType(ProbeLogTable));
      for (final ms in [0.0, 120.0, 180.0]) {
        expect(
          tester.widget<Text>(find.text(logMs(ms))).style?.color,
          TimingKind.dns.color(context, ms),
        );
      }
      expect(log.tsv(), contains('2000.000 ms'));
      await tester.tap(find.byTooltip('耗时颜色说明'));
      await tester.pumpAndSettle();
      expect(find.text('正常 ≤ 50'), findsOneWidget);
      expect(find.text('很慢 > 150'), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('耗时趋势'));
      await tester.pumpAndSettle();
      expect(tester.widget<LatencyChart>(find.byType(LatencyChart)).samples, [
        0,
        null,
        120,
        180,
      ]);
      expect(find.text('有效 3 / 4'), findsOneWidget);
      expect(find.textContaining('最高出现在 #4'), findsOneWidget);
      expect(find.textContaining('P95  180 ms'), findsOneWidget);
      add(5, 350);
      await tester.pumpAndSettle();
      expect(find.textContaining('最高出现在 #5'), findsOneWidget);
      await tester.tap(find.byType(LatencyChart));
      await tester.pumpAndSettle();
      expect(find.textContaining('120 ms · 偏慢'), findsOneWidget);
      await tester.tap(find.byType(NetDropdown<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TLS').last);
      await tester.pumpAndSettle();
      expect(find.text('该指标暂无有效耗时'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('HTTP 重定向按跳显示，每轮耗时只取一次，详情不重复统计累计指标', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(540, 440);
    addTearDown(tester.view.reset);
    final log = HttpRequestLog();
    for (final round in [1, 2]) {
      final chain = HttpChain(ProbeRequest('https://example.test/'))
        ..elapsedMs = round * 100.0;
      for (final hop in [1, 2]) {
        final t = HttpTiming()
          ..dnsMs = round * hop.toDouble()
          ..connectMs = 10
          ..tlsMs = 15
          ..requestSentMs = 16
          ..firstByteMs = 30
          ..headersMs = 31
          ..totalMs = 40
          ..statusLine = hop == 1 ? 'HTTP/1.1 302 Found' : 'HTTP/1.1 200 OK';
        chain.hops.add((uri: chain.request.uri, timing: t));
      }
      log.capture(chain, round, 2, const NetStatus.ok('HTTP 200'));
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: 'HTTP')),
      ),
    );
    await tester.tap(find.text('2/2 · 1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最长阶段为首字节等待'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    await tester.tap(find.text('耗时趋势'));
    await tester.pumpAndSettle();
    expect(tester.widget<LatencyChart>(find.byType(LatencyChart)).samples, [
      1,
      2,
    ]);
    await tester.tap(find.byType(NetDropdown<int>));
    await tester.pumpAndSettle();
    final option = find.widgetWithText(DropdownMenuItem<int>, '本轮耗时');
    await tester.scrollUntilVisible(
      option,
      100,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: option, matching: find.text('本轮耗时')));
    await tester.pumpAndSettle();
    expect(tester.widget<LatencyChart>(find.byType(LatencyChart)).samples, [
      100,
      200,
    ]);
    expect(tester.takeException(), isNull);
  });
}
