import 'package:flutter/material.dart';
import 'package:flutter_app_console/console_log/console_log_settings.dart';
import 'package:flutter_app_console/relay/peer_client.dart';
import 'package:flutter_app_console/translation/translation_invite_dialog.dart';
import 'package:flutter_app_console/ui/device_panel.dart';
import 'package:flutter_app_console/translation/translation_web_view.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('共享和邀请只接受有效主机及十进制端口', () {
    for (final text in [
      'a:8787:9000',
      'a:0x2000',
      ':8787',
      'a?b',
      'bad@host',
      'a#b',
      '192.168.0.256',
      'host:80',
    ]) {
      expect(PeerTarget.tryParse(text), isNull, reason: text);
    }
    expect(PeerTarget.tryParse('PC-1.local:65535')?.port, 65535);
    expect(PeerTarget.tryParse('localhost', defaultPort: 80), isNull);
  });
  testWidgets('共享和镜像粘贴完整地址后可直接改端口', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    showPeerTargetDialog(
      tester.element(find.byType(Scaffold)),
      title: '共享',
      actionLabel: '发送',
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '192.168.0.1:9988');
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).controller!.text,
      '9988',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      '192.168.0.1',
    );
    await tester.enterText(find.byType(TextField).last, '80');
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.textContaining('65535'), findsOneWidget);
  });
  testWidgets('无效的粘贴地址不能发送邀请', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: TranslationInviteDialog(initialTarget: '')),
      ),
    );
    await tester.enterText(find.byType(TextField).first, '192.168.2.1:80');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField).first, '192.168.2.1:9800');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNotNull,
    );
  });
  testWidgets('页面资源加载失败时可重试', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationWebView(
            state: const {},
            assetPath: 'assets/missing-page.html',
            onAction: (_) async => {},
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(find.text('重新加载'), findsOneWidget);
    await tester.tap(find.text('重新加载'));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(find.text('重新加载'), findsOneWidget);
  });
  testWidgets('矮窗口仍能访问日志和设置操作', (tester) async {
    await tester.binding.setSurfaceSize(const Size(620, 390));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    showConsoleSettingsDialog(
      context: tester.element(find.byType(Scaffold)),
      accent: Colors.blue,
      onAccentChanged: (_) {},
      openLogText: (_, _) async {},
      onNotify: (_) {},
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('自定义'));
    await tester.tap(find.text('自定义'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final hex = find.byType(TextField).last;
    await tester.ensureVisible(hex);
    await tester.enterText(hex, 'bad-hex');
    await tester.tap(find.text('应用'));
    await tester.pump();
    expect(find.textContaining('颜色格式无效'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(find.text('控制台日志'));
    expect(find.text('关闭').hitTestable(), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  });
}
