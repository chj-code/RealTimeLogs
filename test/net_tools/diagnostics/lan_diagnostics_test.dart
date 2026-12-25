import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/net_tools/connectivity/tools_watch.dart';
import 'package:flutter_app_console/net_tools/core/net_parsers.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/local/lan_diagnostics.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';

const host = '192.168.1.99';
const gateway = '192.168.1.1';
const peer = '192.168.1.20';
const local = LanNetwork(['en0 · 192.168.1.25'], gateway);
const refs = [LanPeer('办公室 AP', peer)];

class _Probe extends LanProbe {
  LanNetwork network = local;
  final calls = <String>[];
  final down = <String>{};
  Completer<void>? pending;
  @override
  Future<LanNetwork> readNetwork(NetProcesses commands) async => network;
  @override
  Future<PingResult> ping(
    String address,
    Duration timeout,
    NetProcesses commands,
  ) async {
    calls.add(address);
    await pending?.future;
    return down.contains(address)
        ? PingResult(null, null, '请求超时', targetIp: address)
        : PingResult(2.5, 64, 'ok', targetIp: address);
  }
}

void main() {
  test('跨 IP 切换及缺测不给出虚假延迟变化，原始多行按单条导出', () {
    final s = LanSession(2);
    void tick(String ip, double? ms) {
      s.add(
        (
          start: DateTime.now(),
          network: local,
          readings: [
            (
              label: '目标',
              host: 'example.test',
              result: PingResult(
                ms,
                64,
                ms == null ? '请求超时' : 'ok',
                targetIp: ip,
                output: '一行\n二行\t三行',
                resolutionMs: 1.2,
                commandMs: 30,
              ),
              elapsedMs: 31.3,
            ),
          ],
        ),
        2000,
        500,
      );
    }

    String delta() =>
        s.log.rows.first.cells[s.log.columns.indexWhere((c) => c.$1 == '较上次')];
    tick(host, 2);
    tick(host, 5);
    expect(delta(), '+3.000 ms');
    tick(peer, 13);
    expect(delta(), '—');
    expect(s.log.rows.first.detail, contains('$host → $peer'));
    tick(peer, null);
    expect(s.log.trends().first.values['命令耗时']!.ms, 30);
    expect(s.log.trends().first.values['往返耗时']!.ms, isNull);
    tick(peer, 7);
    expect(delta(), '—');
    final lines = s.log.tsv().split('\n');
    expect(lines, hasLength(6));
    expect(lines.map((line) => line.split('\t').length).toSet(), hasLength(1));
  });

  test('网关关联 macOS 接口和 Windows 最小跃点活动路由，排除永久路由', () {
    final mac = NetParsers.defaultRoute(
      ' gateway: 192.168.1.1\n interface: en0\n',
    );
    expect(mac?.adapter, 'en0');
    expect(mac?.gateway, gateway);
    final win = NetParsers.defaultRoute('''0.0.0.0 0.0.0.0 10.0.1.1 10.0.1.10 55
0.0.0.0 0.0.0.0 192.168.1.1 192.168.1.25 15
0.0.0.0 0.0.0.0 10.0.5.1 1''');
    expect(win?.adapter, '192.168.1.25');
    expect(win?.gateway, gateway);
    expect(NetParsers.defaultRoute('gateway: link#8'), isNull);
  });

  test('参考设备支持别名和 IPv6，拒绝重复地址、网段、参数和无效地址', () {
    final list = LanPeer.parse('办公室 AP 192.168.1.20\nfd00::2');
    expect(list.first.label, '办公室 AP');
    expect(list.last.ip, 'fd00::2');
    for (final text in [
      '-a',
      '192.168.1.0/24',
      '192.168.1.20\nAP 192.168.1.20',
      '::',
      '224.0.0.1',
      '255.255.255.255',
    ]) {
      expect(() => LanPeer.parse(text), throwsFormatException);
    }
  });

  test('同轮并发采样，网关和其他参考设备去重，目标独立失败达到阈值才留快照，恢复有记录', () async {
    final probe = _Probe()..pending = Completer<void>();
    final session = LanSession(2);
    final commands = NetProcesses();
    final round = probe.sample(
      host,
      [...refs, const LanPeer('路由器', gateway), const LanPeer('重复', host)],
      const Duration(seconds: 1),
      commands,
    );
    await Future<void>.delayed(Duration.zero);
    expect(probe.calls, unorderedEquals([host, gateway, peer]));
    probe.pending!.complete();
    session.add(await round, 1000, 500);
    expect(session.log.trends().map((p) => p.time).toSet(), hasLength(1));
    expect(session.log.trends().map((p) => p.series).toSet(), hasLength(3));
    Future<void> tick() async => session.add(
      await probe.sample(host, refs, const Duration(seconds: 1), commands),
      1000,
      500,
    );
    probe.down.add(host);
    await tick();
    expect(session.snapshots, isEmpty);
    await tick();
    expect(session.diagnosis, contains('目标设备'));
    expect(session.snapshots.single, contains('办公室 AP'));
    await tick();
    expect(session.snapshots, hasLength(1));
    probe.down.clear();
    await tick();
    expect(session.events.join(), contains('恢复'));
    expect(session.report, contains('请求超时'));
    expect(session.report, contains('en0'));
    expect(session.log.rows, hasLength(15));
    final log = session.log;
    final recovered = log.rows.first;
    final outage = log.rows[6];
    expect(log.describe(outage), contains('连续未响应 2 次'));
    expect(log.describe(outage), contains('办公室 AP'));
    expect(log.describe(outage), contains('疑似目标设备'));
    expect(log.describe(recovered), contains('恢复响应'));
    expect(log.describe(recovered), contains('累计未响应'));
    expect(log.describe(recovered), contains('IPv4'));
    expect(log.tsv().split('\n'), hasLength(16));
    expect(log.tsv(), contains('同轮对照'));
    final entry = HistoryEntry(
      '稳定性监测',
      session.report,
      DateTime.now(),
      samples: session.log.trends(),
    );
    final restored = HistoryExchange.decode(
      HistoryExchange.encode([entry], json: true),
    ).single;
    expect(restored.text, contains(session.snapshots.single));
    expect(restored.trends.map((p) => p.series).toSet(), hasLength(3));
    expect(restored.trends.where((p) => p.failed), hasLength(3));
  });

  test('同时失联、网卡无地址、网关不回包和本机读取失败分别判断', () async {
    final probe = _Probe();
    final session = LanSession(1);
    Future<void> tick() async => session.add(
      await probe.sample(
        host,
        refs,
        const Duration(seconds: 1),
        NetProcesses(),
      ),
      1000,
      500,
    );
    probe.down.add(gateway);
    await tick();
    expect(session.diagnosis, contains('目标仍可达'));
    probe.down.clear();
    await tick();
    probe.down.addAll([gateway, host, peer]);
    await tick();
    expect(session.diagnosis, contains('接入链路'));
    probe.network = const LanNetwork([], null);
    await tick();
    expect(session.diagnosis, contains('本机未检测到'));
    probe.network = const LanNetwork(null, null);
    await tick();
    expect(session.diagnosis, isNot(contains('本机未检测到')));
    expect(session.nodes, hasLength(2));
  });

  testWidgets('网络监测启用内网诊断，添加参考设备并结束，同步报告和快照', (t) async {
    t.view.physicalSize = const Size(860, 570);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final book = ReportBook();
    final probe = _Probe()..down.add(host);
    await t.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: Scaffold(
          body: ReportScope(
            book: book,
            child: StabilityTool(lanProbe: probe),
          ),
        ),
      ),
    );
    final fields = find.byType(TextField);
    await t.enterText(fields.first, host);
    await t.enterText(fields.at(3), '1');
    await t.enterText(fields.at(4), '1');
    await t.tap(find.text('内网故障诊断'));
    await t.pumpAndSettle();
    await t.tap(find.text('参考设备'));
    await t.pumpAndSettle();
    await t.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      '办公室 AP 192.168.1.20',
    );
    await t.tap(find.text('确定'));
    await t.pumpAndSettle();
    await t.tap(find.text('开始监测'));
    await t.pumpAndSettle();
    expect(book.render(), contains('办公室 AP'));
    expect(book.render(), contains('故障快照'));
    expect(find.text('开始监测'), findsOneWidget);
    final compare = find.text('对比趋势');
    await t.ensureVisible(compare);
    await t.pumpAndSettle();
    await t.tap(compare);
    await t.pumpAndSettle();
    expect(find.textContaining('对比对象 3/3'), findsOneWidget);
    Navigator.of(t.element(find.textContaining('对比对象 3/3'))).pop();
    await t.pumpAndSettle();
    final button = find.text('故障快照 1');
    await t.ensureVisible(button);
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    book.dispose();
  });

  test('连续不响应且没有正常基线时不给出接入链路故障结论，DNS 失败与丢包分开', () async {
    final probe = _Probe()..down.addAll([host, peer, gateway]);
    final session = LanSession(1);
    final round = await probe.sample(
      host,
      refs,
      const Duration(seconds: 1),
      NetProcesses(),
    );
    session.add(round, 1000, 500);
    expect(session.diagnosis, contains('缺少正常基线'));
    session.add(
      (
        start: DateTime.now(),
        network: local,
        readings: [
          (
            label: '目标',
            host: 'host.test',
            result: const PingResult(null, null, '域名解析失败'),
            elapsedMs: 12.0,
          ),
          ...round.readings.skip(1),
        ],
      ),
      1000,
      500,
    );
    expect(session.diagnosis, contains('DNS'));
    final failed = session.log.rows.first;
    expect(failed.cells[1], contains('解析失败'));
    expect(session.log.describe(failed), contains('未执行 Ping'));
    expect(session.log.trends().first.values['往返耗时']?.ms, isNull);
    expect(session.diagnosis, isNot(contains('接入链路')));
  });

  testWidgets('首轮未返回时停止，重新开始后旧结果不会覆盖新会话', (t) async {
    t.view.physicalSize = const Size(1240, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final book = ReportBook();
    final pending = Completer<void>();
    final probe = _Probe()..pending = pending;
    await t.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: Scaffold(
          body: ReportScope(
            book: book,
            child: StabilityTool(lanProbe: probe),
          ),
        ),
      ),
    );
    final fields = find.byType(TextField);
    await t.enterText(fields.first, host);
    await t.enterText(fields.at(4), '1');
    await t.tap(find.text('内网故障诊断'));
    await t.pumpAndSettle();
    await t.tap(find.text('开始监测'));
    await t.pump(const Duration(milliseconds: 60));
    expect(probe.calls, hasLength(2));
    await t.tap(find.text('停止'));
    await t.pumpAndSettle();
    expect(book.render(), isNot(contains('正在读取本机网络')));
    probe.pending = null;
    await t.enterText(fields.first, peer);
    await t.tap(find.text('开始监测'));
    await t.pumpAndSettle();
    pending.complete();
    await t.pumpAndSettle();
    expect(book.render(), contains(peer));
    expect(book.render(), isNot(contains(host)));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    book.dispose();
  });
}
