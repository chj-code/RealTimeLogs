import 'dart:async';
import 'package:flutter_app_console/device_log/serial/device_log_service.dart';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_app_console/device_log/firmware/device_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('模拟串口仅执行读取，采集进度、导出及离线复查', () async {
    final dir = await Directory.systemTemp.createTemp('诊断测试 ');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File.fromUri(dir.uri.resolve('esptool.py'));
    await tool.writeAsString(r'''
import sys
from pathlib import Path
a=sys.argv[1:]
if a==['version']: print('esptool v5.7.0')
elif a[:-1]==['--port','FAKE_PORT','--baud','460800','read-flash','0','ALL']:
    print('Chip type: ESP32-C3')
    print('MAC: 01:02:03:04:05:06')
    print('Detected flash size: 1MB')
    print('Reading at 0x00010000  25.0%',flush=True)
    Path(a[-1]).write_bytes(b'\xff' * (1<<20))
else: sys.exit(5)
''');
    final seen = <int>[];
    late DeviceLogService service;
    service = DeviceLogService(
      onChanged: () {
        final n = service.diagnostics.percent;
        if (n != null) seen.add(n);
      },
    );
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    await service.diagnose(port: 'FAKE_PORT', baud: 460800);
    final diag = service.diagnostics;
    expect(seen, contains(25));
    expect(diag.report['mac'], '01:02:03:04:05:06');
    expect(diag.report['chip'], 'ESP32-C3');
    expect(diag.report['bootOk'], isFalse);
    final backup = File.fromUri(dir.uri.resolve('backup.bin'));
    await backup.writeAsBytes(diag.backup('full'));
    final digest = diag.report['sha256'];
    await tool.delete();
    await service.diagnose(port: '', baud: 460800, offline: backup);
    expect(diag.report['offline'], true);
    expect(diag.report['sha256'], digest);
    expect(diag.report['source'], 'backup.bin');
    expect(diag.busy, isFalse);
  });
  test('兼容读回仅使用 ROM，已有快照可离线换文件比对，不重复连接', () async {
    final dir = await Directory.systemTemp.createTemp('fac-rom');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File.fromUri(dir.uri.resolve('esptool.py'));
    await tool.writeAsString(r'''
import sys
from pathlib import Path
a=sys.argv[1:]
if a==['version']: print('esptool v5.7.0')
elif a[:-1]==['--port','FAKE_PORT','--baud','115200','--no-stub','read-flash','0','ALL']:
    print('MAC: 01:02:03:04:05:06')
    print('Detected flash size: 1MB')
    Path(a[-1]).write_bytes(b'\xff' * (1<<20))
else: sys.exit(5)
''');
    final service = DeviceLogService();
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    await service.diagnose(port: 'FAKE_PORT', baud: 115200, rom: true);
    final d = service.diagnostics;
    final original = d.bytes;
    final stamp = d.report['time'];
    expect(d.report['rom'], true);
    final reference = File.fromUri(dir.uri.resolve('compare.bin'));
    await reference.writeAsBytes(d.backup('full'));
    await tool.delete();
    await service.compareSnapshot(reference);
    expect(d.report['comparison']['matches'], ['整包']);
    expect(d.report['source'], 'FAKE_PORT');
    expect(d.report['time'], stamp);
    expect(d.report['offline'], false);
    expect(d.report['mac'], '01:02:03:04:05:06');
    await reference.writeAsBytes(List.filled(1 << 20, 0));
    await service.compareSnapshot(reference);
    expect(d.report['comparison']['matches'], isEmpty);
    expect(identical(d.bytes, original), isTrue);
    expect(d.busy, isFalse);
  });

  test('读取失败保留 esptool 的原始原因且不接受不完整快照', () async {
    final dir = await Directory.systemTemp.createTemp('fac-read-error');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File.fromUri(dir.uri.resolve('esptool.py'));
    await tool.writeAsString(r'''
import sys
if sys.argv[1:]==['version']: print('esptool v5.7.0')
elif sys.argv[1:-1]==['--port','FAKE_PORT','--baud','115200','read-flash','0','ALL']:
    print('MAC: 00:11:22:33:44:55')
    print('Reading at 0x00001000  12.7%', flush=True)
    print('\x1b[31mA fatal error occurred: Packet content transfer stopped\x1b[0m', file=sys.stderr)
    print('Hard resetting via RTS pin...',file=sys.stderr)
    sys.exit(2)
else: sys.exit(5)
''');
    final service = DeviceLogService();
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    await expectLater(
      service.diagnose(port: 'FAKE_PORT', baud: 115200),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('Packet content transfer stopped'),
            contains('115200'),
            contains('12%'),
            isNot(contains('\x1b')),
            isNot(contains('00:11:22')),
          ),
        ),
      ),
    );
    expect(service.diagnostics.busy, isFalse);
    expect(service.diagnostics.bytes, isNull);
    expect(service.diagnostics.report, isEmpty);
  });
  for (final moving in [true, false]) {
    test(moving ? '大容量读回持续有进度时不按总时长中止' : '重复上报同一进度不能绕过读取超时', () async {
      final dir = await Directory.systemTemp.createTemp('fac-read-idle');
      addTearDown(() => dir.delete(recursive: true));
      final tool = File.fromUri(dir.uri.resolve('esptool.py'));
      await tool.writeAsString('''
import sys,time
from pathlib import Path
args=sys.argv[1:]
if args==['version']: print('esptool v5.7.0')
elif args[:-1]==['--port','FAKE_PORT','--baud','115200','read-flash','0','ALL']:
    print('Detected flash size: 1MB')
    for pct in ${moving ? '[0, 20, 40, 60, 80, 100]' : '[0, 0, 0, 0, 0, 0]'}:
        print('Reading %d%%' % pct,flush=True)
        time.sleep(0.55)
    Path(args[-1]).write_bytes(bytes(1<<20))
else: sys.exit(2)
''');
      final service = DeviceLogService();
      addTearDown(service.dispose);
      expect(await service.selectEsptool(tool.path), isEmpty);
      // 只加速诊断的 15 分钟定时器，工具仍经由实际桥接进程读取。
      final read = runZoned(
        () => service.diagnose(port: 'FAKE_PORT', baud: 115200),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, run) =>
              parent.createTimer(
                zone,
                duration == const Duration(minutes: 15)
                    ? const Duration(seconds: 2)
                    : duration,
                run,
              ),
        ),
      );
      if (moving) {
        await read;
        expect(service.diagnostics.backup('full'), hasLength(1 << 20));
      } else {
        await expectLater(
          read,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('超时'),
            ),
          ),
        );
        expect(service.diagnostics.bytes, isNull);
      }
      expect(service.diagnostics.busy, isFalse);
    });
  }

  test('取消读回立即结束工具并丢弃不完整快照', () async {
    final dir = await Directory.systemTemp.createTemp('fac-cancel-read');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File.fromUri(dir.uri.resolve('esptool.py'));
    await tool.writeAsString(r'''
import sys,time
if sys.argv[1:]==['version']: print('esptool v5.7.0')
elif 'FAKE_PORT' in sys.argv and 'read-flash' in sys.argv:
    print('Reading 8.0%',flush=True)
    time.sleep(30)
else: sys.exit(2)
''');
    late DeviceLogService service;
    service = DeviceLogService(
      onChanged: () {
        if (service.diagnostics.percent == 8) {
          unawaited(service.diagnostics.cancel());
        }
      },
    );
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    await service
        .diagnose(port: 'FAKE_PORT', baud: 460800)
        .timeout(const Duration(seconds: 10));
    expect(service.diagnostics.busy, isFalse);
    expect(service.diagnostics.report, isEmpty);
    expect(service.diagnostics.bytes, isNull);
  });

  test('按 MAC 归档，历史只保存必要的字段，离线文件不冒充设备', () async {
    final d = await Directory.systemTemp.createTemp('journal');
    addTearDown(() => d.delete(recursive: true));
    final j = DeviceJournal(File.fromUri(d.uri.resolve('devices.json')));
    await j.load();
    final info = {
      'mac': 'aa:bb:cc:dd:ee:ff',
      'chip': 'ESP32-C3',
      'source': 'COM4',
      'parts': [],
      'raw': 'SECRET',
    };
    await j.observe(info);
    await j.observe({...info, 'source': 'COM9'});
    await j.observe({...info, 'offline': true, 'mac': '00:11:22:33:44:55'});
    await j.record({
      'op': 'flash',
      'result': '失败',
      'file': 'app.bin',
      'port': 'COM9',
    });
    final next = DeviceJournal(j.file);
    await next.load();
    expect(next.devices.single['port'], 'COM9');
    expect(next.flashes.single['result'], '失败');
    expect(await j.file.readAsString(), isNot(contains('SECRET')));
  });
  test('相同启动异常按时间聚合，正常日志不计入', () {
    final issues = BootIssues();
    for (final line in [
      'invalid header: 0xffffffff',
      'invalid header: 0xffffffff',
      'rst:0x7 (TG0WDT_SYS_RST),boot:0xf',
      'boot ok',
    ]) {
      issues.add(line, '10:01');
    }
    expect(issues.rows.length, 2);
    expect(issues.rows.first['count'], 2);
    expect(issues.rows.last['title'], contains('看门狗'));
    issues.clear();
    expect(issues.rows, isEmpty);
  });
  test('备份范围只来自已验证的快照，拒绝越界与未知分区', () {
    final reader = DeviceDiagnostics();
    reader.bytes = Uint8List(0x20000);
    reader.report = {
      'tableOk': true,
      'parts': [
        {'kind': 0, 'offset': 0x10000, 'size': 0x10000},
      ],
    };
    expect(reader.backup('table').length, 4096);
    expect(reader.backup('full').length, 0x20000);
    expect(reader.backup('65536').length, 0x10000);
    expect(() => reader.backup('7'), throwsStateError);
    reader.clear();
    expect(() => reader.backup('full'), throwsStateError);
  });
}
