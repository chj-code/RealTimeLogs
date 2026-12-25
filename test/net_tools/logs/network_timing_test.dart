import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/http/http_chain.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('网络指标有无问号均等高，换行和字体放大后数值仍对齐', (tester) async {
    const ip = '2001:db8:1234:5678:abcd:abcd:abcd:1234';
    for (final (width, scale, theme) in [
      (760.0, 1.0, ShellTheme.light()),
      (248.0, 1.35, ShellTheme.dark()),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: SizedBox(
                width: width,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    const NetStat('监测时长', '00:03:42'),
                    const NetStat('目标 IP', ip, help: '实际连接地址'),
                    NetStat.timed('最近', const TimingValue(TimingKind.rtt, 12)),
                    const NetStat('丢包率', '—'),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final cards = find.byType(NetStat);
      final heights = <double>{};
      final offsets = <double>{};
      for (var i = 0; i < 4; i++) {
        final card = cards.at(i);
        heights.add(tester.getSize(card).height);
        final value = tester.widget<NetStat>(card).value;
        offsets.add(
          tester.getTopLeft(find.text(value)).dy - tester.getTopLeft(card).dy,
        );
      }
      expect(heights, hasLength(1));
      expect(offsets, hasLength(1));
      expect(find.byIcon(Icons.help_outline), findsNWidgets(2));
      if (width < 300) expect(find.byTooltip(ip), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    await tester.tap(find.byIcon(Icons.help_outline).first);
    await tester.pumpAndSettle();
    expect(find.text('实际连接地址'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.help_outline).last);
    await tester.pumpAndSettle();
    expect(find.text('耗时参考范围（毫秒）'), findsOneWidget);
  });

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
  test('HTTP 503 和 504 的响应可计时，超时只保留完成的阶段', () {
    final log = HttpRequestLog();
    final uri = ProbeRequest('https://example.test/api');
    int column(String key) => log.columns.indexWhere((c) => c.$1 == key);
    for (final code in [503, 504]) {
      final chain = HttpChain(uri)..elapsedMs = 120;
      chain.hops.add((
        uri: uri.uri,
        timing: HttpTiming()
          ..dnsMs = 2
          ..connectMs = 12
          ..tlsMs = 25
          ..requestSentMs = 30
          ..firstByteMs = 95
          ..headersMs = 95
          ..totalMs = 114
          ..statusLine = 'HTTP/1.1 $code Error',
      ));
      final row = log.capture(chain, 1, 1, NetStatus.warn('HTTP $code')).single;
      expect(row.failed, isTrue);
      expect(row.sample(column('首字节等待')), 65);
      expect(row.sample(column('响应头耗时')), 0);
      expect(row.sample(column('正文耗时')), 19);
      expect(row.sample(column('本轮耗时')), 120);
    }
    final partial = HttpChain(uri)
      ..elapsedMs = 160
      ..interruptedMs = 160;
    partial.hops.add((
      uri: uri.uri,
      timing: HttpTiming()
        ..dnsMs = 2
        ..connectMs = 12
        ..tlsMs = 25
        ..requestSentMs = 30
        ..stage = '等待响应首字节',
    ));
    final row = log
        .capture(partial, 1, 1, const NetStatus.error('检测超时'))
        .single;
    expect(row.sample(column('请求写入')), 5);
    expect(row.sample(column('首字节等待')), isNull);
    expect(row.sample(column('本跳耗时')), isNull);
    expect(row.sample(column('本轮耗时')), isNull);
    expect(row.sample(column('中断阶段已用')), 130);
  });

  testWidgets('首组缺测时优先显示有数据的对象，收发指标可切换，空表追加首条记录后可画图', (tester) async {
    final log = ProbeLog(const [
      ('序号', 84),
      ('结果', 96),
      ('TLS', 106),
      ('请求写入', 106),
      ('首字节等待', 106),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: '响应')),
      ),
    );
    ProbeRow point(String name, int n, double? write, double? wait) =>
        ProbeRow(NetState.ok, [
          '#$n',
          '完成',
          const TimingValue(TimingKind.tls, null, empty: '不适用'),
          TimingValue(TimingKind.write, write),
          TimingValue(TimingKind.wait, wait),
        ], series: name);
    log.prepend([point('甲', 2, 0, null), point('甲', 1, 2, null)]);
    log.prepend([point('乙', 1, null, 3)]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('耗时趋势'));
    await tester.pumpAndSettle();
    List<double?> values() =>
        tester.widget<LatencyChart>(find.byType(LatencyChart)).samples;
    expect(values(), [2, 0]);
    await tester.tap(find.byType(NetDropdown<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('首字节等待').last);
    await tester.pumpAndSettle();
    expect(values(), [3]);
    expect(find.textContaining('1 个有效点'), findsOneWidget);
    log.prepend([point('乙', 2, null, 8)]);
    await tester.pumpAndSettle();
    expect(values(), [3, 8]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('最新一行无计时列不影响旧数据，过滤异常数字', (tester) async {
    final log = ProbeLog(const [('序号', 84), ('结果', 96), ('总耗时', 106)]);
    log.prepend([
      ProbeRow(NetState.error, ['#4', '失败', '—']),
      for (final ms in [double.nan, -1.0, 12.5])
        ProbeRow(NetState.ok, ['#1', '完成', TimingValue(TimingKind.total, ms)]),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: '样本')),
      ),
    );
    await tester.tap(find.text('耗时趋势'));
    await tester.pumpAndSettle();
    expect(tester.widget<LatencyChart>(find.byType(LatencyChart)).samples, [
      12.5,
      null,
      null,
      null,
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('多轮主链路和单 IP 可切换收发阶段，失败和未出现的 IP 不补零', (tester) async {
    final request = ProbeRequest('http://example.test/test');
    final rounds = <TraceRound>[];
    ChainHop hop(double wait, {String? ip}) =>
        ChainHop(0, request, 0, pinned: ip)
          ..dnsMs = 1
          ..connectMs = 11
          ..sentMs = 15
          ..firstByteMs = 15 + wait
          ..status = 200
          ..totalMs = 19 + wait;
    for (var i = 0; i < 3; i++) {
      final main = hop(10.0 + i);
      if (i == 1) main.error = '接收超时';
      final t = RequestTrace(request)
        ..totalMs = main.totalMs
        ..hops.add(main);
      t.variants[0] = [
        hop(30.0 + i, ip: '192.0.2.1'),
        if (i != 1) hop(80.0 + i, ip: '192.0.2.2'),
      ];
      rounds.add(TraceRound(i, DateTime.now(), t)..finish());
    }
    Future<void> show(ChainHop? focus) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TraceTrendChart(rounds: rounds, focus: focus),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> choose(String name) async {
      await tester.tap(find.byType(NetDropdown<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
    }

    List<double?> values() =>
        tester.widget<LatencyChart>(find.byType(LatencyChart)).samples;
    await show(null);
    expect(values(), [29, 30, 31]);
    await choose('请求写入');
    expect(values(), [4, 4, 4]);
    await choose('接收响应');
    expect(values(), [4, null, 4]);
    await choose('等待首字节');
    expect(values(), [10, 11, 12]);
    await show(rounds.last.trace!.variants[0]!.last);
    expect(values(), [80, null, 82]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击耗时列名直接查看对应曲线，保留选择并实时追加', (tester) async {
    final log = ProbeLog(const [
      ('序号', 72),
      ('结果', 92),
      ('DNS', 90),
      ('等待响应', 116),
    ]);
    void add(double wait) => log.prepend([
      ProbeRow(NetState.ok, [
        '#1',
        '完成',
        const TimingValue(TimingKind.dns, 2),
        TimingValue(TimingKind.wait, wait),
      ]),
    ]);
    add(12);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProbeLogTable(log, title: '阶段测试')),
      ),
    );
    await tester.tap(find.text('等待响应'));
    await tester.pumpAndSettle();
    add(37);
    await tester.pumpAndSettle();
    expect(tester.widget<LatencyChart>(find.byType(LatencyChart)).samples, [
      12,
      37,
    ]);
    expect(tester.takeException(), isNull);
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
