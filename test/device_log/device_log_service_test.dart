import 'package:flutter_app_console/device_log/firmware/device_diagnostics.dart';
import 'dart:async' show Completer;
import 'dart:io';
import 'package:flutter_app_console/core/python_environment.dart';
import 'package:flutter_app_console/device_log/serial/device_log_service.dart';
import 'package:flutter_test/flutter_test.dart';

Future<File> _fixtureFirmware(Directory dir) async {
  final firmware = File('${dir.path}/fixture.bin');
  final image = List<int>.filled(64, 0)
    ..setRange(0, 4, [0xe9, 1, 2, 0x20])
    ..[28] = 16
    ..setRange(32, 36, [0x32, 0x54, 0xcd, 0xab])
    ..[63] = 0xef;
  await firmware.writeAsBytes(image);
  return firmware;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('多个窗口并发解包只能读到完整脚本，升级与修复不影响旧版本', () async {
    final dir = await Directory.systemTemp.createTemp('fac-bridge');
    addTearDown(() => dir.delete(recursive: true));
    final bytes = List.generate(140000, (i) => i % 251);
    final files = await Future.wait(
      List.generate(8, (_) async {
        final file = await DeviceLogService.installBridge(dir, bytes);
        expect(await file.readAsBytes(), bytes);
        return file;
      }),
    );
    expect(files.map((f) => f.path).toSet(), hasLength(1));
    final other = await DeviceLogService.installBridge(dir, [7, 8, 9]);
    expect(other.path, isNot(files.first.path));
    expect(await files.first.length(), bytes.length);
    await other.writeAsBytes([7]);
    final restored = await DeviceLogService.installBridge(dir, [7, 8, 9]);
    expect(await restored.readAsBytes(), [7, 8, 9]);
    expect(await dir.list().toList(), hasLength(2));
  });

  test('未配置 Python 时只提示配置，不误报依赖缺失', () async {
    final shared = PythonEnvironment.shared;
    final oldLoaded = shared.loaded;
    addTearDown(() => shared.loaded = oldLoaded);
    shared.loaded = true;
    final service = DeviceLogService();
    addTearDown(service.dispose);
    final env = await service.checkEnvironment();
    expect(env['basicOk'], isFalse);
    expect(env['flashOk'], isFalse);
    expect(env['python']['detail'], '请在顶部配置 Python 环境');
    expect(service.missingEnvironmentText(flash: true), '请在顶部配置 Python 环境');
    expect(service.checkingEnv, isFalse);
  });

  test('启动失败时直接返回串口错误，不发布采集中状态', () async {
    final states = <DeviceLogStatus>[];
    late DeviceLogService service;
    service = DeviceLogService(onChanged: () => states.add(service.status));
    addTearDown(service.dispose);
    await service.start(
      port: Platform.isWindows ? 'COM99999' : '/dev/cu.missing-test',
      baud: 115200,
    );
    expect(states, isNot(contains(DeviceLogStatus.running)));
    expect(service.status, DeviceLogStatus.error);
    expect(
      service.error,
      anyOf(contains('串口'), contains('COM99999'), contains('pyserial')),
    );
  });

  test('离线导入识别时间、级别和中文，替换上次缓存', () async {
    final dir = await Directory.systemTemp.createTemp('serial-import');
    addTearDown(() => dir.delete(recursive: true));
    final service = DeviceLogService(historyDirectory: dir);
    addTearDown(service.dispose);
    final log = File('${dir.path}/中文.log');
    await log.writeAsString('[10:10:10.000] E (1) wifi: 断开\n');
    await service.importLog(log, 'utf-8');
    expect(service.frames.single.level, 'error');
    expect(service.frames.single.time, '10:10:10.000');
    expect(service.frames.single.text, '断开');
    await log.writeAsString('I (2) wifi: 已连接\n');
    await service.importLog(log, 'utf-8');
    expect(service.frames.single.text, '已连接');
    expect(await service.history.list(), isEmpty);
  });
  test('指定 esptool 验证成功才生效，路径失效不会静默更换', () async {
    final dir = await Directory.systemTemp.createTemp('ESP 工具 ');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File('${dir.path}/esptool.py');
    await tool.writeAsString('''
import sys
if sys.argv[1:] == ['version']:
    print('esptool v5.4.0')
elif sys.argv[-1] == 'chip-id':
    print('Chip type: ESP32')
else:
    sys.exit(1)
''');
    final service = DeviceLogService();
    addTearDown(service.dispose);
    final check = service.selectEsptool(tool.path);
    expect(service.checkingEnv, isTrue);
    expect(await check, isEmpty);
    expect(service.checkingEnv, isFalse);
    expect(service.environment['esptool']['path'], tool.path);
    expect(
      await service.selectEsptool('${dir.path}/missing/esptool'),
      isNotEmpty,
    );
    expect(service.checkingEnv, isFalse);
    expect(service.esptoolPath, tool.path);
    final firmware = await _fixtureFirmware(dir);
    final preview = await service.previewFlash(
      baud: 921600,
      port: 'FAKE_PORT',
      path: firmware.path,
      address: '0x10000',
      skipCheck: false,
      eraseFirst: false,
    );
    expect(preview['error'], isEmpty);
    expect(
      (preview['commands'] as List).single,
      containsAllInOrder([
        tool.path,
        'FAKE_PORT',
        '--baud',
        '921600',
        'write-flash',
        firmware.path,
      ]),
    );
    await tool.delete();
    await service.checkEnvironment();
    expect(service.environment['esptool']['ok'], false);
    expect(service.missingEnvironmentText(flash: true), contains('esptool'));
    expect(await service.selectEsptool(''), isEmpty);
    expect(service.esptoolPath, isEmpty);
  });
  test('esptool 5 小数进度在子进程退出前到达，写入 100% 后仍需校验成功', () async {
    final dir = await Directory.systemTemp.createTemp('esp-progress');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File('${dir.path}/esptool.py');
    await tool.writeAsString(r'''
import sys, time
from pathlib import Path
if sys.argv[1:] == ['version']:
    print('esptool v5.7.0')
elif sys.argv[-1] == 'chip-id':
    print('Chip type: ESP32')
elif 'write-flash' in sys.argv and 'FAKE_PORT' in sys.argv:
    assert sys.argv[sys.argv.index('--baud') + 1] == '460800'
    print('Writing at 0x00012901    1.6% 16.00kB/1001.91kB [1s]', end='\r', flush=True)
    for _ in range(150):
        if Path(__file__).with_name('continue').exists():
            break
        time.sleep(0.02)
    else:
        sys.exit(2)
    print('Writing at 0x00040658 ━━━ 11.2% 112.00kB/1001.91kB [10s]')
    print('Writing at 0x001b0000 ━━━ 100.0%')
    print('Verification failed')
    sys.exit(1)
else:
    sys.exit(3)
''');
    final samples = <num>[];
    final finished = Completer<void>();
    late DeviceLogService service;
    final journal = DeviceJournal(
      File.fromUri(dir.uri.resolve('history.json')),
    );
    service = DeviceLogService(
      journal: journal,
      onChanged: () {
        if (service.flashStatus == FlashStatus.flashing) {
          samples.add(service.flashPercent);
          if (service.flashPercent == 1.6) {
            File('${dir.path}/continue').createSync();
          }
        } else if (service.flashStatus == FlashStatus.error &&
            !finished.isCompleted) {
          finished.complete();
        }
      },
    );
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    final firmware = await _fixtureFirmware(dir);
    final info = await service.parseFirmware(firmware.path);
    await service.startFlash(
      baud: 460800,
      port: 'FAKE_PORT',
      path: firmware.path,
      address: '0x10000',
      skipCheck: false,
      expectedHash: info['sha256'] as String,
    );
    await finished.future.timeout(const Duration(seconds: 12));
    expect(samples, containsAllInOrder([1.6, 11.2, 100]));
    expect(service.flashStatus, FlashStatus.error);
    expect(journal.flashes.single['result'], '失败');
    expect(journal.flashes.single['address'], '0x10000');
    await journal.saved;
    expect(service.flashMessage, contains('退出码'));
    expect(service.flashMessage, contains('Verification failed'));
  });

  test('取消烧录后子进程停止，旧任务不能继续写入', () async {
    final dir = await Directory.systemTemp.createTemp('flash-cancel');
    addTearDown(() => dir.delete(recursive: true));
    final tool = File('${dir.path}/esptool.py');
    await tool.writeAsString(r'''
import sys, time
from pathlib import Path
if sys.argv[1:] == ['version']:
    print('esptool v5.7.0')
elif 'FAKE_PORT' in sys.argv and sys.argv[-1] == 'chip-id':
    print('Chip type: ESP32')
elif 'FAKE_PORT' in sys.argv and 'write-flash' in sys.argv:
    print('Writing at 0x00012901  1.6%', flush=True)
    time.sleep(1)
    Path(__file__).with_suffix('.late').touch()
else:
    sys.exit(3)
''');
    final started = Completer<void>();
    late DeviceLogService service;
    final journal = DeviceJournal(
      File.fromUri(dir.uri.resolve('history.json')),
    );
    service = DeviceLogService(
      journal: journal,
      onChanged: () {
        if (service.flashPercent == 1.6 && !started.isCompleted) {
          started.complete();
        }
      },
    );
    addTearDown(service.dispose);
    expect(await service.selectEsptool(tool.path), isEmpty);
    final firmware = await _fixtureFirmware(dir);
    final info = await service.parseFirmware(firmware.path);
    await service.startFlash(
      baud: 921600,
      port: 'FAKE_PORT',
      path: firmware.path,
      address: '0x10000',
      skipCheck: false,
      expectedHash: info['sha256'] as String,
    );
    await started.future.timeout(const Duration(seconds: 10));
    await service.cancelFlash();
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(await File('${dir.path}/esptool.late').exists(), isFalse);
    expect(service.flashStatus, FlashStatus.idle);
    expect(journal.flashes.single['result'], '取消');
    await journal.saved;
    expect(service.flashPercent, 0);
    expect(service.flashMessage, contains('取消'));
  });

  if (!Platform.isWindows) {
    for (final scenario in ['missing', 'failure', 'confirmed']) {
      test('擦除只在明确完成且进程正常退出后记录成功 · $scenario', () async {
        final dir = await Directory.systemTemp.createTemp(
          'fac-simulated-bridge',
        );
        addTearDown(() => dir.delete(recursive: true));
        final shim = File.fromUri(dir.uri.resolve('simulator'));
        await shim.writeAsString('''#!/bin/sh
if [ "\$1" = "-c" ]; then
  printf '["%s",3,12,0]\\n' "\$0"
  exit 0
fi
echo '{"type":"flash_start","op":"erase"}'
${scenario == 'missing' ? '' : '''echo '{"type":"flash_done","op":"erase","message":"擦除完成"}' '''}
exit ${scenario == 'failure' ? 2 : 0}
''');
        expect((await Process.run('chmod', ['700', shim.path])).exitCode, 0);
        final shared = PythonEnvironment.shared;
        final before = (
          shared.path,
          shared.loaded,
          shared.version,
          shared.error,
        );
        addTearDown(() {
          shared.path = before.$1;
          shared.loaded = before.$2;
          shared.version = before.$3;
          shared.error = before.$4;
        });
        shared.path = shim.path;
        shared.loaded = true;
        final journal = DeviceJournal(
          File.fromUri(dir.uri.resolve('operations.json')),
        );
        final finished = Completer<void>();
        final service = DeviceLogService(
          journal: journal,
          onChanged: () {
            if (journal.flashes.isNotEmpty && !finished.isCompleted) {
              finished.complete();
            }
          },
        );
        addTearDown(service.dispose);
        await service.startErase(port: 'FAKE_PORT');
        await finished.future.timeout(const Duration(seconds: 5));
        final success = scenario == 'confirmed';
        expect(journal.flashes.single['result'], success ? '成功' : '失败');
        expect(
          service.flashStatus,
          success ? FlashStatus.done : FlashStatus.error,
        );
        await journal.saved;
      });
    }
  }
  const port = String.fromEnvironment('SERIAL_TEST_PORT');
  if (port.isNotEmpty) {
    test('实机串口连续两次采集、导出和释放', () async {
      final dir = await Directory.systemTemp.createTemp('serial-test');
      addTearDown(() => dir.delete(recursive: true));
      final service = DeviceLogService(historyDirectory: dir);
      addTearDown(service.dispose);
      expect((await service.listPorts())['ports'], contains(port));
      expect((await service.scanDevices())['usable_ports'], contains(port));
      for (var i = 0; i < 2; i++) {
        await service.start(port: port, baud: 115200);
        expect(service.running, isTrue, reason: service.error);
        await Future<void>.delayed(const Duration(seconds: 3));
        await service.stop();
        expect(service.status, DeviceLogStatus.idle);
        expect(service.received, greaterThan(0));
        expect(service.parseErrors, 0);
        expect(service.frames.length, service.received);
        expect(
          service
              .exportText(selection: service.frames.take(1))
              .split('\n')
              .length,
          4,
        );
        expect(service.exportText(), contains(service.frames.last.raw));
        printOnFailure(service.error);
        stdout.writeln('Session ${i + 1}: ${service.received} frames');
      }
      final sessions = await service.history.list();
      expect(sessions, hasLength(2));
      final file = File.fromUri(
        dir.uri.resolve(sessions.first['name'] as String),
      );
      expect(await file.readAsString(), contains(service.frames.last.raw));
      expect(
        service.frames.map((f) => f.seq).toSet().length,
        service.frames.length,
      );
    });
  }
}
