import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/webview/windows_web_input.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

class _Page extends Fake implements PlatformInAppWebViewController {
  final commands = <String>[];
  String selected = '网页选区';

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    commands.add(source);
    return selected;
  }
}

void main() {
  late String clip;
  Completer<void>? delay;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    clip = '保留';
    delay = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        switch (call.method) {
          case 'Clipboard.getData':
            await delay?.future;
            return {'text': clip};
          case 'Clipboard.hasStrings':
            return {'value': clip.isNotEmpty};
          case 'Clipboard.setData':
            clip = call.arguments['text'] as String;
        }
        return null;
      },
    );
  });
  tearDown(
    () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  Future<void> key(
    WidgetTester t,
    LogicalKeyboardKey key, {
    bool mac = false,
    bool shift = false,
  }) async {
    final modifier = shift
        ? LogicalKeyboardKey.shiftLeft
        : mac
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await t.sendKeyDownEvent(modifier);
    await t.sendKeyEvent(key);
    await t.sendKeyUpEvent(modifier);
    await t.pump();
  }

  testWidgets(
    'Windows 网页快捷键只执行一次，延迟抢焦点和过期粘贴不影响 Flutter 输入框',
    (t) async {
      final page = _Page();
      final web = InAppWebViewController.fromPlatform(platform: page);
      final plugin = FocusNode();
      final controller = TextEditingController();
      addTearDown(plugin.dispose);
      addTearDown(controller.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                WindowsWebInput(
                  controller: () => web,
                  child: Focus(
                    autofocus: true,
                    focusNode: plugin,
                    child: Listener(
                      onPointerDown: (_) {
                        plugin.requestFocus();
                        Future<void>.delayed(
                          const Duration(milliseconds: 50),
                          plugin.requestFocus,
                        );
                      },
                      child: const Text('WebView2'),
                    ),
                  ),
                ),
                TextField(controller: controller),
              ],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('WebView2'));
      await t.pump();
      await key(t, LogicalKeyboardKey.keyA);
      await key(t, LogicalKeyboardKey.keyC);
      expect(clip, '网页选区');
      page.selected = '剪切';
      await key(t, LogicalKeyboardKey.keyX);
      expect(clip, '剪切');
      clip = '中文 "a"\nb';
      await key(t, LogicalKeyboardKey.keyV);
      expect(page.commands, hasLength(4));
      expect(page.commands.last, contains(r''''paste',"中文 \"a\"\nb"'''));
      page.selected = '';
      await key(t, LogicalKeyboardKey.insert);
      expect(clip, '中文 "a"\nb');
      await key(t, LogicalKeyboardKey.insert, shift: true);
      await key(t, LogicalKeyboardKey.delete, shift: true);
      expect(page.commands, hasLength(7));
      await t.tap(find.text('WebView2'));
      await t.pump();
      delay = Completer<void>();
      await key(t, LogicalKeyboardKey.keyV);
      await t.tap(find.byType(TextField));
      await t.pump(const Duration(milliseconds: 80));
      delay!.complete();
      await t.pump();
      expect(plugin.hasFocus, isFalse);
      expect(t.testTextInput.hasAnyClients, isTrue);
      clip = 'example.test';
      await key(t, LogicalKeyboardKey.keyV);
      await t.pumpAndSettle();
      expect(controller.text, clip);
      await key(t, LogicalKeyboardKey.keyA);
      await key(t, LogicalKeyboardKey.keyX);
      expect(controller.text, '');
      expect(clip, 'example.test');
      expect(page.commands, hasLength(7));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final mac in [false, true]) {
    testWidgets(
      '网络表格划选复制，详情默认复制完整记录，划选时只复制选区',
      (t) async {
        final log = ProbeLog(const [('主机', 180.0), ('状态', 120.0)]);
        addTearDown(log.dispose);
        final row = ProbeRow(NetState.ok, ['example.test', 'ok']);
        log.prepend([row]);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: NetToolFrame(
                title: 'Ping',
                description: '网络测试',
                controls: const [],
                child: ProbeLogTable(log, title: '结果'),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        Future<void> selectText(Finder target) async {
          final rect = t.getRect(target);
          final g = await t.startGesture(
            rect.centerLeft + const Offset(1, 0),
            kind: PointerDeviceKind.mouse,
          );
          await g.moveTo(rect.center);
          await t.pump();
          await g.moveTo(rect.centerRight + const Offset(2, 0));
          await g.up();
          await t.pumpAndSettle();
          await key(t, LogicalKeyboardKey.keyC, mac: mac);
          await t.pumpAndSettle();
        }

        await selectText(find.text('example.test'));
        expect(clip.trim(), 'example.test');
        expect(find.text('关闭'), findsNothing);
        await t.tap(find.text('ok'));
        await t.pumpAndSettle();
        await key(t, LogicalKeyboardKey.keyC, mac: mac);
        await t.pumpAndSettle();
        expect(clip, log.describe(row));
        await selectText(find.text('example.test').last);
        expect(clip.trim(), 'example.test');
        expect(t.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(
        mac ? TargetPlatform.macOS : TargetPlatform.windows,
      ),
    );
  }
}
