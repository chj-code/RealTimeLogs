import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
    final variant = TargetPlatformVariant.only(platform);
    Future<void> open(WidgetTester t, {bool active = true}) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1440, 920);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: ShellTheme.light(),
          home: Scaffold(body: NetToolsPage(active: active)),
        ),
      );
      await t.pumpAndSettle();
    }

    Finder field(String name) => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == name,
    );
    TextEditingController input(WidgetTester t, String name) =>
        t.widget<TextField>(field(name)).controller!;
    Future<void> choose(WidgetTester t, String tool) async {
      await t.tap(find.text(tool).first);
      await t.pumpAndSettle();
    }

    Future<void> shortcut(WidgetTester t, LogicalKeyboardKey key) async {
      final modifier = platform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await t.sendKeyDownEvent(modifier);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(modifier);
      await t.pumpAndSettle();
    }

    void clipboard(WidgetTester t, String text) {
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': text};
        if (call.method == 'Clipboard.hasStrings') {
          return {'value': text.isNotEmpty};
        }
        if (call.method == 'Clipboard.setData') {
          text = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
    }

    testWidgets('进入网络工具和切换子工具后，键盘只投递到可见输入框', (t) async {
      clipboard(t, 'example.test');
      await open(t);
      expect(t.testTextInput.hasAnyClients, isTrue);
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(input(t, '主机或 IP').text, 'example.test');
      await choose(t, '域名查 IP');
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(input(t, '域名或网址').text, 'example.test');
      await t.sendKeyEvent(LogicalKeyboardKey.backspace);
      await t.pump();
      expect(input(t, '域名或网址').text, 'example.tes');
      await choose(t, 'Ping 测试');
      expect(input(t, '主机或 IP').text, 'example.test');
      await shortcut(t, LogicalKeyboardKey.keyA);
      await shortcut(t, LogicalKeyboardKey.keyX);
      expect(input(t, '主机或 IP').text, isEmpty);
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(input(t, '主机或 IP').text, 'example.test');
    }, variant: variant);

    testWidgets('窗口切回保留选区，后台和另一分屏不接收本页的粘贴', (t) async {
      clipboard(t, 'test');
      await open(t, active: false);
      expect(t.testTextInput.hasAnyClients, isFalse);
      await open(t);
      final main = input(t, '主机或 IP');
      main.value = const TextEditingValue(
        text: 'example.org',
        selection: TextSelection(baseOffset: 8, extentOffset: 11),
      );
      await t.pump();
      Future<void> resume() async {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pumpAndSettle();
      }

      await resume();
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(main.text, 'example.test');
      final other = TextEditingController();
      addTearDown(other.dispose);
      await t.pumpWidget(
        MaterialApp(
          theme: ShellTheme.light(),
          home: Scaffold(
            body: Row(
              children: [
                const Expanded(child: NetToolsPage(active: true)),
                SizedBox(width: 200, child: TextField(controller: other)),
              ],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(
        find.byWidgetPredicate((w) => w is TextField && w.controller == other),
      );
      await t.pumpAndSettle();
      await resume();
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(other.text, 'test');
      expect(input(t, '主机或 IP').text, isEmpty);
      expect(t.takeException(), isNull);
    }, variant: variant);

    testWidgets('点击输入与选区粘贴覆盖地址、秒数、对比网址、DNS 和 HTTP 弹窗', (t) async {
      clipboard(t, '0.125');
      await open(t);
      Future<void> edit(String name) async {
        await t.ensureVisible(field(name));
        await t.pumpAndSettle();
        await t.tap(field(name));
        await t.pump();
        expect(t.testTextInput.hasAnyClients, isTrue, reason: name);
        t.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'abc',
            selection: TextSelection(baseOffset: 1, extentOffset: 2),
          ),
        );
        await t.pump();
        expect(input(t, name).text, 'abc', reason: name);
        await shortcut(t, LogicalKeyboardKey.keyV);
        expect(input(t, name).text, 'a0.125c', reason: name);
        await t.sendKeyEvent(LogicalKeyboardKey.delete);
        await t.pump();
        expect(input(t, name).text, 'a0.125', reason: name);
        await shortcut(t, LogicalKeyboardKey.keyA);
        await shortcut(t, LogicalKeyboardKey.keyV);
        expect(input(t, name).text, '0.125', reason: name);
      }

      await edit('主机或 IP');
      await edit('间隔（秒）');
      await choose(t, '网址对比');
      await edit('环境 B');
      await choose(t, 'DNS 记录');
      await edit('DNS 服务器');
      await choose(t, 'HTTP 跟踪');
      await edit('URL');
      await t.tap(find.text('导入接口'));
      await t.pumpAndSettle();
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(input(t, '粘贴 cURL、URL 或请求 JSON').text, '0.125');
      await edit('粘贴 cURL、URL 或请求 JSON');
      await edit('请求头 · 每行一个');
      await edit('请求体 · UTF-8 文本');
      expect(t.takeException(), isNull);
    }, variant: variant);
  }
}
