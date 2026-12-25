import 'package:flutter/material.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/relay/ui/device_panel.dart';
import 'package:flutter_test/flutter_test.dart';

class _DeviceServer extends RelayServer {
  _DeviceServer(this.device) : super(loadViewer: () async => '');

  final ConnectedDevice device;

  @override
  List<ConnectedDevice> get devices => [device];
}

void main() {
  for (final account in <String?>[null, '', 'tester@example.com']) {
    final hasBuild = account != null;
    testWidgets('设备卡片账号 $account 与五行布局', (tester) async {
      final server = _DeviceServer(
        ConnectedDevice(
          connectionId: 'connection',
          deviceId: 'phone',
          name: 'Test phone',
          platform: 'iOS',
          model: 'iPhone',
          appVersion: '1.3.0',
          appBuild: hasBuild ? '30' : '',
          buildId: hasBuild ? '510364c3-2612141030' : '',
          env: '正式',
          loginAccount: account,
          ip: '127.0.0.1',
          session: 'session',
          connectedAt: DateTime(2026, 12, 14),
        ),
      );
      addTearDown(server.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OnlineDevicesSection(server: server, onNotify: (_) {}),
            ),
          ),
        ),
      );
      expect(
        find.text(hasBuild ? 'v1.3.0 · 30 · 正式' : 'v1.3.0 · 正式'),
        findsOneWidget,
      );
      expect(
        find.text('构建标识：510364c3-2612141030'),
        hasBuild ? findsOneWidget : findsNothing,
      );
      expect(find.text('IP：127.0.0.1'), findsOneWidget);
      final accountText =
          '登录账号：${account == null
              ? '未提供'
              : account.isEmpty
              ? '未登录'
              : account}';
      expect(find.text(accountText), findsOneWidget);
      final ipY = tester.getTopLeft(find.text('IP：127.0.0.1')).dy;
      final versionY = tester
          .getTopLeft(find.text(hasBuild ? 'v1.3.0 · 30 · 正式' : 'v1.3.0 · 正式'))
          .dy;
      expect(versionY, greaterThan(ipY));
      final buildY = tester
          .getTopLeft(
            find.text(hasBuild ? '构建标识：510364c3-2612141030' : '构建标识：未提供'),
          )
          .dy;
      final connectedY = tester.getTopLeft(find.textContaining('连接时间：')).dy;
      final accountY = tester.getTopLeft(find.text(accountText)).dy;
      expect(buildY, greaterThan(versionY));
      expect(connectedY, greaterThan(buildY));
      expect(accountY, greaterThan(connectedY));
      expect(tester.takeException(), isNull);
    });
  }
}
