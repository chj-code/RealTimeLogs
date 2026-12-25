import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../core/app_support_paths.dart';

class MqttLogEntry {
  MqttLogEntry(
    this.topic,
    this.payload, {
    this.qos = 0,
    this.retained = false,
    this.outgoing = false,
    this.note,
    DateTime? time,
  }) : time = time ?? DateTime.now();
  MqttLogEntry.note(String text) : this('', const [], note: text);
  final String topic;
  final List<int> payload;
  final int qos;
  final bool retained, outgoing;
  final String? note;
  final DateTime time;
  String get stamp =>
      time.toLocal().toIso8601String().substring(0, 23).replaceFirst('T', ' ');

  String encode() => jsonEncode({
    'time': time.toUtc().toIso8601String(),
    if (note != null)
      'note': note
    else ...{
      'topic': topic,
      'payload': base64Encode(payload),
      'qos': qos,
      'retained': retained,
      'outgoing': outgoing,
    },
  });

  factory MqttLogEntry.decode(String line) {
    final data = jsonDecode(line) as Map;
    return MqttLogEntry(
      data['topic'] ?? '',
      base64Decode(data['payload'] ?? ''),
      time: DateTime.parse(data['time']).toLocal(),
      note: data['note'],
      qos: data['qos'] ?? 0,
      retained: data['retained'] ?? false,
      outgoing: data['outgoing'] ?? false,
    );
  }
}

class MqttRun {
  MqttRun._(this.file, this.start, this.name, this._dataOffset);
  final int _dataOffset;
  bool _retired = false;
  int _written = 0;
  final File file;
  final DateTime start;
  final String name;
  String get title =>
      '${start.toIso8601String().substring(0, 19).replaceFirst("T", " ")} · $name';

  /// 从文件末尾按行分页，避免为查看最新消息而读入整轮日志。
  Future<({List<MqttLogEntry> rows, int before})> read({
    int? before,
    int count = 250,
  }) async {
    if (count <= 0) throw ArgumentError.value(count, 'count');
    final input = await file.open();
    try {
      var cursor = before ?? await input.length();
      final blocks = <Uint8List>[];
      var lines = 0;
      while (cursor > _dataOffset && lines <= count) {
        final size = min(cursor - _dataOffset, 65536);
        cursor -= size;
        await input.setPosition(cursor);
        final bytes = await input.read(size);
        // 异常退出时最后一行可能没有换行符，它也占用一条分页名额。
        if (blocks.isEmpty && bytes.isNotEmpty && bytes.last != 10) lines++;
        var first = 0;
        for (var i = bytes.length - 1; i >= 0; i--) {
          if (bytes[i] == 10 && ++lines > count) {
            first = i + 1;
            cursor += first;
            break;
          }
        }
        blocks.add(Uint8List.sublistView(bytes, first));
      }
      final buffer = BytesBuilder(copy: false);
      for (final block in blocks.reversed) {
        buffer.add(block);
      }
      final rows = <MqttLogEntry>[];
      for (final line in const LineSplitter().convert(
        utf8.decode(buffer.takeBytes(), allowMalformed: true),
      )) {
        if (line.isEmpty) continue;
        try {
          rows.add(MqttLogEntry.decode(line));
        } catch (_) {
          rows.add(MqttLogEntry.note('此条记录不完整'));
        }
      }
      return (rows: rows, before: cursor <= _dataOffset ? 0 : cursor);
    } finally {
      await input.close();
    }
  }
}

/// 一次手动连接对应一份日志。所有连接共享保留上限，自动重连继续写入同一份。
class MqttArchive {
  MqttArchive(this.directory);
  static final shared = MqttArchive(AppSupportPaths.directory('mqtt_history'));
  final Directory directory;
  static const limit = 20;
  final _buffer = <MqttRun, StringBuffer>{};
  final _runs = <String, MqttRun>{};
  final _retry = <MqttRun, String>{};
  static const _maxRetryBytes = 4 * 1024 * 1024;
  String? _writeWarning;
  Timer? _timer;
  Timer? _retryTimer;
  Future<void> _write = Future.value();
  int _last = 0;
  final warning = ValueNotifier<String?>(null);
  String? get error => warning.value;
  set error(String? text) => warning.value = text;

  List<File> _files() {
    if (!directory.existsSync()) return [];
    return directory
        .listSync(followLinks: false)
        .whereType<File>()
        .where(
          (f) => RegExp(r'^mqtt_\d+\.jsonl$').hasMatch(f.uri.pathSegments.last),
        )
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
  }

  MqttRun start(String name) {
    final now = DateTime.now();
    _last = max(_last + 1, now.microsecondsSinceEpoch);
    final header = jsonEncode({
      'session': name,
      'start': now.toIso8601String(),
    });
    final run = MqttRun._(
      File('${directory.path}${Platform.pathSeparator}mqtt_$_last.jsonl'),
      now,
      name,
      utf8.encode(header).length + 1,
    );
    _runs[run.file.path] = run;
    // 目录不可写时也限制内存中待重试的轮数。
    while (_runs.length > limit) {
      final oldest = _runs.remove(_runs.keys.first)!;
      oldest._retired = true;
      _retry.remove(oldest);
      _buffer.remove(oldest);
    }
    _buffer[run] = StringBuffer()..writeln(header);
    unawaited(_enqueue(starting: run));
    return run;
  }

  void add(MqttRun run, MqttLogEntry entry) {
    if (run._retired) return;
    final out = _buffer.putIfAbsent(run, StringBuffer.new)
      ..writeln(entry.encode());
    if (out.length >= 256 * 1024) {
      unawaited(flush());
    } else {
      _timer ??= Timer(const Duration(milliseconds: 750), flush);
    }
  }

  Future<void> flush() => _enqueue();

  // 串行化提交，每轮分开处理。某个文件被占用时，其他轮次仍可正常保存。
  Future<void> _enqueue({MqttRun? starting}) {
    _timer?.cancel();
    _timer = null;
    final batch = Map.of(_buffer);
    _buffer.clear();
    _write = _write.then((_) async {
      final hadRetry = _retry.isNotEmpty;
      final pending = {..._retry.keys, ...batch.keys};
      if (pending.isEmpty) return;
      for (final run in pending) {
        final retry = _retry.remove(run) ?? '';
        if (run._retired) continue;
        final text = retry + (batch[run]?.toString() ?? '');
        try {
          await directory.create(recursive: true);
          await _append(run, utf8.encode(text));
        } catch (e) {
          if (utf8.encode(text).length <= _maxRetryBytes) {
            _retry[run] = text;
            _writeWarning = 'MQTT 日志写入失败，下次保存时重试 · $e';
            error = _writeWarning;
          } else {
            run._retired = true;
            _runs.remove(run.file.path);
            error = 'MQTT 日志写入失败，待写内容超过 4 MiB，本轮已停止保存 · $e';
          }
        }
      }
      if (_retry.isEmpty) {
        _retryTimer?.cancel();
        _retryTimer = null;
        if (error == _writeWarning) error = null;
        _writeWarning = null;
      } else if (batch.isNotEmpty) {
        // 即使没有后续流量也补写一次，持续故障时避免空闲轮询。
        _retryTimer ??= Timer(const Duration(seconds: 2), () {
          _retryTimer = null;
          unawaited(flush());
        });
      }
      if (starting != null || hadRetry) {
        try {
          for (final file in _files().skip(limit)) {
            await file.delete();
            final old = _runs.remove(file.path);
            if (old != null) {
              old._retired = true;
              _retry.remove(old);
            }
          }
        } catch (e) {
          error = '清理 MQTT 历史失败 · $e';
        }
      }
    });
    return _write;
  }

  Future<void> _append(MqttRun run, Uint8List bytes) async {
    final file = run.file;
    if (run._written > 0 && !await file.exists()) {
      throw FileSystemException('历史文件暂不可用', file.path);
    }
    final handle = await file.open(mode: FileMode.append);
    try {
      final start = await handle.length();
      if (start != run._written) {
        throw FileSystemException('历史文件长度已变化', file.path);
      }
      try {
        await handle.writeFrom(bytes);
        await handle.flush();
        run._written += bytes.length;
      } catch (_) {
        // 尽量回滚半条写入，避免重试时在残缺的 JSON 后拼接下一条记录。
        await handle.truncate(start);
        rethrow;
      }
    } finally {
      await handle.close();
    }
  }

  Future<List<MqttRun>> list() async {
    await flush();
    final result = <MqttRun>[];
    for (final file in _files().take(limit)) {
      try {
        final line = await file
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        final header = jsonDecode(line);
        result.add(
          MqttRun._(
            file,
            DateTime.parse(header['start']),
            header['session'],
            utf8.encode(line).length + 1,
          ),
        );
      } catch (_) {
        error = '部分 MQTT 历史无法读取';
      }
    }
    return result;
  }
}
