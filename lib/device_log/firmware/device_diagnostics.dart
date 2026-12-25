import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../core/app_process_registry.dart';

/// 每次连接或导入单独计数，不存储可能包含凭据的原始日志。
class BootIssues {
  static final _rules = [
    (
      RegExp(r'invalid header:\s*0x[fF]{8}', caseSensitive: false),
      '启动镜像头空白',
      '检查引导程序起点、空白区域及 Flash 加密状态。',
    ),
    (
      RegExp(
        r'WDT.*RST|watchdog.*(?:trigger|timeout)|task_wdt:.*trigger',
        caseSensitive: false,
      ),
      '看门狗异常',
      '检查阻塞任务、死循环和复位前的输出。',
    ),
    (
      RegExp(r'brownout|BROWN_OUT_RESET', caseSensitive: false),
      '疑似供电异常',
      '检查供电电压、电源线和启动时的峰值电流。',
    ),
    (
      RegExp(
        r'Guru Meditation Error|panic(ed)?\b.*(?:abort|exception)',
        caseSensitive: false,
      ),
      '程序崩溃',
      '使用同一版本的 ELF 文件解析异常栈。',
    ),
    (
      RegExp(r'stack overflow|stack canary', caseSensitive: false),
      '任务栈异常',
      '检查对应任务的栈大小和递归调用。',
    ),
    (
      RegExp(r'CORRUPT HEAP|heap corruption', caseSensitive: false),
      '堆内存损坏',
      '检查越界写入和重复释放。',
    ),
    (
      RegExp(
        r'no bootable app|invalid partition table|partition table.*invalid',
        caseSensitive: false,
      ),
      '应用或分区异常',
      '检查分区表、启动目标和对应镜像。',
    ),
    (
      RegExp(r'\brst:\s*0x[0-9a-f]+', caseSensitive: false),
      '检测到复位记录',
      '偶尔复位可能由打开串口引起，连续出现时请检查启动过程。',
    ),
  ];
  final _events = <String, Map<String, dynamic>>{};
  List<Map<String, dynamic>> get rows => _events.values.toList();
  void clear() => _events.clear();
  void add(String raw, String time) {
    for (final (pattern, title, advice) in _rules) {
      if (!pattern.hasMatch(raw)) continue;
      final item = _events.putIfAbsent(
        title,
        () => {'title': title, 'count': 0, 'first': time, 'advice': advice},
      );
      item['count']++;
      item['last'] = time;
      break;
    }
  }
}

/// 只保留设备摘要与已实际发起的操作。串口号可能复用，不能充当芯片身份。
class DeviceJournal {
  DeviceJournal(this.file);
  final File file;
  final devices = <Map<String, dynamic>>[];
  final flashes = <Map<String, dynamic>>[];
  Future<void> _pending = Future.value();
  Future<void> get saved => _pending;
  String error = '';
  static String get now => DateTime.now().toString().substring(0, 19);
  Future<void> load() async {
    try {
      if (!await file.exists()) return;
      final data = jsonDecode(await file.readAsString()) as Map;
      devices.addAll(
        (data['devices'] as List).whereType<Map<String, dynamic>>().take(60),
      );
      flashes.addAll(
        (data['flashes'] as List).whereType<Map<String, dynamic>>().take(200),
      );
    } catch (_) {
      error = '本地档案读取失败，已保留原文件';
    }
  }

  Future<void> observe(Map info) async {
    final mac = '${info['mac'] ?? ''}'.toLowerCase();
    if (info['offline'] == true ||
        !RegExp(r'^(?:[a-f0-9]{2}:){5}[a-f0-9]{2}$').hasMatch(mac)) {
      return;
    }
    final apps = (info['parts'] as List? ?? []).whereType<Map>().where(
      (p) => p['target'] == true,
    );
    final app = apps.firstOrNull;
    final old = devices.where((d) => d['mac'] == mac).firstOrNull;
    devices.removeWhere((d) => d['mac'] == mac);
    devices.insert(0, {
      ...?old,
      'mac': mac,
      'port': info['source'],
      'time': now,
      if (info['chip'] != null) 'chip': info['chip'],
      if (info['size'] != null) ...{
        'size': info['size'],
        'version': app?['version'],
        'project': app?['project'],
        'target': info['target'],
        'sha256': info['sha256'],
        'sampled': now,
      },
    });
    if (devices.length > 60) devices.removeLast();
    await _save();
  }

  Future<void> record(Map<String, dynamic> entry) {
    flashes.insert(0, {'time': now, ...entry});
    if (flashes.length > 200) flashes.removeLast();
    return _save();
  }

  Future<void> _save() {
    final data = jsonEncode({'devices': devices, 'flashes': flashes});
    return _pending = _pending.then((_) async {
      if (error.isNotEmpty) return;
      try {
        await file.parent.create(recursive: true);
        final temp = File('${file.path}.$pid.tmp');
        await temp.writeAsString(data, flush: true);
        await temp.rename(file.path);
      } on FileSystemException {
        error = '设备档案保存失败，请检查目录权限和磁盘空间';
      }
    });
  }
}

/// 读取被动日志与读取 Flash 分离。仅把结构化摘要交给 WebView。
class DeviceDiagnostics {
  Map<String, dynamic> report = {};
  Uint8List? bytes;
  Process? _process;
  bool busy = false;
  bool _cancelled = false;
  int? percent;
  final _elapsed = Stopwatch();
  int get elapsedSeconds => _elapsed.elapsed.inSeconds;
  int progressSeconds = 0;
  bool readingFile = false;

  void clear() {
    report = {};
    bytes = null;
    percent = null;
  }

  Uint8List backup(String selection) {
    final data = bytes;
    if (data == null) throw StateError('请先读取或导入快照');
    if (selection == 'full') return data;
    if (report['tableOk'] != true) throw StateError('分区表未通过校验');
    if (selection == 'table') {
      return Uint8List.sublistView(data, 0x8000, 0x9000);
    }
    for (final part in report['parts']) {
      if (part['kind'] != 0 || selection != '${part['offset']}') continue;
      final offset = part['offset'] as int;
      final size = part['size'] as int;
      if (offset >= 0 && size > 0 && offset + size <= data.length) {
        return Uint8List.sublistView(data, offset, offset + size);
      }
    }
    throw StateError('无法备份该分区');
  }

  Future<void> cancel() async {
    _cancelled = true;
    final process = _process;
    if (process == null) return;
    try {
      await process.stdin.close();
    } catch (_) {}
  }

  Future<void> read({
    required List<String> command,
    required Map<String, String> environment,
    required String port,
    required int baud,
    required void Function() changed,
    bool rom = false,
    File? offline,
    File? reference,
  }) async {
    if (busy) throw StateError('诊断进行中');
    _cancelled = false;
    busy = true;
    readingFile = offline != null;
    progressSeconds = 0;
    _elapsed
      ..reset()
      ..start();
    clear();
    changed();
    Directory? temp;
    Timer? deadline;
    try {
      temp = await Directory.systemTemp.createTemp('fac-diagnosis-');
      final snapshot = File.fromUri(temp.uri.resolve('snapshot.bin'));
      if (offline != null) {
        if (await offline.length() > 128 * 1024 * 1024) {
          throw StateError('文件超过 128 MiB');
        }
        await offline.copy(snapshot.path);
      }
      if (_cancelled) return;
      final process = await Process.start(command.first, [
        ...command.skip(1),
        if (offline == null) ...[
          if (rom) '--rom-read',
          '--read-snapshot',
          snapshot.path,
          '-p',
          port,
          '-b',
          '$baud',
          '--managed',
        ] else ...[
          '--offline-flash',
          snapshot.path,
        ],
        if (reference != null) ...['--reference', reference.path],
      ], environment: environment);
      _process = process;
      AppProcessRegistry.instance.register(process, 'flash');
      if (_cancelled) unawaited(cancel());
      var timedOut = false;
      // 低速读回可能持续数十分钟。相同或倒退的进度不能延长等待。
      void watchProgress() {
        deadline?.cancel();
        deadline = Timer(const Duration(minutes: 15), () {
          timedOut = true;
          unawaited(cancel());
        });
      }

      watchProgress();
      final stderrDone = process.stderr.drain<void>();
      Map<String, dynamic>? result;
      String? error;
      await for (final line
          in process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        final event = jsonDecode(line) as Map<String, dynamic>;
        switch (event['type']) {
          case 'read_progress':
            final next = event['percent'];
            if (next is! int || next <= (percent ?? -1) || next > 100) continue;
            percent = next;
            progressSeconds = elapsedSeconds;
            watchProgress();
            changed();
          case 'diagnostics':
            result = event;
          case 'error':
            error = event['message'] as String;
        }
      }
      final code = await process.exitCode;
      await stderrDone;
      if (timedOut) {
        throw StateError(
          readingFile ? '本地备份分析超时' : '读取超时，连续 15 分钟没有新进度，请检查串口连接',
        );
      }
      if (_cancelled) return;
      if (code != 0 || result == null) throw StateError(error ?? '未获得完整的诊断结果');
      final data = await snapshot.readAsBytes();
      if (data.length != result['size']) throw StateError('快照长度不一致');
      if (_cancelled) return;
      bytes = data;
      report = {
        ...result,
        if (offline != null) 'source': offline.uri.pathSegments.last,
        'time': DeviceJournal.now,
      };
    } finally {
      deadline?.cancel();
      final process = _process;
      if (process != null) {
        try {
          await process.stdin.close();
        } catch (_) {}
        await process.exitCode.timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            process.kill();
            return -1;
          },
        );
        AppProcessRegistry.instance.unregister(process.pid);
      }
      _process = null;
      _elapsed.stop();
      readingFile = false;
      busy = false;
      percent = null;
      changed();
      if (temp != null && await temp.exists()) {
        await temp.delete(recursive: true);
      }
    }
  }
}
