import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_test/flutter_test.dart';

ConnectedDevice _dev({
  required String connectionId,
  String deviceId = '',
  String name = '',
  String ip = '',
  String session = '',
  bool online = true,
}) {
  return ConnectedDevice(
    connectionId: connectionId,
    deviceId: deviceId,
    name: name,
    platform: 'android',
    model: 'Pixel',
    appVersion: '1.0',
    ip: ip,
    session: session,
    connectedAt: DateTime(2026, 1, 1),
    online: online,
  );
}

void main() {
  test('identityKey 按 IP + 设备名去重', () {
    final a = _dev(connectionId: 'c1', deviceId: 'id-1', name: 'Pixel', ip: '10.0.0.2');
    final b = _dev(connectionId: 'c2', deviceId: 'id-2', name: 'Pixel', ip: '10.0.0.2', session: 's-new');
    expect(a.identityKey, b.identityKey);
    expect(a.identityKey, 'ipname:10.0.0.2|Pixel');
  });

  test('同 IP 不同设备名视为不同设备', () {
    final a = _dev(connectionId: 'c1', name: 'A', ip: '10.0.0.2');
    final b = _dev(connectionId: 'c2', name: 'B', ip: '10.0.0.2');
    expect(a.identityKey, isNot(b.identityKey));
    expect(a.isSamePhysicalDevice(b), isFalse);
  });

  test('hello 前仅有 IP 时与同 IP 有名设备视为同一台（用于清理断联列表）', () {
    final pending = _dev(connectionId: 'c1', ip: '10.0.0.2');
    final named = _dev(connectionId: 'c2', name: 'Pixel', ip: '10.0.0.2');
    expect(pending.isSamePhysicalDevice(named), isTrue);
    expect(pending.identityKey, 'ip:10.0.0.2');
    expect(named.identityKey, 'ipname:10.0.0.2|Pixel');
  });
}
