import 'package:flutter/material.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/relay/ui/device_preferences_dialog.dart';
import 'package:flutter_app_console/relay/ui/storage_key_descriptions.dart';
import 'package:flutter_app_console/ui/app_toast.dart';
import 'package:flutter_test/flutter_test.dart';

class _StorageServer extends RelayServer {
  _StorageServer({this.succeed = true}) : super(loadViewer: () async => '');
  final bool succeed;
  final values = <String, Object?>{'appLocale': 'zh', 'unknownKey': true};
  final deleted = <String>[];

  @override
  Future<Map<String, Object?>> listDevicePreferences(
    String connectionId,
  ) async => Map.of(values);

  @override
  Future<bool> deleteDevicePreference(String connectionId, String key) async {
    deleted.add(key);
    if (succeed) values.remove(key);
    return succeed;
  }
}

void main() {
  test('中文说明支持固定、动态和未知 key', () {
    expect(storageKeyDescription('appLocale'), contains('语言'));
    expect(storageKeyDescription('boundDeviceNetwork_123'), contains('网络'));
    expect(storageKeyDescription('futureKey'), '暂无中文说明');
  });

  for (final succeed in [true, false]) {
    testWidgets('二次确认删除，手机返回 $succeed', (tester) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final server = _StorageServer(succeed: succeed);
      addTearDown(server.dispose);
      final messages = <String>[];
      final device = ConnectedDevice(
        connectionId: 'c',
        deviceId: 'd',
        name: '手机',
        platform: 'iOS',
        model: 'iPhone',
        appVersion: '1',
        ip: '127.0.0.1',
        session: 's',
        connectedAt: DateTime(2026),
        preferencesSupported: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: AppToast.builder,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => DevicePreferencesDialog(
                    server: server,
                    device: device,
                    onNotify: (message) {
                      messages.add(message);
                      AppToast.show(context, message);
                    },
                  ),
                ),
                child: const Text('打开存储'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开存储'));
      await tester.pumpAndSettle();
      expect(find.text('appLocale'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '语言');
      await tester.pumpAndSettle();
      expect(find.text('unknownKey'), findsNothing);
      await tester.tap(find.byTooltip('删除 appLocale'));
      await tester.pumpAndSettle();
      expect(server.deleted, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(server.deleted, isEmpty);
      await tester.tap(find.byTooltip('删除 appLocale'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(server.deleted, ['appLocale']);
      if (succeed) {
        expect(messages, ['已从手机删除：appLocale']);
        expect(find.text('appLocale'), findsNothing);
        expect(find.text('已从手机删除：appLocale'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        expect(find.text('已从手机删除：appLocale'), findsNothing);
        expect(find.byType(DevicePreferencesDialog), findsOneWidget);
      } else {
        expect(messages, isEmpty);
        expect(find.text('appLocale'), findsOneWidget);
        expect(find.text('删除失败：手机未确认键值删除成功'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
