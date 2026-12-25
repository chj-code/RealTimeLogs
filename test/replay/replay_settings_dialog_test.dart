import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/replay/replay_settings.dart';
import 'package:flutter_app_console/replay/replay_settings_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

// Real file I/O can span several fake frames on a busy build machine.
Future<void> waitForIo(WidgetTester tester, bool Function() ready) async {
  final timer = Stopwatch()..start();
  while (!ready() && timer.elapsed < const Duration(seconds: 5)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('设置弹窗：完整地址提取域名、补全默认环境保留已填密钥并保存', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('replay_dlg'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final store = ReplaySettingsStore(file: File('${dir.path}/s.json'));
    final notices = <String>[];
    var savedCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              onPressed: () => showReplaySettingsDialog(
                context: ctx,
                store: store,
                onNotify: notices.add,
                onSaved: () => savedCount++,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await waitForIo(
      tester,
      () => find.byTooltip('删除该环境').evaluate().isNotEmpty,
    );
    expect(find.text('接口重放签名'), findsOneWidget);

    // 删除第一个默认环境（prod），滚动到 local 填入完整 URL 与密钥，再点「补全默认环境」。
    await tester.tap(find.byTooltip('删除该环境').first);
    await tester.pumpAndSettle();

    final listFinder = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.widgetWithText(TextField, 'local'),
      200,
      scrollable: listFinder,
    );
    await tester.pumpAndSettle();

    final hostFields = find.widgetWithText(
      TextField,
      '域名（逗号分隔，支持 *.example.com）',
    );
    final secretFields = find.widgetWithText(
      TextField,
      '签名密钥（X-Sign 的 HMAC 密钥）',
    );
    await tester.enterText(
      hostFields.last,
      'https://dev.example.com:8443/v1, https://*.sub.example.com:9000/a',
    );
    await tester.enterText(secretFields.last, 'local-secret');

    await tester.tap(find.text('补全默认环境'));
    await tester.pumpAndSettle();
    expect(notices.last, '已补全默认环境（已填密钥保留）');

    await tester.tap(find.text('保存'));
    await waitForIo(
      tester,
      () => savedCount > 0 || notices.last.startsWith('保存失败'),
    );
    expect(savedCount, 1);
    expect(notices.last, '接口重放签名设置已保存');

    final saved = await tester.runAsync(store.load);
    // 补全后默认顺序恢复（prod 仍在首位），且已填写的 local 密钥和域名保留。
    expect(saved!.envs.first.name, 'prod');
    expect(saved.matchHost('hub.biqu3d.com')?.name, 'prod');
    expect(saved.matchHost('dev.example.com')?.secret, 'local-secret');
    expect(saved.matchHost('api.sub.example.com')?.name, 'local');
  });

  testWidgets('矮窗口下接口重放签名弹窗仍可正常操作底部按钮', (tester) async {
    await tester.binding.setSurfaceSize(const Size(680, 390));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('replay_dlg_short'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final store = ReplaySettingsStore(file: File('${dir.path}/s.json'));
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    showReplaySettingsDialog(
      context: tester.element(find.byType(Scaffold)),
      store: store,
      onNotify: (_) {},
    );
    await tester.pump();
    await waitForIo(
      tester,
      () => find.byTooltip('删除该环境').evaluate().isNotEmpty,
    );
    expect(tester.takeException(), isNull);
    expect(find.text('保存').hitTestable(), findsOneWidget);
    expect(find.text('补全默认环境').hitTestable(), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });
}
