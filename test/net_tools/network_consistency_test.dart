import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/net_tools/connectivity/tools_watch.dart';
import 'package:flutter_app_console/net_tools/core/latency_stats.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/diagnostics/health_engine.dart';
import 'package:flutter_app_console/net_tools/diagnostics/network_lab.dart';
import 'package:flutter_app_console/net_tools/http/http_chain.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/local/lan_diagnostics.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter_app_console/shared/diagnostics/analysis_dialog.dart';
import 'package:flutter_app_console/shared/diagnostics/observations.dart';
import 'package:flutter_app_console/shared/diagnostics/report_html.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';

import 'package:flutter_app_console/protocol_tools/mqtt/mqtt_topics.dart';

void main() {
  test('MQTT 诊断仅用设备实时上行计算上报间隔', () {
    expect(mqttReportDevice('device/A/up/state', retained: false), 'A');
    expect(mqttReportDevice('device/A/up/state', retained: true), isNull);
    expect(mqttReportDevice('device/A/down/config', retained: false), isNull);
    expect(mqttReportDevice('device/A/up/', retained: false), isNull);
  });
  test('普通监测和内网监测长暂停后重新计数，保留累计实测次数', () {
    final data = LinkHistory(2);
    final lan = LanSession(2);
    final t = DateTime.utc(2026);
    const miss = PingResult(null, null, '超时', targetIp: '127.0.0.1');
    void tick(DateTime at) {
      data.add(at, miss);
      lan.add(
        (
          start: at,
          network: const LanNetwork([], null),
          readings: [
            (label: '目标', host: '127.0.0.1', result: miss, elapsedMs: 200.0),
          ],
        ),
        200,
        1000,
      );
    }

    tick(t);
    tick(t.add(const Duration(seconds: 1)));
    final next = t.add(const Duration(hours: 8));
    data.gap(next);
    lan.gap(next);
    tick(next);
    expect(data.unavailable(next), const Duration(seconds: 1));
    expect(data.failures, 1);
    expect(lan.nodes.single.misses, 1);
    expect(lan.nodes.single.latency.sent, 3);
    final issues = SeriesAnalysis(lan.log.snapshots()).incidents;
    expect(issues.map((v) => v.count), unorderedEquals([1, 2]));
    expect(issues.every((v) => v.duration.inSeconds <= 1), isTrue);
  });
  test('Mac 只采集当前连接，未连接和附近热点不参与信号判断', () {
    const nearby =
        '  Other Local Wi-Fi Networks:\n    adjacent:\n      Signal / Noise: -30 dBm / -90 dBm';
    expect(NetSystem.currentWifi(nearby), isEmpty);
    final s = NetSystem.currentWifi(
      '  Current Network Information:\n    active:\n      Signal / Noise: -73 dBm / -94 dBm\n$nearby',
    );
    expect(s, isNot(contains('adjacent')));
    expect(wifiMetrics(s)['RSSI dBm'], -73);
    final zh = NetSystem.currentWifi(
      '  当前网络信息：\n    office：\n      信道：48\n  其他本地网络：\n    adjacent',
    );
    expect(wifiMetrics(zh)['信道'], 48);
    expect(zh, isNot(contains('adjacent')));
  });
  test('累计流量先于排名，计数器回绕、设备消失时重置', () {
    final totals = <String, (int, int)>{};
    final a = {for (int i = 0; i < 20; i++) 'p$i': (0, 0)};
    final b = {for (int i = 0; i < 20; i++) 'p$i': (i, i)};
    trafficRates(a, b, 2, totals: totals);
    trafficRates(b, {'p1': (200, 30), 'p2': (0, 0)}, 3, totals: totals);
    expect(totals, {'p1': (200, 30)});
  });
  test('按请求协议选择对应代理，未配置时回退到通用代理', () {
    const env = {
      'HTTPS_PROXY': 'localhost:5050',
      'http_proxy': 'localhost:5051',
      'ALL_PROXY': 'localhost:5052',
    };
    expect(
      proxyAddress(proxyEnvironment(env, scheme: 'http')!, 'http'),
      'http://localhost:5051',
    );
    expect(
      proxyAddress(proxyEnvironment(env, scheme: 'https')!, 'https'),
      'http://localhost:5050',
    );
    expect(proxyEnvironment({'HTTPS_PROXY': 'host:1'}, scheme: 'http'), isNull);
    expect(
      proxyEnvironment({'ALL_PROXY': 'localhost:4'}, scheme: 'http'),
      contains('localhost:4'),
    );
  });
  test('合并历史不跨轮次连接曲线，孤立采样导出有标记', () {
    final time = DateTime.utc(2026);
    final rows = [
      for (int i = 0; i < 2; i++)
        Observation(
          time.add(Duration(seconds: i)),
          'a',
          '正常',
          metrics: {'耗时': i.toDouble()},
        ).inSegment('$i'),
    ];
    final html = networkHtml([('测试', '', rows)]);
    expect(html, contains('stroke-linecap="round"'));
    expect('l0 0'.allMatches(html).length, 2);
  });
  final t = DateTime.utc(2026, 2, 1);
  test('采样暂停期间不推算中断时长，历史往返仍保留边界', () {
    final ledger = HealthLedger(1);
    ledger.add([Observation(t, 'a', '失败', failed: true)]);
    ledger.gap();
    ledger.add([Observation(t.add(const Duration(hours: 8)), 'a', '成功')]);
    final rows = Observation.read(ledger.rows.map((e) => e.toJson()).toList());
    final issue = SeriesAnalysis(rows).incidents.single;
    expect(issue.duration, Duration.zero);
    expect(issue.open, isTrue);
    expect(changes(rows), isEmpty);
    expect(changes(rows, compareRuns: true), isNotEmpty);
  });
  test('双栈解析恢复只记一次，服务仍失败时不报服务恢复', () {
    const target = 'https://demo.test';
    final ledger = HealthLedger(1);
    ledger.add([
      Observation(
        t,
        target,
        '解析失败',
        failed: true,
        facts: const {'DNS': '失败', '异常阶段': 'DNS'},
      ),
    ]);
    ledger.add([
      for (final family in ['IPv4', 'IPv6'])
        Observation(
          t.add(const Duration(seconds: 1)),
          '$target · $family',
          '失败',
          failed: true,
          facts: const {'监测目标': target, 'DNS': '成功', '异常阶段': 'TCP'},
        ),
    ]);
    expect(
      ledger.alerts.where((s) => s.contains('恢复')).single,
      contains('解析恢复'),
    );
    final incident = SeriesAnalysis(
      ledger.rows,
    ).incidents.firstWhere((e) => e.first.source == target);
    expect(incident.open, isFalse);
    expect(incident.duration, const Duration(seconds: 1));
    expect(rates(ledger.rows), contains('DNS 失败率  50%（1/2）'));
  });
  test('手动停止 HTTP 保留已完成计时，不算成功、失败或丢包', () {
    final req = ProbeRequest('https://example.test/');
    final chain = HttpChain(req)
      ..elapsedMs = 60
      ..interruptedMs = 60;
    chain.hops.add((
      uri: req.uri,
      timing: HttpTiming()
        ..dnsMs = 2
        ..connectMs = 12
        ..stage = 'TLS',
    ));
    final log = HttpRequestLog();
    log.capture(chain, 1, 1, const NetStatus.warn('手动停止 · 本轮未完成'));
    final rows = log.observations();
    expect(rows.single.failed, isFalse);
    expect(rows.single.warn, isTrue);
    expect(rows.single.metrics['TCP ms'], 10);
    expect(rates(rows), isNot(contains('失败')));
    expect(rates(rows), isNot(contains('HTTP 响应率')));
    expect(SeriesAnalysis(rows).availability, '—');
    expect(SeriesAnalysis(rows).incidents, isEmpty);
  });
  test('本机命令失败与真实超时、目的地不可达分开计数', () {
    final stats = LatencyStats();
    for (final line in [
      'PING: transmit failed. General failure.',
      '传输失败。常见故障。',
      'ping: socket: Permission denied',
      '请求超时',
      'Destination host unreachable',
    ]) {
      stats.record(PingResult(null, null, line, targetIp: '127.0.0.1'));
    }
    expect(stats.commandErrors, 3);
    expect(stats.sent, 2);
    expect(stats.lost, 2);
  });
  testWidgets('超过八个对象时，曲线只为当前指标有数据的对象分配颜色', (tester) async {
    final input = [
      for (int i = 0; i < 10; i++)
        Observation(
          t.add(Duration(seconds: i)),
          '目标$i',
          '完成',
          metrics: i < 8 ? {'其他': 1} : {'往返耗时 ms': i.toDouble()},
        ),
    ];
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: AnalysisButton(() => input))),
    );
    await tester.tap(find.text('数据分析'));
    await tester.pumpAndSettle();
    expect(find.text('● 目标8'), findsOneWidget);
    expect(find.text('● 目标9'), findsOneWidget);
    expect(find.text('● 目标0'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
