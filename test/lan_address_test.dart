import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/relay/lan_address.dart';
import 'package:flutter_app_console/ui/lan_address_button.dart';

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
}
