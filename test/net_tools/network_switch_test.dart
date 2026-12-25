import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountingBook extends ReportBook {
  int renders = 0;
  @override
  String render() {
    renders++;
    return super.render();
  }
}

class _Reports extends NetworkReports {
  final _book = _CountingBook();
  @override
  _CountingBook get book => _book;
}

class _History extends NetworkHistory {
  final records = List.generate(
    200,
    (i) => HistoryEntry('Ping', '记录 $i', DateTime.utc(2026, 1, 1, 0, i)),
  );
  int reads = 0;
  @override
  Future<void> load({bool more = false}) async {}
  @override
  List<HistoryEntry> get entries {
    reads++;
    return records;
  }

  void append() {
    records.add(HistoryEntry('Ping', '后台新增', DateTime.utc(2026, 2)));
    notifyListeners();
  }
}

void main() {
  testWidgets('历史在后台合并刷新，切回保留滚动位置，主题变化刷新选中项', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1340, 925);
    addTearDown(tester.view.reset);
    final history = _History();
    final reports = NetworkReports(history: history);
    addTearDown(reports.dispose);
    Future<void> show(ThemeData theme) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(body: NetToolsPage(active: true, reports: reports)),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> select(String label) async {
      await tester.tap(find.text(label).first);
      await tester.pumpAndSettle();
    }

    await show(ThemeData.light());
    await select('检测历史');
    final list = find.byType(ListView).first;
    final scroll = find
        .descendant(of: list, matching: find.byType(Scrollable))
        .first;
    double offset() => tester.state<ScrollableState>(scroll).position.pixels;
    await tester.drag(list, const Offset(0, -400));
    await tester.pumpAndSettle();
    final y = offset();
    expect(y, greaterThan(0));
    final reads = history.reads;
    await select('域名解析');
    for (int i = 0; i < 3; i++) {
      history.append();
      await tester.pump();
    }
    expect(history.reads, reads);
    await select('检测历史');
    expect(history.reads, reads + 1);
    expect(offset(), closeTo(y, 1));
    expect(find.textContaining('203 条'), findsOneWidget);
    final dark = ThemeData.dark();
    await show(dark);
    final title = tester.widget<Text>(find.text('检测历史').first);
    expect(title.style!.color, dark.colorScheme.primary);
    expect(offset(), closeTo(y, 1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('切换侧栏时复用已访问的页面，后台报告不重复渲染，重新打开后显示新结果', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 1050);
    addTearDown(tester.view.reset);
    final reports = _Reports();
    addTearDown(reports.dispose);
    final book = reports.book;
    final large = List.generate(
      2000,
      (i) => '$i  HTTP 200  DNS 8 ms  TCP 5 ms',
    ).join('\n');
    book.record('Ping', large, archive: false);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NetToolsPage(active: true, reports: reports)),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> choose(String label) async {
      await tester.tap(find.text(label).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }

    await tester.enterText(find.byType(TextField).first, 'keep.example.test');
    for (final tool in [
      '网络监测',
      '路由追踪',
      'HTTP 诊断',
      '请求链路追踪',
      '域名解析',
      '证书监测',
      '诊断报告',
      '带宽换算',
      '子网计算器',
    ]) {
      await choose(tool);
    }
    final before = book.renders;
    final original = debugOnRebuildDirtyWidget;
    var frames = 0, builds = 0;
    final watch = Stopwatch()..start();
    debugOnRebuildDirtyWidget = (e, b) {
      builds++;
      if (e.widget is NetToolFrame) frames++;
      original?.call(e, b);
    };
    try {
      for (final tool in ['带宽换算', '子网计算器', '带宽换算', '带宽换算']) {
        await choose(tool);
      }
    } finally {
      debugOnRebuildDirtyWidget = original;
      watch.stop();
    }
    debugPrint(
      'switch builds=$builds frames=$frames report=${book.renders - before} elapsed=${watch.elapsedMilliseconds}ms',
    );
    expect(book.renders, before);
    expect(frames, 0);
    for (var i = 0; i < 3; i++) {
      book.record('Ping', '新结果 $i', archive: false);
      await tester.pump();
    }
    expect(book.renders, before);
    await choose('诊断报告');
    expect(book.renders, before + 1);
    expect(
      tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text,
      contains('新结果 2'),
    );
    await choose('连通性检测');
    await choose('Ping 测试');
    expect(find.text('keep.example.test'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
