import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/connectivity/tools_watch.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/http/http_chain.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/query/net_time.dart';
import 'package:flutter_app_console/net_tools/query/tools_time.dart';
import 'package:flutter_app_console/shared/diagnostics/analysis_dialog.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/observations.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final t = DateTime.utc(2026, 1, 1);
  test('未发起 Ping 不计入丢包或触发目标中断', () {
    final history = LinkHistory(2, host: 'example.test');
    for (final r in [
      const PingResult(null, null, '解析失败', resolutionMs: 5),
      const PingResult(null, null, '无法执行 ping', targetIp: '127.0.0.1'),
      const PingResult(null, null, '超时', targetIp: '127.0.0.1'),
    ]) {
      history.add(t, r);
    }
    expect(history.latency.attempts, 3);
    expect(history.latency.sent, 1);
    expect(history.latency.lost, 1);
    expect(history.interruptions, 0);
  });
  test('保存负偏差、事件和真实阶段位置，详情可回读', () {
    final sample = Observation(
      t,
      'a',
      '偏差较大',
      warn: true,
      metrics: {'偏差 ms': -1200},
      facts: {'IP': '::1'},
      bars: [('TLS', 2.0, 8.0)],
      detail: 'test',
    );
    final a = HistoryEntry('测试', '摘要', t, observations: [sample]);
    final b = HistoryEntry.parse(jsonDecode(jsonEncode(a)));
    expect(b.observations.single.metrics['偏差 ms'], -1200);
    expect(b.observations.single.bars.single, ('TLS', 2.0, 8.0));
    expect(b.observations.single.warn, true);
  });
  test('时窗按时间裁切，连续失败只计一次，缺测不算丢包或零延时', () {
    final rows = [
      for (final i in [0, 60, 75, 90, 120])
        Observation(
          t.add(Duration(seconds: i)),
          'a',
          '测试',
          failed: i == 60 || i == 75,
          metrics: {if (i != 60 && i != 75) '往返 ms': i.toDouble()},
        ),
    ];
    final stats = SeriesAnalysis(rows, minutes: 1);
    expect(stats.rows.length, 4);
    expect(stats.incidents.single.duration.inSeconds, 30);
    expect(stats.numbers['往返 ms']!.percentile(95), 120);
    expect(stats.numbers['往返 ms']!.average, 105);
  });

  test('HTTP 已响应与状态成功、业务成功独立，阶段耗时不累加 TTFB', () {
    final uri = ProbeRequest('https://example.test/');
    final log = HttpRequestLog()..rule = BusinessRule.parse('data.code=0');
    final timing = HttpTiming()
      ..dnsMs = 1
      ..connectMs = 5
      ..tlsMs = 15
      ..requestSentMs = 17
      ..firstByteMs = 50
      ..headersMs = 51
      ..totalMs = 60
      ..statusLine = 'HTTP/1.1 404 Not Found'
      ..bodyPreview = '{"data":{"code":0}}'
      ..bodyBytes = 19;
    final chain = HttpChain(uri)..elapsedMs = 61;
    chain.hops.add((uri: uri.uri, timing: timing));
    log.capture(chain, 1, 1, const NetStatus.warn('HTTP 404'));
    final row = log.observations().single;
    expect(row.failed, true);
    expect(row.bars.fold<double>(0, (a, b) => a + b.$3), 60);
    expect(row.metrics['本轮耗时 ms'], 61);
    expect(row.facts['业务判断'], '成功');
    expect(rates([row]), contains('HTTP 响应率  100%'));
    expect(rates([row]), contains('HTTP 2xx 成功率  0%'));
    expect(diagnosis(SeriesAnalysis([row])), contains('服务器已响应'));
    timing.capped = true;
    expect(log.rule!.matches(timing), isNull);
    timing
      ..capped = false
      ..bodyBytes = 4096;
    expect(log.rule!.matches(timing), isNull);
  });
  test('解析失败不被误判为地址清空，监测与导出使用同一偏差口径', () {
    final a = Observation(t, 'dns', '成功', facts: {'地址集': '::1\n192.0.2.1'});
    final b = Observation(t, 'dns', '超时', failed: true);
    final c = Observation(t, 'dns', '成功', facts: {'地址集': '::1\n192.0.2.2'});
    final diff = changes([a, b, c]);
    expect(diff[b], isNot(contains('消失')));
    expect(diff[c], contains('消失 192.0.2.1'));
    expect(diff[c], contains('新增 192.0.2.2'));
    expect(
      clockStatus(
        TimeSample(offsetMs: -1900, rttMs: 7, serverTime: t, coarse: false),
      ),
      '偏差较大',
    );
  });
  testWidgets('窄屏下曲线、异常时间线和瀑布明细可交互，支持历史对比及零基线', (tester) async {
    tester.view.physicalSize = const Size(690, 490);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final a = Observation(
      t,
      'server',
      '成功',
      metrics: {'往返 ms': 0, '偏差 ms': -1},
    );
    final b = Observation(
      t.add(const Duration(seconds: 1)),
      'server',
      'HTTP 404',
      failed: true,
      metrics: {'往返 ms': 1, '偏差 ms': 2},
      bars: [('TCP', 0, 2)],
      detail: '事件样例',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAnalysis(context, [a, b], baseline: [a]),
              child: const Text('查看'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    expect(find.text('历史对比'), findsOneWidget);
    expect(find.textContaining('Infinity'), findsNothing);
    await tester.tap(find.text('质量概览'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('异常时间线 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('HTTP 404').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('阶段瀑布图'), findsOneWidget);
    expect(find.textContaining('事件样例'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('连续两次 ICMP 未响应后解析失败，不把后续缺测时长计入中断', () {
    final rows = [
      for (final (i, stage) in ['ICMP', 'ICMP', 'DNS', '本机命令', ''].indexed)
        Observation(
          t.add(Duration(seconds: i)),
          'host',
          stage,
          failed: stage.isNotEmpty,
          facts: {'阈值': '2', if (stage.isNotEmpty) '异常阶段': stage},
        ),
    ];
    final data = SeriesAnalysis(rows);
    expect(data.incidents.length, 3);
    expect(data.interruptions, contains('中断 1 段 · 最长 1 秒'));
    final history = LinkHistory(2);
    for (final (i, label) in ['超时', '超时', '解析失败'].indexed) {
      history.add(t.add(Duration(seconds: i)), PingResult(null, null, label));
    }
    expect(
      history.unavailable(t.add(const Duration(seconds: 10))).inSeconds,
      1,
    );
  });
  test('历史 JSON 交换保留多轮、分组、负数、有效零值和缺测', () {
    final rows = [
      for (final n in [1, 2, 3])
        Observation(
          t.add(Duration(seconds: n)),
          '设备 A',
          '检测',
          metrics: {'时钟偏差 ms': -1, if (n != 2) '上传 Mbps': 0},
          facts: {'轮次': '$n'},
        ),
      Observation(t, '设备 B', '成功', metrics: {'下载 Mbps': 1.2}),
    ];
    final history = HistoryEntry('网速测试', '记录', t, observations: rows);
    final result = HistoryExchange.decode(
      HistoryExchange.encode([history], json: true),
    ).single;
    expect(result.observations[1].facts['轮次'], '2');
    expect(result.observations[1].metrics.containsKey('上传 Mbps'), isFalse);
    expect(result.observations.last.source, '设备 B');
    expect(SeriesAnalysis(result.observations).numbers['上传 Mbps']!.average, 0);
  });

  test('按轮落盘后重开只读取本次记录，保存队列使用调用时的快照', () async {
    final dir = await Directory.systemTemp.createTemp('fac-observation-');
    final writer = NetworkHistory(folder: dir);
    final reader = NetworkHistory(folder: dir);
    try {
      final rows = [
        Observation(
          t,
          '测试',
          '成功',
          metrics: {'本轮耗时 ms': 123},
          bars: [('DNS', 0, 7)],
          detail: '第一轮',
        ),
      ];
      final pending = writer.save('HTTP / TLS', '摘要', observations: () => rows);
      rows.clear();
      await pending;
      await reader.load();
      expect(reader.unreadable, 0);
      final record = reader.entries.single.observations.single;
      expect(record.detail, '第一轮');
      expect(record.bars.single, ('DNS', 0.0, 7.0));
      expect(record.metrics['本轮耗时 ms'], 123);
    } finally {
      writer.dispose();
      reader.dispose();
      await dir.delete(recursive: true);
    }
  });
}
