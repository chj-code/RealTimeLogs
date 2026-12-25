import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/net_tools/core/net_parsers.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/local/tools_local.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_app_console/net_tools/query/net_time.dart';
import 'package:flutter_app_console/net_tools/query/tools_time.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  test('超出摘要上限后保留首轮节点、正在查看的轮次和累计统计', () {
    final log = TraceRoundLog();
    final first = RequestTrace(ProbeRequest('https://host.test/'));
    first.routes['192.0.2.1'] = ServerRoute('192.0.2.1', 443);
    final viewed = TraceRound(1, DateTime.now(), null)
      ..done = true
      ..status = 302
      ..stopped = '检测到循环跳转';
    log.add(
      TraceRound(0, DateTime.now(), first)
        ..done = true
        ..status = 200,
    );
    log.add(viewed);
    for (var i = 2; i < 5006; i++) {
      log.add(
        TraceRound(i, DateTime.now(), null)
          ..status = 200
          ..done = true,
        viewing: viewed,
      );
    }
    expect(log.rows.first.trace!.routes, contains('192.0.2.1'));
    expect(log.rows[1], same(viewed));
    expect(log.rows.length, 5000);
    expect(log.count, 5006);
    expect(log.successes, 5005);
    expect(log.summary().first, contains('累计 5006 轮'));
    log.clear();
    expect(log.count, 0);
    expect(log.successes, 0);
  });

  testWidgets('进程连接刷新同一连接的状态和进程名，输入过滤立即生效', (t) async {
    var round = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ConnectionsTool(
            active: true,
            snapshot: () async {
              round++;
              return [
                NetConnection(
                  protocol: 'TCP',
                  local: '127.0.0.1:5001',
                  remote: '127.0.0.1:5002',
                  pid: 77,
                  process: round == 1 ? 'old-process' : 'new-process',
                  state: round == 1 ? 'SYN_SENT' : 'ESTABLISHED',
                ),
              ];
            },
          ),
        ),
      ),
    );
    for (final state in ['SYN_SENT', 'ESTABLISHED']) {
      await t.tap(find.text('刷新一次'));
      await t.pumpAndSettle();
      expect(find.text(state), findsOneWidget);
    }
    expect(find.text('new-process'), findsOneWidget);
    expect(find.text('old-process'), findsNothing);
    final filter = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == '过滤（进程 / 端口 / 地址）',
    );
    await t.enterText(filter, 'other-process');
    await t.pump();
    expect(find.text('没有符合筛选条件的连接'), findsOneWidget);
    await t.enterText(filter, '5002');
    await t.pump();
    expect(find.text('new-process'), findsOneWidget);
  });

  test('IPv6 回环时间源实际使用指定端口', () async {
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv6, 0);
    addTearDown(udp.close);
    var hits = 0;
    udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = udp.receive();
      if (d == null) return;
      hits++;
      final reply = Uint8List(48)
        ..[0] = 0x24
        ..[1] = 1;
      for (final i in [24, 32, 40]) {
        reply.setRange(i, i + 8, d.data, 40);
      }
      udp.send(reply, d.address, d.port);
    });
    final result = await inspectTime(
      TimeSource.custom('[::1]:${udp.port}'),
      ntpSamples: 2,
    );
    expect(hits, 2);
    expect(result.best?.ip, '::1');
    expect(result.log, contains('UDP 端口 ${udp.port}'));
  });

  test('时钟偏差拒绝带 Date 的错误页面并限制响应预览长度', () async {
    final service = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => service.close(force: true));
    service.listen((req) async {
      req.response.headers.date = DateTime.now().toUtc();
      if (req.uri.path == '/missing') req.response.statusCode = 404;
      req.response.write('a' * 80000);
      await req.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      final origin = 'http://127.0.0.1:${service.port}';
      final failed = await inspectTime(TimeSource.custom('$origin/missing'));
      expect(failed.best, isNull);
      expect(failed.error, contains('404'));
      final ok = await inspectTime(TimeSource.custom(origin));
      expect(ok.best, isNotNull);
      expect(ok.log, contains('65536'));
      expect(ok.log.length, lessThan(2000));
    }, _LoopbackHttp());
  });

  testWidgets('分屏最小尺寸下切换网络工具和调整侧栏保留内容', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(800, 480);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: const Scaffold(body: NetToolsPage(active: true)),
      ),
    );
    await t.enterText(find.byType(TextField).first, 'host.test');
    await t.dragFrom(const Offset(179, 250), const Offset(165, 0));
    await t.pump();
    final errors = <String>[];
    for (final name in [
      '网络监测',
      '路由追踪',
      'HTTP 诊断',
      '请求链路追踪',
      '证书监测',
      '网址对比',
      '网速测试',
      '诊断报告',
      '检测历史',
      '域名解析',
      'DNS 记录',
      '带宽换算',
      '端口检测',
      '子网计算器',
      '注册查询',
      '时钟偏差',
      '本机网络',
      '进程连接',
      '局域网设备',
      '设备唤醒',
      '连通性检测',
      'Ping 测试',
    ]) {
      final entry = find.text(name).first;
      await t.ensureVisible(entry);
      await t.pump();
      await t.tap(entry);
      await t.pump();
      final error = t.takeException();
      if (error != null) errors.add('$name · $error');
    }
    t.view.physicalSize = const Size(920, 540);
    await t.pump();
    expect(find.text('host.test'), findsOneWidget);
    expect(errors, isEmpty);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 70));
  });

  test('时钟偏差支持 IPv6 加端口，非法端口不会被替换为 123', () {
    expect(TimeSource.custom('[::1]:1123').ntpEndpoint, ('::1', 1123));
    for (final host in [
      'example.test:bad',
      'example.test:65536',
      'example.test:0',
      '[::1]:xyz',
    ]) {
      expect(() => TimeSource.custom(host).ntpEndpoint, throwsFormatException);
    }
    expect(
      TimeSource.custom('HTTPS://example.test').protocol,
      TimeProtocol.http,
    );
  });

  testWidgets('批量重测更新单源日志，筛选范围同步更新参考源和选中详情', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1240, 840);
    addTearDown(t.view.reset);
    late HttpServer server;
    var hits = 0;
    await t.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.date = DateTime.now().toUtc();
        request.response.write('clock-response-${++hits}');
        await request.response.close();
      });
    });
    addTearDown(() => server.close(force: true));
    final address = 'http://127.0.0.1:${server.port}/clock';
    final source = TimeSource(
      '本地时间源',
      address,
      TimeRegion.domestic,
      TimeProtocol.http,
      coarse: true,
    );
    await t.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: Scaffold(body: TimeSyncTool(active: false, sources: [source])),
      ),
    );
    Future<void> run(String name) async {
      final start = t.widget<NetButton>(find.widgetWithText(NetButton, name));
      await t.runAsync(() async {
        final before = hits;
        HttpOverrides.runWithHttpOverrides(
          () => start.onPressed!(),
          _LoopbackHttp(),
        );
        for (var i = 0; i < 100 && hits == before; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await t.pumpAndSettle();
    }

    await t.tap(find.text('本地时间源').first);
    await t.pumpAndSettle();
    await run('单独测试');
    String text() => t.widget<NetTextBlock>(find.byType(NetTextBlock)).text;
    expect(text(), contains('clock-response-1'));
    await run('全部测试');
    expect(hits, 2);
    expect(text(), contains('clock-response-2'));
    expect(text(), contains('127.0.0.1'));
    expect(text(), isNot(contains('clock-response-1')));
    await t.tap(find.text('全部').first);
    await t.pumpAndSettle();
    await t.tap(find.text('仅 NTP').last);
    await t.pumpAndSettle();
    expect(find.text('本地时间源'), findsNothing);
    expect(find.text('单独测试'), findsNothing);
  });
}
