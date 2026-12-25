import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/device_log/logs/device_log_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late DeviceLogHistory history;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('device_log_history');
    history = DeviceLogHistory(root: dir);
  });
  tearDown(() async {
    await history.finish();
    await dir.delete(recursive: true);
  });

  test('默认开启，空闲不建文件，停止时整批写入并区分会话', () async {
    expect(history.enabled, isTrue);
    expect(await history.list(), isEmpty);
    for (var i = 0; i < 50; i++) {
      history.add('/dev/cu.usbserial', 115200, '12:30:00.000', '消息 $i');
    }
    expect(await dir.list().isEmpty, isTrue);
    final first = history.finish();
    history.add('COM5', 9600, '12:31:00.000', '下一次采集');
    await first;
    await history.finish();
    final items = await history.list();
    expect(items, hasLength(2));
    expect(items.first['port'], 'COM5');
    expect(items.last['port'], 'cu.usbserial');
    final page = await history.read(items.last['name'] as String, 0);
    final text = page['text'] as String;
    expect(text, contains('port=/dev/cu.usbserial baud=115200'));
    expect(text, endsWith('[12:30:00.000] 消息 49\n'));
    expect(text, isNot(contains('下一次采集')));
  });

  test('取消勾选写完已有内容，禁用期间不保存，重新开启另建文件', () async {
    history.add('COM2', 9600, '01:02:03', 'before');
    await history.setEnabled(false);
    history.add('COM2', 9600, '01:02:03', 'excluded');
    expect(await history.list(), hasLength(1));
    await history.setEnabled(true);
    history.add('COM2', 9600, '01:02:03', 'after');
    final files = await history.list();
    expect(files, hasLength(2));
    expect(files.first['active'], isTrue);
    for (final entry in files) {
      expect(
        (await history.read(entry['name'] as String, 0))['text'],
        isNot(contains('excluded')),
      );
    }
  });

  test('大批日志按完整行分页，中文不截断，跨批次不重不漏', () async {
    final expected = StringBuffer();
    for (var i = 0; i < 10000; i++) {
      history.add('COM1', 9600, '10:00:00', '中文日志 $i');
      expected.writeln('[10:00:00] 中文日志 $i');
    }
    await history.finish();
    final name = (await history.list()).single['name'] as String;
    var offset = 0, pages = 0;
    final actual = StringBuffer();
    while (true) {
      final page = await history.read(name, offset);
      pages++;
      actual.write(page['text']);
      if (page['next'] == null) break;
      offset = page['next'] as int;
    }
    expect(pages, greaterThan(1));
    expect(
      actual.toString().split('\n').skip(1).join('\n'),
      expected.toString(),
    );
    expect(
      utf8.encode(actual.toString()).length,
      await File.fromUri(dir.uri.resolve(name)).length(),
    );
  });

  test('长时间采集按文件大小分卷，每卷保留串口参数，重新打开可查看', () async {
    final line = 'x' * 2048;
    for (var i = 0; i < 2100; i++) {
      history.add('COM9', 115200, '12:00', '$i $line');
    }
    await history.finish();
    final reopened = DeviceLogHistory(root: dir);
    final parts = await reopened.list();
    expect(parts, hasLength(2));
    var count = 0;
    for (final part in parts.reversed) {
      expect(part['size'] as int, lessThanOrEqualTo(4 * 1024 * 1024));
      final file = File.fromUri(dir.uri.resolve(part['name'] as String));
      final lines = await file.readAsLines();
      expect(lines.first, contains('port=COM9 baud=115200'));
      for (final line in lines.skip(1)) {
        expect(line, startsWith('[12:00] ${count++} '));
      }
    }
    expect(count, 2100);
  });

  test('历史查看拒绝目录穿越、无关文件和软链接', () async {
    final other = File.fromUri(dir.uri.resolve('other.log'));
    await other.writeAsString('private');
    for (final name in ['../other.log', 'other.log', other.path]) {
      await expectLater(history.read(name, 0), throwsA(isA<Exception>()));
    }
    if (!Platform.isWindows) {
      final link = Link.fromUri(
        dir.uri.resolve('serial_1770000000000000_1_9600_COM3.log'),
      );
      await link.create(other.path);
      expect(await history.list(), isEmpty);
      await expectLater(
        history.read(link.uri.pathSegments.last, 0),
        throwsA(isA<Exception>()),
      );
    }
  });

  test('写入失败可见，修复目录后可重新启用', () async {
    final blocked = File.fromUri(dir.uri.resolve('blocked'));
    await blocked.create();
    final broken = DeviceLogHistory(root: Directory(blocked.path));
    broken.add('COM1', 9600, '12:00', 'hello');
    await broken.finish();
    expect(broken.error, contains('自动保存失败'));
    await blocked.delete();
    await broken.setEnabled(true);
    broken.add('COM1', 9600, '12:00', 'ok');
    await broken.finish();
    expect(broken.error, isEmpty);
    expect(await broken.list(), hasLength(1));
  });
}
