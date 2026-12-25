// 手动验证。会真实访问 google.com 并运行系统路由探测，常规测试不执行。
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/trace/tools_reqtrace.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    '真实 Google 追踪过程中拖选、切换页签、滚动和复制',
    (tester) async {
      tester.view.physicalSize = const Size(1520, 970);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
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
      await tester.pumpWidget(
        MaterialApp(
          theme: ShellTheme.dark(),
          home: const Scaffold(body: RequestTraceTool()),
        ),
      );
      await tester.enterText(
        find.byType(TextField).first,
        'https://google.com/',
      );
      final start = tester.widget<NetButton>(
        find.widgetWithText(NetButton, '开始追踪'),
      );
      bool done = false;
      final watch = Stopwatch()..start();
      await tester.runAsync(() async {
        unawaited(
          Future<void>.sync(start.onPressed!).whenComplete(() => done = true),
        );
      });
      Future<void> frame() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 90)),
        );
        await tester.pump(const Duration(milliseconds: 90));
        expect(tester.takeException(), isNull);
      }

      Future<void> tab(String label) async {
        final target = find.widgetWithText(Tab, label);
        await tester.ensureVisible(target);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(target, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      Future<TestGesture> drag(Finder target) async {
        final point = tester.getTopLeft(target) + const Offset(1, 7);
        final mouse = await tester.startGesture(
          point,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 160));
        await mouse.moveBy(const Offset(28, 0));
        await tester.pump();
        return mouse;
      }

      Future<void> copy() async {
        final key = Platform.isMacOS
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(key);
        await tester.pump();
      }

      String last = '';
      TestGesture? gesture;
      bool pathSelected = false, cardSelected = false;
      String? cardCopy;
      int frames = 0, finishedFrames = 0;
      do {
        await frame();
        frames++;
        if (done) finishedFrames++;
        final status = tester
            .widget<NetStatusChip>(find.byType(NetStatusChip))
            .status
            .text;
        if (status != last) {
          debugPrint('${watch.elapsed.inSeconds}s $status');
          last = status;
        }
        if (!cardSelected &&
            find.text('#1 GET').hitTestable().evaluate().isNotEmpty) {
          cardSelected = true;
          gesture = await drag(find.text('#1 GET'));
          await frame();
          await gesture.moveBy(const Offset(36, 0));
          await gesture.up();
          gesture = null;
          await tester.pump();
          await copy();
          debugPrint('请求卡片复制 ${clipboard?.length ?? 0} 字符');
          cardCopy = clipboard;
          clipboard = null;
          await tab('事件');
          await tab('节点路径');
        }
        if (!pathSelected && cardSelected) {
          final targets = find
              .byWidgetPredicate(
                (w) => w is Text && (w.data ?? '').startsWith('→ '),
              )
              .hitTestable();
          if (targets.evaluate().isNotEmpty) {
            gesture = await drag(targets.first);
            pathSelected = true;
          }
        }
        if (watch.elapsed.inSeconds > 190) fail('追踪超时');
      } while (!done || (!pathSelected && finishedFrames < 3));
      if (gesture != null) {
        await gesture.moveBy(const Offset(55, 0));
        await gesture.up();
        await tester.pump();
        await copy();
        debugPrint('节点标题复制 ${clipboard?.length ?? 0} 字符');
      }
      final nodeCopy = clipboard;
      clipboard = null;
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      final button = tester.widget<NetButton>(
        find.widgetWithText(NetButton, '复制报告'),
      );
      await Future<void>.sync(button.onPressed!);
      final report = clipboard ?? '';
      for (final line in report.split('\n')) {
        if (RegExp(r'^(总耗时|多 IP 对比|  (结果：|阶段：|DNS：|TCP：|→ ))').hasMatch(line)) {
          debugPrint(line);
        }
      }
      debugPrint('真实刷新 $frames 帧，节点拖选 $pathSelected，报告 ${report.length} 字符');
      expect(report, contains('https://google.com/'));
      expect(cardSelected, isTrue);
      for (final label in [
        '概览',
        'IP 对比',
        '多次追踪',
        '瀑布图',
        '事件',
        '请求与响应',
        'DNS 与连接',
        'TLS 与证书',
        '节点路径',
      ]) {
        await tab(label);
        final point = tester.getCenter(find.byType(TabBarView));
        for (final dy in [470.0, -470.0]) {
          await tester.sendEventToBinding(
            PointerScrollEvent(
              position: point,
              scrollDelta: Offset(0, dy),
              kind: PointerDeviceKind.mouse,
            ),
          );
          await tester.pump(const Duration(milliseconds: 130));
          expect(tester.takeException(), isNull);
        }
      }
      expect(cardCopy, contains('#1'));
      expect(nodeCopy, contains('→'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 4));
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(minutes: 4)),
    variant: TargetPlatformVariant({
      Platform.isMacOS ? TargetPlatform.macOS : TargetPlatform.windows,
    }),
  );
}
