import 'package:flutter_app_console/device_log/logs/device_log_filter.dart';
import 'package:flutter_app_console/device_log/logs/device_log_frame.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DeviceLogFrame row(int index, String level, String tag, String text) =>
      DeviceLogFrame(
        seq: index,
        time: '12:00',
        raw: '[$index] $tag $text',
        level: level,
        tag: tag,
        text: text,
        metrics: const {},
      );
  final rows = [
    row(1, 'error', 'WiFi', 'Link Down'),
    row(2, 'error', 'WiFi', 'Link heartbeat'),
    row(3, 'info', 'WiFi', 'link up'),
    row(4, 'error', 'WiFi2', 'Link Down'),
    row(5, 'verbose', '', 'Boot'),
  ];
  test('级别、精确模块、包含词和多个排除词可组合，大小写不敏感', () {
    final filter = DeviceLogFilter(
      level: 'error',
      tag: 'WiFi',
      keyword: 'link',
      exclude: '  WAIT | HeartBeat ||',
    );
    expect(filter.apply(rows), [rows.first]);
    expect(DeviceLogFilter(keyword: '[2]').apply(rows), [rows[1]]);
    expect(DeviceLogFilter(exclude: 'WiFi|boot').apply(rows), isEmpty);
  });
  test('无模块与全部模块分开，筛选变化时不复用增量游标', () {
    expect(DeviceLogFilter(tag: '').apply(rows), [rows.last]);
    expect(DeviceLogFilter(level: 'verbose').apply(rows), [rows.last]);
    expect(DeviceLogFilter().apply(rows), rows);
    expect({
      DeviceLogFilter().key,
      DeviceLogFilter(tag: '').key,
      DeviceLogFilter(tag: 'WiFi').key,
      DeviceLogFilter(exclude: 'a').key,
      DeviceLogFilter(keyword: 'a').key,
      DeviceLogFilter(level: 'error').key,
    }, hasLength(6));
  });
}
