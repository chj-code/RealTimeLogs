import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/relay/ui/lan_address_button.dart';
import 'package:flutter_app_console/shared/lan_address.dart';

void main() {
  test(
    'LAN addresses precede virtual adapters without discarding alternatives',
    () {
      final result = LanAddress.sorted(const [
        LanAddress('26.26.26.1', 'VPN'),
        LanAddress('192.168.56.1', 'VirtualBox'),
        LanAddress('169.254.1.2', 'Ethernet 2'),
        LanAddress('192.168.1.52', 'Wi-Fi'),
        LanAddress('127.0.0.1', 'Loopback'),
        LanAddress('192.168.1.52', 'Wi-Fi duplicate'),
      ]);
      expect(result.first.address, '192.168.1.52');
      expect(result.length, 4);
      expect(result.map((e) => e.address), contains('26.26.26.1'));
      expect(result.last.address, '169.254.1.2');
      expect(const LanAddress('10.0.0.3', 'Ethernet').isPrivate, true);
      expect(const LanAddress('172.16.0.3', 'Ethernet').isPrivate, true);
      expect(const LanAddress('172.31.0.3', 'Ethernet').isPrivate, true);
      expect(const LanAddress('172.32.0.3', 'Ethernet').isPrivate, false);
    },
  );
  testWidgets('multiple addresses open all options and copy chosen endpoint', (
    tester,
  ) async {
    String? copied;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LanAddressButton(
            addresses: const [
              LanAddress('192.168.1.52', 'Wi-Fi'),
              LanAddress('26.26.26.1', 'VPN'),
            ],
            port: 8787,
            onCopy: (value) => copied = value,
          ),
        ),
      ),
    );
    expect(find.text('26.26.26.1:8787'), findsNothing);
    await tester.tap(find.text('192.168.1.52:8787'));
    await tester.pumpAndSettle();
    expect(copied, isNull);
    expect(find.text('Wi-Fi'), findsOneWidget);
    expect(find.text('VPN'), findsOneWidget);
    await tester.tap(find.text('26.26.26.1:8787'));
    await tester.pumpAndSettle();
    expect(copied, '26.26.26.1:8787');
  });
  testWidgets('single address copies directly', (tester) async {
    String? copied;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LanAddressButton(
            addresses: const [LanAddress('10.0.0.3', 'Ethernet')],
            port: 9000,
            onCopy: (value) => copied = value,
          ),
        ),
      ),
    );
    await tester.tap(find.text('10.0.0.3:9000'));
    expect(copied, '10.0.0.3:9000');
    expect(find.byType(PopupMenuButton<String>), findsNothing);
  });
  testWidgets('服务状态菜单中刷新网卡、复制主机名与实际端口', (tester) async {
    String? copied;
    var refreshed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => LanAddressMenu(
              addresses: refreshed
                  ? const [
                      LanAddress('10.0.0.8', 'Wi-Fi'),
                      LanAddress('10.8.0.1', 'VPN'),
                    ]
                  : const [],
              hostname: 'workstation.local',
              port: refreshed ? 9000 : 8787,
              onCopy: (value) => copied = value,
              onRefresh: () => update(() => refreshed = true),
              child: Text(refreshed ? '日志服务已开启' : '日志服务已关闭'),
            ),
          ),
        ),
      ),
    );
    expect(find.text('刷新'), findsNothing);
    await tester.tap(find.text('日志服务已关闭'));
    await tester.pumpAndSettle();
    expect(find.text('端口 8787'), findsOneWidget);
    expect(find.text('未检测到局域网 IP'), findsOneWidget);
    await tester.tap(find.text('刷新'));
    await tester.pumpAndSettle();
    expect(find.text('端口 9000'), findsOneWidget);
    expect(find.text('workstation.local:8787'), findsNothing);
    expect(find.text('Wi-Fi'), findsOneWidget);
    await tester.tap(find.text('10.8.0.1:9000'));
    await tester.pumpAndSettle();
    expect(copied, '10.8.0.1:9000');
    expect(find.text('刷新'), findsNothing);
    await tester.tap(find.text('日志服务已开启'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('workstation.local:9000'));
    await tester.pumpAndSettle();
    expect(copied, 'workstation.local:9000');
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄侧栏长 IP 和五位端口不溢出，复制不截断', (tester) async {
    String? copied;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 118,
            child: LanAddressButton(
              addresses: const [LanAddress('192.168.123.123', 'Wi-Fi')],
              port: 65535,
              onCopy: (value) => copied = value,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('192.168.123.123:65535'));
    expect(copied, '192.168.123.123:65535');
    expect(tester.takeException(), isNull);
  });
}
