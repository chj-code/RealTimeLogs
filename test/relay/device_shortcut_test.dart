import 'package:flutter/material.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/relay/ui/device_panel.dart';
import 'package:flutter_test/flutter_test.dart';

class _ShortcutServer extends RelayServer {
  _ShortcutServer() : super(loadViewer: () async => '');
  final calls = <String>[];

  @override
  List<ConnectedDevice> get devices => [
    ConnectedDevice(
      connectionId: 'phone',
      deviceId: 'demo',
      name: 'Test',
      platform: 'android',
      model: 'Pixel',
      appVersion: '1.0',
      ip: '127.0.0.1',
      session: 'test',
      connectedAt: DateTime(2026),
    ),
  ];

  @override
  Future<Map<String, Object?>> sendDebugCommand(
    String connectionId,
    String action, {
    Map<String, Object?> args = const {},
    Duration timeout = const Duration(seconds: 5),
  }) async {
    calls.add('$connectionId/$action/${args['page']}');
    return {};
  }
}

void main() {
  testWidgets('未声明 UI 调试能力的在线设备可打开全部白名单快捷页', (tester) async {
    final server = _ShortcutServer();
    addTearDown(server.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OnlineDevicesSection(server: server, onNotify: fail),
          ),
        ),
      ),
    );
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'UI 调试控制'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('App 快捷页'));
    await tester.pumpAndSettle();
    for (final title in ['调试配置', '日志助手', 'App键值', 'BaseWidget']) {
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(title),
        ),
      );
      await tester.pumpAndSettle();
    }
    expect(server.calls, [
      for (final page in ['config', 'log', 'preferences', 'base_widget'])
        'phone/open_debug_page/$page',
    ]);
  });
}
