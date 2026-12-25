import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/probe_batch.dart';
import 'package:flutter_app_console/net_tools/history/tools_history.dart';
import 'package:flutter_app_console/net_tools/http/http_metrics.dart';
import 'package:flutter_app_console/net_tools/http/http_tool.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Future<HttpTiming> _reply(
  List<String> parts, {
  String method = 'GET',
  int limit = 4096,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final done = Completer<void>();
  server.listen((s) async {
    try {
      final started = Completer<void>();
      s.listen((_) {
        if (!started.isCompleted) started.complete();
      });
      await started.future;
      for (final part in parts) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        s.write(part);
        await s.flush();
      }
      await s.close();
    } finally {
      s.destroy();
      done.complete();
    }
  });
  try {
    return await HttpProbe.run(
      Uri.parse('http://127.0.0.1:${server.port}/'),
      method: method,
      maxBody: limit,
      timeout: const Duration(seconds: 3),
    );
  } finally {
    await server.close();
    await done.future.timeout(const Duration(seconds: 3));
  }
}

void main() {
  test('连续监测只留一份最新快照，重复检测按次保存，重启后可读，清空报告不丢历史', () async {
    final folder = await Directory.systemTemp.createTemp('net-history-test');
    addTearDown(() => folder.delete(recursive: true));
    final store = NetworkHistory(folder: folder);
    final book = ReportBook(history: store);
    final run = HistoryRun();
    book.record('Ping', '进度', run: run, finished: false);
    book.record('Ping', '下一次', run: run, finished: false);
    book.record('Ping', '本轮完成', run: run, detail: '完整记录');
    book.record('Ping', '第二轮完成');
    book.record('DNS', '错误');
    book.record('DNS', '会话摘要', archive: false);
    book.clear();
    book.dispose();
    store.dispose();
    await store.idle;
    expect(store.error, isNull);
    await File.fromUri(folder.uri.resolve('100_100.json')).writeAsString('bad');
    final restored = NetworkHistory(folder: folder);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.unreadable, 1);
    expect(
      restored.entries.map((e) => e.text),
      unorderedEquals(['完整记录', '第二轮完成', '错误']),
    );
    final shared = HistoryExchange.decode(
      HistoryExchange.encode(restored.entries, json: true),
    );
    expect(
      shared.map((e) => e.display),
      restored.entries.map((e) => e.display),
    );
    expect(HistoryExchange.encode(shared, json: false), contains('完整记录'));
    await restored.remove(shared);
    expect(restored.entries.length, 3);
    await restored.remove([restored.entries.first]);
    expect(restored.entries.length, 2);
    expect(await folder.list().length, 3);
  });
  test('拒绝非历史文件和无效的共享记录', () {
    for (final input in [
      '{}',
      'bad',
      '{"format":"wrong","records":[{"tool":"a","text":"b","time":"2026-12-01T10:00:00Z"}]}',
      '{"format":"FlutterAppConsole.network.v1","records":[{"id":"../file"}]}',
    ]) {
      expect(() => HistoryExchange.decode(input), throwsFormatException);
    }
  });
  test('延迟、103 中间响应、最终响应头与正文分开计时', () async {
    final t = await _reply([
      'HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\n',
      'Content-Length: 5\r\nServer-Timing: app;dur=8\r\n\r\n',
      'hello',
    ]);
    expect(t.tlsMs, isNull);
    expect(t.statusLine, contains('200'));
    expect(t.bodyPreview, 'hello');
    expect(t.responseWaitMs, greaterThan(0));
    expect(t.firstByteMs, closeTo(t.requestSentMs! + t.responseWaitMs!, 0.001));
    expect(t.headersMs, greaterThanOrEqualTo(t.firstByteMs!));
    expect(t.totalMs, greaterThanOrEqualTo(t.headersMs!));
    expect(httpTrace(t, secure: false), contains('103 Early Hints'));
    expect(httpTrace(t, secure: false), contains('Server-Timing'));
    expect(
      httpMetrics(t, secure: false).every((m) => m.help.isNotEmpty),
      isTrue,
    );
  });
  test('HEAD 不统计正文，达到上限标记截断，提前断开判定异常', () async {
    const header = 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n';
    final head = await _reply([header], method: 'HEAD');
    expect(head.noBody, isTrue);
    expect(head.bodyBytes, 0);
    final capped = await _reply(['${header}hello'], limit: 3);
    expect(capped.capped, isTrue);
    expect(capped.bodyPreview, 'hel');
    await expectLater(_reply(['${header}he']), throwsA(isA<HttpException>()));
  });
  testWidgets('批量每轮返回一次，包含检测失败', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final batch = ProbeBatch('1');
    addTearDown(batch.dispose);
    batch.count.text = '2';
    batch.interval.text = '0.25';
    final states = <NetState>[];
    final run = batch.start(
      tester.element(find.byType(Scaffold)),
      refresh: () {},
      reset: () {},
      onError: (_) {},
      check: (_, _) async {
        if (states.isEmpty) throw const FormatException('模拟失败');
        return const NetStatus.ok('完成');
      },
      onResult: (i, n, result) => states.add(result.state),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await run;
    expect(states, [NetState.error, NetState.ok]);
  });
  testWidgets('手动停止只记录未完成的一轮，等待间隔停止不产生额外记录', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final batch = ProbeBatch('1');
    addTearDown(batch.dispose);
    batch.count.text = '3';
    final recorded = <String>[];
    Future<void> start() => batch.start(
      tester.element(find.byType(Scaffold)),
      refresh: () {},
      reset: () {},
      onError: (_) {},
      check: (_, _) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return const NetStatus.ok('完成');
      },
      onResult: (i, n, v) => recorded.add(v.text),
    );
    final first = start();
    batch.stop();
    await tester.pump(const Duration(milliseconds: 10));
    await first;
    expect(recorded.single, contains('手动停止'));
    final next = start();
    await tester.pump(const Duration(milliseconds: 10));
    batch.stop();
    await tester.pump();
    await next;
    expect(recorded.length, 2);
    expect(recorded.last, '完成');
  });
  test('超过 200 条分批加载，同次监测更新不会产生重复项目', () async {
    final folder = await Directory.systemTemp.createTemp('net-history-page');
    addTearDown(() => folder.delete(recursive: true));
    final store = NetworkHistory(folder: folder);
    addTearDown(store.dispose);
    final run = HistoryRun();
    await store.save('稳定性监测', '开始', run: run, finished: false);
    for (var i = 0; i < 201; i++) {
      await store.save('DNS 查询', '第 $i 轮');
    }
    await store.load();
    expect(store.entries.length, 200);
    expect(store.remaining, 2);
    await store.save('稳定性监测', '结束', run: run);
    await store.load(more: true);
    expect(store.remaining, 0);
    expect(store.entries.length, 202);
    expect(store.entries.first.text, '结束');
    final file = File.fromUri(folder.uri.resolve('share.json'));
    await file.writeAsString(HistoryExchange.encode(store.entries, json: true));
    expect(HistoryExchange.decode(await file.readAsString()).length, 202);
  });

  testWidgets('HTTP 指标问号可打开，说明区分首字节和累计时间', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: const Scaffold(body: HttpTool()),
      ),
    );
    final stat = find.widgetWithText(NetStat, '等待响应首字节');
    final button = find.descendant(of: stat, matching: find.byType(IconButton));
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('不能单独代表后端耗时'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('累计首字节耗时'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('全选补齐未加载的历史，按搜索结果确认删除并保留其他记录', (tester) async {
    final store = _MemoryHistory();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HistoryTool(history: store)),
      ),
    );
    await tester.enterText(find.byType(TextField), 'example');
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(store.remaining, 0);
    expect(find.textContaining('已选 2 条'), findsOneWidget);
    String? copied;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, contains('完整详情'));
    expect(copied, contains('example.org'));
    await tester.tap(find.text('取消全选'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 0 条'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除所选'));
    await tester.pumpAndSettle();
    expect(find.text('删除选中的 2 条本机历史？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.entries, hasLength(3));
    await tester.tap(find.text('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(store.entries.single.text, 'localhost');
    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(store.entries, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史列表可筛选、勾选、打开详情', (tester) async {
    final store = _MemoryHistory();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: HistoryTool(history: store)),
      ),
    );
    expect(find.byType(ListTile), findsNWidgets(2));
    await tester.enterText(find.byType(TextField), 'example');
    await tester.pump();
    expect(find.byType(ListTile), findsOneWidget);
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(find.textContaining('已选 1 条'), findsOneWidget);
    await tester.tap(find.byType(ListTile));
    await tester.pumpAndSettle();
    expect(find.textContaining('完整详情'), findsOneWidget);
  });
}

class _MemoryHistory extends NetworkHistory {
  @override
  final entries = [
    HistoryEntry('Ping', 'example.test\n完整详情', DateTime.now()),
    HistoryEntry('DNS', 'localhost', DateTime.now()),
  ];
  @override
  int remaining = 1;

  @override
  Future<void> load({bool more = false}) async {
    if (more && remaining > 0) {
      entries.add(HistoryEntry('DNS', 'example.org', DateTime.now()));
      remaining = 0;
      notifyListeners();
    }
  }

  @override
  Future<void> remove(List<HistoryEntry> rows) async {
    entries.removeWhere(rows.contains);
    notifyListeners();
  }
}
