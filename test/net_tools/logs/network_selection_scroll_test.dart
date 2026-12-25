import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/connectivity/ip_geo.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/net_tools/trace/req_trace.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    '监测日志滚动中插入新记录，快捷复制不串行，清空后可重新选择并打开详情',
    (t) async {
      t.view.physicalSize = const Size(960, 740);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final log = ProbeLog(const [
        ('轮次', 110),
        ('结果', 120),
        ('地址', 960),
      ], limit: 70);
      addTearDown(log.dispose);
      ProbeRow row(int i) =>
          ProbeRow(NetState.ok, ['$i', '成功', 'server-$i.test']);
      log.prepend(List.generate(70, row));
      await t.pumpWidget(
        MaterialApp(
          theme: ShellTheme.dark(),
          home: Scaffold(
            body: NetToolFrame(
              title: '监测',
              description: '测试',
              controls: const [],
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    SizedBox(
                      height: 280,
                      child: ProbeLogTable(log, title: '监测日志'),
                    ),
                    const SizedBox(
                      height: 140,
                      child: NetTable(
                        columns: ['目标'],
                        rows: [
                          ['其他记录'],
                        ],
                      ),
                    ),
                    const SizedBox(height: 500),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      Future<void> copyRow(int i, {bool insertBeforeCopy = false}) async {
        copied = null;
        final start =
            t.getTopLeft(find.text('server-$i.test')) + const Offset(1, 7);
        final drag = await t.startGesture(start, kind: PointerDeviceKind.mouse);
        await t.pump(const Duration(milliseconds: 160));
        await drag.moveBy(const Offset(35, 0));
        await t.pump();
        await drag.moveBy(const Offset(155, 0));
        await drag.up();
        await t.pumpAndSettle();
        if (insertBeforeCopy) {
          log.prepend([row(72)]);
          await t.pumpAndSettle();
        }
        final modifier = defaultTargetPlatform == TargetPlatform.macOS
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        await t.sendKeyDownEvent(modifier);
        await t.sendKeyEvent(LogicalKeyboardKey.keyC);
        await t.sendKeyUpEvent(modifier);
        await t.pump();
        expect(copied, 'server-$i.test');
      }

      await t.sendEventToBinding(
        PointerScrollEvent(
          position: t.getCenter(find.text('成功').first),
          kind: PointerDeviceKind.mouse,
          scrollDelta: const Offset(0, 330),
        ),
      );
      await t.pumpAndSettle();
      await copyRow(11);
      final list = t.widget<ListView>(
        find.descendant(
          of: find.byType(ProbeLogTable),
          matching: find.byType(ListView),
        ),
      );
      final position = list.controller!.offset;
      log.prepend([row(71)]);
      await t.pumpAndSettle();
      expect(list.controller!.offset, position);
      await copyRow(11, insertBeforeCopy: true);
      log.rows.clear();
      log.prepend([]);
      await t.pumpAndSettle();
      log.prepend([row(99)]);
      await t.pumpAndSettle();
      await copyRow(99);
      final area = t
          .element(find.text('server-99.test'))
          .findAncestorWidgetOfExactType<SelectionArea>()!;
      expect(
        find.descendant(
          of: find.byWidget(area),
          matching: find.byType(NetTable),
        ),
        findsNothing,
      );
      await t.tap(find.text('server-99.test'), kind: PointerDeviceKind.mouse);
      await t.pumpAndSettle();
      expect(find.byType(Dialog), findsWidgets);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    '追踪中拖选并追加跳转、8 个地址与路径节点时不跨滚动区重放选区',
    (tester) async {
      tester.view.physicalSize = const Size(1500, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final request = ProbeRequest('https://google.com/');
      final trace = RequestTrace(request);
      final initial = ChainHop(0, request, 0)..remoteAddress = '192.0.2.1';
      trace.hops.add(initial);
      Future<void> refresh() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ShellTheme.light(),
            home: Scaffold(body: RequestTraceTool(initialTrace: trace)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 81));
        expect(tester.takeException(), isNull);
      }

      Future<void> tab(String label) async {
        final target = find.widgetWithText(Tab, label);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target, kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
      }

      Future<TestGesture> startDrag(Finder target) async {
        final start = tester.getTopLeft(target) + const Offset(1, 7);
        final drag = await tester.startGesture(
          start,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 160));
        await drag.moveBy(const Offset(27, 0));
        await tester.pump();
        return drag;
      }

      await refresh();
      final drag = await startDrag(find.text('#1 GET'));
      final next = ProbeRequest('https://www.google.com/');
      initial
        ..redirect = next.uri
        ..status = 301
        ..totalMs = 19;
      trace.hops.add(
        ChainHop(1, next, 19)
          ..status = 200
          ..totalMs = 41
          ..remoteAddress = '192.0.2.2',
      );
      final ips = List.generate(8, (i) => '192.0.2.${i + 1}');
      trace.compareTargets[0] = ips;
      final variants = trace.variants[0] = [];
      for (final ip in ips) {
        variants.add(
          ChainHop(0, request, 0, pinned: ip)
            ..remoteAddress = ip
            ..totalMs = 46
            ..status = 200,
        );
        await refresh();
      }
      await drag.moveBy(const Offset(12, 0));
      await drag.up();
      await tester.pumpAndSettle();
      await tab('IP 对比');
      await tab('瀑布图');
      await tab('节点路径');
      final route = ServerRoute('192.0.2.1', 443);
      trace.routes[route.address] = route;
      await refresh();
      final selecting = await startDrag(find.text('→ 192.0.2.1'));
      for (int i = 1; i <= 18; i++) {
        route.hops.add(RouteNode(i, '198.51.100.$i', i.toDouble(), null));
        await refresh();
      }
      route.running = false;
      await refresh();
      await selecting.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // 动态表格不能与外层路径摘要共用选区。整页选区会在列表插入时
      // 把旧边界重新派发给新滚动容器。
      final scope = tester
          .element(find.text('→ 192.0.2.1'))
          .findAncestorWidgetOfExactType<SelectionArea>()!;
      expect(
        find.descendant(
          of: find.byWidget(scope),
          matching: find.byType(NetTable),
        ),
        findsNothing,
      );
      await tab('概览');
      final first = tester
          .element(find.text('#1 GET'))
          .findAncestorWidgetOfExactType<SelectionArea>()!;
      expect(
        find.descendant(
          of: find.byWidget(first),
          matching: find.byType(ListView),
        ),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    '请求链路追踪切换页签后可滚动、选择并打开事件',
    (tester) async {
      tester.view.physicalSize = const Size(1380, 870);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final request = ProbeRequest('http://example.test/');
      final trace = RequestTrace(request);
      final hop = ChainHop(0, request, 0)
        ..status = 200
        ..remoteAddress = '192.0.2.1';
      trace.hops.add(hop);
      for (int i = 0; i < 100; i++) {
        trace.events.add(
          TraceEvent(
            0,
            i.toDouble(),
            TraceLayer.http,
            '←',
            'response-$i',
            label: hop.label,
            bytes: 21,
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: ShellTheme.dark(),
          home: Scaffold(body: RequestTraceTool(initialTrace: trace)),
        ),
      );
      await tester.pumpAndSettle();

      // 稳定模拟切换时旧页仍被保留的情况，不依赖鼠标悬停或焦点释放的时序。
      final keepAlive = KeepAliveHandle();
      addTearDown(keepAlive.dispose);
      final overview = find
          .descendant(
            of: find.byType(TabBarView),
            matching: find.byType(SingleChildScrollView),
          )
          .first;
      KeepAliveNotification(keepAlive).dispatch(tester.element(overview));
      await tester.pump();
      await tester.tap(
        find.widgetWithText(Tab, '事件'),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();

      final pt =
          tester.getTopLeft(find.text('response-2')) + const Offset(1, 7);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: pt,
          scrollDelta: const Offset(0, 640),
          kind: PointerDeviceKind.mouse,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('response-22').hitTestable(), findsOneWidget);
      final start =
          tester.getTopLeft(find.text('response-22')) + const Offset(1, 7);
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 160));
      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(150, 0));
      await gesture.up();
      await tester.pumpAndSettle();

      String? clipboard;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final modifier = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      expect(clipboard, 'response-22');

      // 事件追加时保留本表内的跨行选区和滚动位置。
      final multi = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 160));
      await multi.moveBy(const Offset(40, 0));
      await tester.pump();
      trace.events.add(
        TraceEvent(
          0,
          100,
          TraceLayer.http,
          '←',
          'response-100',
          label: hop.label,
          bytes: 21,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ShellTheme.dark(),
          home: Scaffold(body: RequestTraceTool(initialTrace: trace)),
        ),
      );
      await multi.moveTo(
        tester.getTopLeft(find.text('response-23')) + const Offset(145, 7),
      );
      await multi.up();
      await tester.pumpAndSettle();
      clipboard = null;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      expect(clipboard, contains('response-22'));
      expect(clipboard, contains('response-23'));

      await tester.tap(find.text('response-23'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(
        tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text,
        contains('response-23'),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}
