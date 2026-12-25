import 'package:flutter_app_console/device_log/serial/serial_profiles.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('重连优先匹配唯一 USB 标识，避免复用串口号时打开错误设备', () {
    const saved = SerialReconnectTarget('COM3', 'usb:A');
    expect(saved.resolve(['COM3'], {'COM3': 'usb:B'}), isNull);
    expect(saved.resolve(['COM3'], {}), isNull);
    expect(
      saved.resolve(['COM3', 'COM5'], {'COM3': 'usb:B', 'COM5': 'usb:A'}),
      'COM5',
    );
    expect(
      saved.resolve(['COM3', 'COM5'], {'COM3': 'usb:A', 'COM5': 'usb:A'}),
      isNull,
    );
    const fallback = SerialReconnectTarget('COM3', null);
    expect(fallback.resolve(['COM3'], {}), 'COM3');
    expect(fallback.resolve(['COM4'], {}), isNull);
    expect(fallback.resolve(['COM3'], {'COM3': 'usb:B'}), isNull);
  });
  test('读取速度按设备保存，旧配置不继承高速烧录设置', () {
    final profiles = SerialProfiles()
      ..restore({'port': 'COM3', 'baud': 9600, 'flashBaud': 921600})
      ..select('COM3', 'usb:A');
    expect(profiles.current.toJson()['readBaud'], 460800);
    profiles.commit(
      SerialProfile.fromSaved({
        ...profiles.current.toJson(),
        'readBaud': 115200,
      }),
    );
    profiles.commit(profiles.current.copyWith(baud: 57600, flashBaud: 230400));
    final restored = SerialProfiles()
      ..restore({'serialProfiles': profiles.snapshot(null)})
      ..select('COM4', 'usb:A');
    expect(restored.current.toJson()['readBaud'], 115200);
    expect(restored.current.baud, 57600);
    expect(restored.current.flashBaud, 230400);
    restored.select('COM4', 'usb:B');
    expect(restored.current.toJson()['readBaud'], 460800);
    expect(
      SerialProfile.fromSaved({'readBaud': 123}).toJson()['readBaud'],
      460800,
    );
  });
  test('烧录速率独立于采集速率，按设备记忆并兼容旧设置', () {
    final profiles = SerialProfiles()
      ..restore({'port': 'COM3', 'baud': 921600})
      ..select('COM3', 'usb:A');
    expect(profiles.current.flashBaud, 460800);
    profiles.commit(profiles.current.copyWith(flashBaud: 921600));
    profiles.commit(profiles.current.copyWith(baud: 115200));
    final restored = SerialProfiles()
      ..restore({'serialProfiles': profiles.snapshot(null)})
      ..select('COM4', 'usb:A');
    expect(restored.current.baud, 115200);
    expect(restored.current.flashBaud, 921600);
    restored.select('COM3', 'usb:B');
    expect(restored.current.flashBaud, 460800);
    expect(SerialProfile.fromSaved({'flashBaud': -1}).flashBaud, 460800);
  });
  test('已有配置只迁移给原串口，有 USB 标识时换端口保持参数', () {
    final profiles = SerialProfiles();
    profiles.restore({
      'port': 'COM3',
      'baud': 9600,
      'serialOptions': {'bits': '7', 'encoding': 'gbk'},
    });
    profiles.select('COM4', 'usb:B');
    expect(profiles.current.baud, 115200);
    profiles.select('COM3', 'usb:A');
    expect(profiles.current.baud, 9600);
    expect(profiles.current.options['bits'], '7');
    profiles.select('COM3', 'usb:B');
    expect(profiles.current.baud, 115200);
    profiles.select('COM5', 'usb:A');
    expect(profiles.current.options['encoding'], 'gbk');
    expect(profiles.current.baud, 9600);
  });
  test('提交前保留原配置，重启后按端口独立恢复，自定义波特率保留', () {
    final profiles = SerialProfiles()..select('COM5', null);
    final custom = SerialProfile(256000, {
      ...profiles.current.options,
      'flow': 'hardware',
    });
    final saved = profiles.snapshot(custom);
    expect(profiles.current.baud, 115200);
    profiles.commit(custom);
    expect(profiles.current.baud, 256000);
    final reopened = SerialProfiles()..restore({'serialProfiles': saved});
    reopened.select('COM6', null);
    expect(reopened.current.options['flow'], 'none');
    reopened.select('COM5', null);
    expect(reopened.current.baud, 256000);
    expect(reopened.current.options['flow'], 'hardware');
    reopened.commit(const SerialProfile());
    reopened.select('COM5', null);
    expect(reopened.current.baud, 115200);
  });
  test('无效的旧字段不会覆盖正常值', () {
    final profiles = SerialProfiles()
      ..restore({
        'port': 'COM8',
        'baud': 0,
        'serialOptions': {'bits': '9', 'parity': 'E'},
      });
    profiles.select('COM8', null);
    expect(profiles.current.baud, 115200);
    expect(profiles.current.options['bits'], '8');
    expect(profiles.current.options['parity'], 'E');
  });
}
