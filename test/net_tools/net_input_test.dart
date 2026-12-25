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

    testWidgets('连通性各模式复用主机且记住独立参数，不覆盖已有目标', (t) async {
      await open(t);
      await t.enterText(field('主机或 IP'), 'first.test');
      await t.enterText(field('间隔（秒）'), '0.625');
      await choose(t, '网络监测');
      expect(input(t, '主机或 IP').text, 'first.test');
      expect(find.text('连续丢包阈值'), findsOneWidget);
      await t.enterText(field('主机或 IP'), 'another.test');
      await t.tap(find.text('路由追踪'));
      await t.pump();
      expect(input(t, '目标主机或 IP').text, 'another.test');
      expect(find.text('探测设置'), findsOneWidget);
      await t.tap(find.text('网址对比'));
      await t.pump();
      await t.tap(find.text('连通性检测'));
      await t.pump();
      expect(input(t, '目标主机或 IP').text, 'another.test');
      await t.tap(find.text('Ping 测试'));
      await t.pump();
      expect(input(t, '主机或 IP').text, 'first.test');
      expect(input(t, '间隔（秒）').text, '0.625');
      expect(t.takeException(), isNull);
    }, variant: variant);

    testWidgets('域名解析只带入主机名，保留各模式 DNS 参数与原网址', (t) async {
      await open(t);
      await choose(t, '域名解析');
      const address = 'https://api.example.test:444/path?key=private';
      await t.enterText(field('域名或网址'), address);
      await t.enterText(field('额外 DNS（可选，逗号分隔）'), '192.0.2.11,192.0.2.12');
      await choose(t, 'DNS 记录');
      expect(input(t, '域名或 IP').text, 'api.example.test');
      await t.enterText(field('DNS 服务器'), '192.0.2.10');
      await t.enterText(field('域名或 IP'), '192.0.2.20');
      await choose(t, '域名查 IP');
      expect(input(t, '域名或网址').text, address);
      expect(input(t, '额外 DNS（可选，逗号分隔）').text, '192.0.2.11,192.0.2.12');
      await t.enterText(field('域名或网址'), '');
      await choose(t, 'DNS 记录');
      expect(input(t, 'DNS 服务器').text, '192.0.2.10');
      await choose(t, '域名查 IP');
      expect(input(t, '域名或网址').text, isEmpty);
      expect(t.takeException(), isNull);
    }, variant: variant);

    testWidgets('HTTP 诊断共享接口导入，完整追踪保留写请求确认和独立日志', (t) async {
      await open(t);
      await choose(t, 'HTTP 诊断');
      await choose(t, '导入接口');
      await t.enterText(
        field('粘贴 cURL、URL 或请求 JSON'),
        r'{"url":"https://example.test/test?i=1","method":"POST","headers":{"X-Test":"ok"},"body":"sample"}',
      );
      await choose(t, '解析');
      await choose(t, '应用到检查页');
      expect(find.textContaining('HTTP 请求日志'), findsOneWidget);
      await choose(t, '请求链路追踪');
      expect(input(t, 'URL').text, 'https://example.test/test?i=1');
      await choose(t, '编辑接口');
      expect(input(t, '请求体 · UTF-8 文本').text, 'sample');
      expect(input(t, '请求头 · 每行一个').text, contains('X-Test: ok'));
      await choose(t, '取消');
      await choose(t, '开始追踪');
      expect(find.text('确认发送 POST 请求？'), findsOneWidget);
      await choose(t, '取消');
      await choose(t, '移除接口');
      expect(find.text('GET'), findsOneWidget);
      await t.enterText(field('URL'), 'https://other.test');
      await choose(t, 'HTTP 跟踪');
      expect(input(t, 'URL').text, 'https://example.test/test?i=1');
      expect(find.text('发送并跟踪'), findsOneWidget);
      await choose(t, '请求链路追踪');
      expect(input(t, 'URL').text, 'https://other.test');
      expect(t.takeException(), isNull);
    }, variant: variant);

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
      await choose(t, '域名解析');
      expect(find.text('域名查 IP'), findsOneWidget);
      await shortcut(t, LogicalKeyboardKey.keyV);
      expect(input(t, '域名或网址').text, 'example.test');
      await t.sendKeyEvent(LogicalKeyboardKey.backspace);
      await t.pump();
      expect(input(t, '域名或网址').text, 'example.tes');
      await choose(t, '连通性检测');
      expect(find.text('Ping 测试'), findsOneWidget);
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
      await choose(t, '域名解析');
      await choose(t, 'DNS 记录');
      await edit('DNS 服务器');
      await choose(t, 'HTTP 诊断');
      expect(find.text('HTTP 跟踪'), findsOneWidget);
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
