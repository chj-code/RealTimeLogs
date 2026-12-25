import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/connectivity/ip_geo.dart';
import 'package:flutter_app_console/net_tools/connectivity/route_probe_settings.dart';
import 'package:flutter_app_console/net_tools/core/net_parsers.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('有计时但缺少地址时仍计为回复，不能并入无响应区间', () {
    final route = ServerRoute('192.0.2.1', 443)..running = false;
    route.hops.addAll(const [
      RouteNode(1, null, null, null),
      RouteNode(2, null, 4, null),
    ]);
    expect(route.observation, contains('第 2 跳 地址未知'));
    expect(route.nodeLabel(route.hops.first), contains('后续有回包'));
    expect(route.analysis.summary, contains('第 1 跳（第 2 跳有回复）'));
  });
  testWidgets('节点路径展示区间，点击回复列查看本跳原始探测结果', (tester) async {
    tester.view.physicalSize = const Size(1060, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const ip = '192.0.2.5';
    final request = ProbeRequest('https://host.test/');
    final trace = RequestTrace(request);
    trace.hops.add(
      ChainHop(0, request, 0)
        ..remoteAddress = ip
        ..status = 200
        ..totalMs = 20,
    );
    final route = ServerRoute(ip, 443)
      ..running = false
      ..probeOptions = const RouteProbeOptions();
    trace.routes[ip] = route;
    route.hops.addAll([
      RouteNode(4, null, null, null, probe: NetParsers.traceHop('4 * * *')),
      RouteNode(
        5,
        ip,
        1,
        null,
        probe: NetParsers.traceHop('5 $ip 1 ms * 3 ms'),
      ),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: Scaffold(body: RequestTraceTool(initialTrace: trace)),
      ),
    );
    final tab = find.widgetWithText(Tab, '节点路径');
    await tester.ensureVisible(tab);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pumpAndSettle();
    expect(find.textContaining('第 4 跳（第 5 跳有回复）'), findsOneWidget);
    expect(find.text('0/3'), findsOneWidget);
    final replies = find.text('2/3');
    await tester.ensureVisible(replies);
    await tester.pumpAndSettle();
    await tester.tap(replies);
    await tester.pumpAndSettle();
    expect(find.textContaining('1 ms * 3 ms'), findsOneWidget);
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
  test('探测参数分别使用 macOS 整秒和 Windows 毫秒，保留协议选择', () {
    const options = RouteProbeOptions(count: 5, timeoutMs: 2000);
    expect(
      options.arguments(
        '192.0.2.1',
        windows: false,
        ipv6: false,
        maxHops: 15,
        tcpPort: 443,
      ),
      [
        '-n',
        '-e',
        '-P',
        'tcp',
        '-p',
        '443',
        '-q',
        '5',
        '-w',
        '2',
        '-m',
        '15',
        '192.0.2.1',
      ],
    );
    expect(options.arguments('::1', windows: false, ipv6: true, maxHops: 5), [
      '-n',
      '-q',
      '5',
      '-w',
      '2',
      '-m',
      '5',
      '::1',
    ]);
    const win = RouteProbeOptions(timeoutMs: 250);
    expect(
      win.arguments('192.0.2.1', windows: true, ipv6: false, maxHops: 30),
      ['-d', '-h', '30', '-w', '250', '192.0.2.1'],
    );
    expect(
      () => win.arguments('::1', windows: false, ipv6: true, maxHops: 5),
      throwsArgumentError,
    );
    expect(
      () => options.arguments('::1', windows: true, ipv6: true, maxHops: 5),
      throwsArgumentError,
    );
    for (final invalid in [
      const RouteProbeOptions(count: 0),
      const RouteProbeOptions(count: 6),
      const RouteProbeOptions(timeoutMs: 11000),
    ]) {
      expect(
        () => invalid.arguments('::1', windows: false, ipv6: true, maxHops: 5),
        throwsArgumentError,
      );
    }
  });

  test('macOS 同一跳的多地址与换行合并，部分回复保留原始顺序', () async {
    final rows = await NetParsers.traceRows(
      Stream.fromIterable([
        'traceroute to 192.0.2.3',
        ' 1  192.0.2.1  1.5 ms  *  3 ms',
        ' 2  * * *',
        ' 3  192.0.2.2  1.0 ms',
        '    192.0.2.3  4.0 ms  *',
      ]),
      count: 3,
      target: '192.0.2.3',
    ).toList();
    expect(rows.map((e) => e.hop), [1, 2, 3]);
    expect(rows.first.samples, [1.5, null, 3.0]);
    expect(rows.first.replies, '2/3');
    expect(rows[1].replies, '0/3');
    expect(rows.last.addresses, ['192.0.2.2', '192.0.2.3']);
    expect(rows.last.address, '192.0.2.3');
    expect(rows.last.samples, [1.0, 4.0, null]);
    expect(rows.last.raw, contains('192.0.2.2'));
  });

  test('IPv6 先超时后回包及提前结束时保留实际样本数', () async {
    final rows = await NetParsers.traceRows(
      Stream.fromIterable([
        '1  *',
        '    2001:db8::1  0,5 ms  *',
        '2  *',
        '3  2001:db8::3  2 ms !A',
      ]),
      count: 3,
      target: '2001:db8::4',
    ).toList();
    expect(rows.first.samples, [null, 0.5, null]);
    expect(rows[1].replies, '0/1');
    expect(rows.last.replies, '1/1');
    expect(rows.last.notice, isNotNull);
  });

  test('Windows 超时和部分回复分开统计，报告保留中间区间、尾段和设置', () async {
    final rows = await NetParsers.traceRows(
      Stream.fromIterable([
        ' 3   <1 ms   *   3 ms  192.0.2.1',
        ' 4   *   *   *  请求超时。',
        ' 5   *   *   *  Request timed out.',
        ' 6   *   *   *  请求超时。',
        ' 7   *   8 ms   *  192.0.2.2',
        ' 8   *   *   *  请求超时。',
        'Trace complete.',
      ]),
      count: 3,
      target: '192.0.2.4',
    ).toList();
    expect(rows.first.samples, [1.0, null, 3.0]);
    final route = ServerRoute('192.0.2.4', 443)
      ..running = false
      ..probeOptions = const RouteProbeOptions(timeoutMs: 250);
    for (final row in rows) {
      route.hops.add(
        RouteNode(
          row.hop,
          row.address,
          row.times.firstOrNull,
          null,
          probe: row,
        ),
      );
    }
    expect(RouteAnalysis.gaps(route.hops), '无响应区间 · 第 4–6 跳（第 7 跳有回复）、第 8 跳');
    expect(RouteAnalysis.gaps([route.hops.first]), isEmpty);
    final trace = RequestTrace(ProbeRequest('https://host.test/'));
    trace.routes[route.address] = route;
    final report = traceReport(trace);
    expect(report, contains('第 4–6 跳（第 7 跳有回复）'));
    expect(report, contains('每跳 3 次 · 单次超时 250 ms'));
    expect(report, contains('计时回复 2/3'));
    expect(report, contains('<1 ms   *   3 ms'));
  });

  testWidgets('探测设置取消保留原值，保存后再次打开回显', (tester) async {
    var options = const RouteProbeOptions();
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => RouteProbeSettings(
              options: options,
              onChanged: (v) => setState(() => options = v),
            ),
          ),
        ),
      ),
    );
    Future<void> press(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await press('探测设置');
    final fields = find.byType(TextField);
    await tester.enterText(fields.last, '3');
    await press('取消');
    expect(options.timeoutMs, 1000);
    await press('探测设置');
    if (!Platform.isWindows) await tester.enterText(fields.first, '5');
    await tester.enterText(fields.last, Platform.isWindows ? '0.25' : '2');
    await press('确定');
    expect(options.count, Platform.isWindows ? 3 : 5);
    expect(options.timeoutMs, Platform.isWindows ? 250 : 2000);
    await press('探测设置');
    expect(
      tester.widget<TextField>(fields.first).controller!.text,
      options.count.toString(),
    );
    expect(
      tester.widget<TextField>(fields.last).controller!.text,
      Platform.isWindows ? '0.25' : '2',
    );
    await press('取消');
  });
}
