import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/connectivity/tools_watch.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/history/tools_history.dart';
import 'package:flutter_app_console/net_tools/history/trend_dialog.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/http/tools_compare.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/trend_data.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/app_toast.dart';
import 'package:flutter_test/flutter_test.dart';

class _Files extends FilePickerPlatform {
  final saved = <String, Uint8List>{};
  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    saved[mimeType] = bytes;
    return null;
  }
}

void main() {
  final start = DateTime(2026, 1, 2, 10, 15);
  TrendPoint point(String name, int i) => TrendPoint(
    start.add(Duration(minutes: i)),
    name,
    {
      'DNS': TimingValue(TimingKind.dns, i == 1 ? null : i * 120.0),
      '总耗时': TimingValue(TimingKind.total, i + 234.0),
    },
    failed: i == 1,
    status: i == 1 ? '超时' : '成功',
  );
  final samples = [
    for (var i = 0; i < 5; i++)
      for (final name in ['A', 'B']) point(name, i),
  ];

  test('历史快照不会被后续轮次篡改，重启及 JSON 分享保留 0 和缺测', () async {
    final dir = await Directory.systemTemp.createTemp('trend-history');
    addTearDown(() => dir.delete(recursive: true));
    final history = NetworkHistory(folder: dir);
    final copy = List.of(samples);
    final job = history.save('测试', '说明', trends: () => copy);
    copy.clear();
    await job;
    final store = NetworkHistory(folder: dir);
    await store.load();
    final entry = HistoryExchange.decode(
      HistoryExchange.encode(store.entries, json: true),
    ).single;
    expect(entry.trends, hasLength(10));
    expect(entry.trends.first.values['DNS']!.ms, 0);
    expect(entry.trends[2].values['DNS']!.ms, isNull);
    expect(entry.trends[2].failed, isTrue);
    expect(entry.trends.first.time, start);
    expect(
      HistoryEntry.parse({
        ...entry.toJson(),
        'samples': [{}],
      }).text,
      '说明',
    );
    history.dispose();
    store.dispose();
  });
  test('旧版 Ping 和 DNS 报告可恢复，纯摘要不造点', () {
    final data = PingLog()
      ..sample(
        1,
        start,
        'a.test',
        const PingResult(12.5, 64, 'ok', targetIp: '192.0.2.1'),
        Stopwatch(),
        timeout: 1000,
        interval: 500,
      );
    expect(
      HistoryEntry(
        'Ping',
        '摘要\n${data.tsv()}',
        start,
      ).trends.single.values['往返耗时']!.ms,
      12.5,
    );
    expect(
      HistoryEntry(
        'DNS 查询',
        '开始时间    ${probeStamp(start)}\n查询目标    a.test\n结果    成功\n耗时    1.010 ms',
        start,
      ).trends.single.values['耗时']!.ms,
      1.01,
    );
    expect(HistoryEntry('Ping', '延迟 100 ms', start).trends, isEmpty);
  });
  test('诊断区分超时和慢阶段，CSV 正确处理逗号、引号、空值与公式', () {
    expect(trendDiagnosis(samples, 'DNS'), contains('异常 2 次'));
    expect(trendDiagnosis(samples, 'DNS'), contains('优先检查DNS'));
    final text = trendCsv([point('=bad,"name"', 1)], 'DNS');
    expect(text, contains("\"'=bad,\"\"name\"\"\""));
    expect(text, endsWith(',\r\n'));
  });
  test('同一轮 IP 采样对齐，跳转分开，停止不算失败，释放原始记录后仍能读数', () {
    final request = ProbeRequest('https://host.test/path');
    ChainHop hop(int index, String ip) =>
        ChainHop(index, request, 0, pinned: ip)
          ..connectMs = 1
          ..tlsMs = 4
          ..sentMs = 6
          ..firstByteMs = 10
          ..totalMs = 14
          ..status = 200;
    final t = RequestTrace(request)..totalMs = 31;
    t.variants[0] = [hop(0, '192.0.2.1'), hop(0, '192.0.2.2')..error = '已停止'];
    t.variants[1] = [hop(1, '192.0.2.1')..error = '超时'];
    final round = TraceRound(0, start, t)..finish();
    final points = traceSamples(round);
    round.trace = null;
    expect(points[1].time, points[2].time);
    expect(points[1].scope, points[2].scope);
    expect(points[3].scope, isNot(points[1].scope));
    expect(points[1].values['等待首字节']!.ms, 4);
    expect(points[2].failed, isFalse);
    expect(points[3].failed, isTrue);
    expect(points[3].values['接收'], isNull);
  });
  test('提醒只在持续高延迟、恢复、中断、再次响应时发出一次', () {
    final history = LinkHistory(2);
    final messages = <String>[];
    for (final (i, ms) in <double?>[
      110,
      120,
      125,
      144,
      100,
      20,
      20,
      40,
      null,
      null,
      null,
      22,
      22,
    ].indexed) {
      history.add(start.add(Duration(seconds: i)), PingResult(ms, 64, 'test'));
      if (history.alert != null) messages.add(history.alert!);
    }
    expect(messages, hasLength(4));
    expect(messages[0], contains('延迟升高'));
    expect(messages[1], contains('延迟恢复'));
    expect(messages[2], contains('无响应'));
    expect(messages[3], contains('恢复响应'));
    expect(history.diagnosis, contains('曾中断 1 次'));
  });

  testWidgets('趋势图缩放、时间筛选、移除和追加对象，CSV 只导出所选点，PNG 含有效图像', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 800);
    addTearDown(tester.view.reset);
    final old = FilePickerPlatform.instance;
    final files = _Files();
    FilePickerPlatform.instance = files;
    addTearDown(() => FilePickerPlatform.instance = old);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: const Scaffold(body: Text('test')),
      ),
    );
    showTrends(tester.element(find.text('test')), '测试', samples);
    await tester.pumpAndSettle();
    expect(find.textContaining('有效 8/10'), findsOneWidget);
    await tester.tap(find.byTooltip('放大'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<RangeSlider>(find.byType(RangeSlider)).values,
      const RangeValues(1, 3),
    );
    await tester.tap(find.byTooltip('缩小'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('● B'));
    await tester.pumpAndSettle();
    expect(find.text('● B'), findsNothing);
    await tester.tap(find.text('近 1 分钟'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出 CSV'));
    await tester.pumpAndSettle();
    final text = utf8.decode(files.saved['text/csv']!);
    expect(text.split('\r\n'), hasLength(4));
    expect(text, contains('10:18:00'));
    expect(text, isNot(contains('"B"')));
    await tester.tap(find.byTooltip('选择对比对象'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'B'));
    await tester.pumpAndSettle();
    expect(find.text('● B'), findsOneWidget);
    await tester.runAsync(() async {
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '导出 PNG'))
          .onPressed!();
      await tester.pump();
      for (var i = 0; i < 100 && !files.saved.containsKey('image/png'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(files.saved['image/png']?.take(8), [
      137,
      80,
      78,
      71,
      13,
      10,
      26,
      10,
    ]);
    expect(tester.takeException(), isNull);
  });
  testWidgets('窄窗口历史多选可打开耗时趋势和详情', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(610, 660);
    addTearDown(tester.view.reset);
    late NetworkHistory history;
    late Directory dir;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('fac-trend-list');
      history = NetworkHistory(folder: dir);
      for (var i = 0; i < 2; i++) {
        await history.save('测试', '第 $i 轮', trends: () => [point('A', i)]);
      }
      await history.load();
    });
    addTearDown(() => dir.delete(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        builder: AppToast.builder,
        home: Scaffold(body: HistoryTool(history: history)),
      ),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byType(Checkbox).at(i));
      await tester.pump();
    }
    await tester.tap(find.text('所选趋势'));
    await tester.pumpAndSettle();
    expect(find.textContaining('有效 1/2'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('耗时趋势'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前只有一个采样时间'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('单跳 HTTP 放大保留原阶段，不误选整轮耗时', (tester) async {
    final log = ProbeLog(const [('首字节等待', 110), ('本轮耗时', 120)]);
    log.prepend([
      ProbeRow(NetState.ok, const [
        TimingValue(TimingKind.wait, 10),
        TimingValue(TimingKind.total, 70),
      ], hop: 1),
    ]);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('test'))),
    );
    showTrends(
      tester.element(find.text('test')),
      'HTTP',
      log.trends(),
      initialMetric: '首字节等待',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP · 首字节等待 (ms) · 第 1 跳'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final cancel in [false, true]) {
    testWidgets('本机两个环境小数秒间隔循环 · ${cancel ? '等待期停止' : '自动完成'}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 760);
      addTearDown(tester.view.reset);
      late HttpServer server;
      late Directory dir;
      late NetworkHistory history;
      var calls = 0;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('fac-compare');
        history = NetworkHistory(folder: dir);
        await history.load();
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((r) {
          calls++;
          r.response.statusCode = r.uri.path == '/a' ? 200 : 503;
          r.response.close();
        });
      });
      addTearDown(() => server.close(force: true));
      addTearDown(() => dir.delete(recursive: true));
      final book = ReportBook(history: history);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReportScope(book: book, child: const CompareTool()),
          ),
        ),
      );
      for (final (i, key) in ['a', 'b'].indexed) {
        tester.widget<NetField>(find.byType(NetField).at(i)).controller.text =
            'http://127.0.0.1:${server.port}/$key';
      }
      for (final field in tester.widgetList<TextField>(
        find.byType(TextField),
      )) {
        if (field.decoration?.labelText == '次数') field.controller!.text = '2';
        if (field.decoration?.labelText == '间隔（秒）') {
          field.controller!.text = cancel ? '0.6' : '0.1';
        }
      }
      await tester.runAsync(() async {
        tester
            .widget<NetButton>(find.widgetWithText(NetButton, '开始对比'))
            .onPressed!();
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          if (cancel ? history.entries.isNotEmpty : book.render().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pump();
      if (cancel) {
        expect(find.textContaining('等待下一轮'), findsOneWidget);
        await tester.runAsync(() async {
          tester
              .widget<NetButton>(find.widgetWithText(NetButton, '停止'))
              .onPressed!();
          await history.idle;
          await Future<void>.delayed(const Duration(milliseconds: 700));
        });
        await tester.pump();
        expect(book.render(), contains('手动停止'));
      } else {
        await tester.runAsync(() async {
          await history.idle;
        });
      }
      expect(calls, cancel ? 2 : 4);
      final points = history.entries.single.samples;
      expect(points, hasLength(calls));
      expect(points.where((p) => p.failed), hasLength(calls ~/ 2));
      await tester.tap(find.text('对比趋势'));
      await tester.pumpAndSettle();
      expect(find.text('趋势分析'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
