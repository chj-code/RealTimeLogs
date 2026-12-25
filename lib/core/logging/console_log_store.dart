import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../app_support_paths.dart';

/// 控制台自检日志落盘：与手机 App 日志、received_logs 完全分离。
class ConsoleLogStore {
  ConsoleLogStore({Directory? root}) : root = root ?? defaultRoot;

  final Directory root;

  static Directory get defaultRoot =>
      AppSupportPaths.directory('console_logs');

  /// 单会话体积上限；超过后本会话停止追加（保留已有内容）。
  static const maxSessionBytes = 16 * 1024 * 1024;

  /// 历史总容量软上限，超出时删最旧会话（不含当前写入文件）。
  static const maxTotalBytes = 200 * 1024 * 1024;

  File? _current;
  String? _sessionId;
  int _nextId = 1;
  int _currentBytes = 0;
  bool _full = false;
  Future<void> _queue = Future.value();

  String? get sessionId => _sessionId;
  File? get currentFile => _current;

  Future<File> startSession() {
    return _enqueue(() async {
      await root.create(recursive: true);
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}_'
          '${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final suffix = Random().nextInt(0xffff).toRadixString(16).padLeft(4, '0');
      _sessionId = '${stamp}_$suffix';
      _current = File('${root.path}${Platform.pathSeparator}$_sessionId.jsonl');
      _nextId = 1;
      _currentBytes = 0;
      _full = false;
      await _trimOldSessions();
      return _current!;
    });
  }

  Future<void> append({
    required String level,
    required String module,
    required String message,
    Object? data,
  }) {
    return _enqueue(() async {
      final file = _current;
      final session = _sessionId;
      if (file == null || session == null || _full) return;
      final entry = <String, Object?>{
        'id': _nextId++,
        'time': DateTime.now().toIso8601String(),
        'type': 'console',
        'level': level,
        'module': module,
        'message': message,
        'session': session,
        if (data != null) 'data': data is String ? data : '$data',
      };
      final line = '${jsonEncode(entry)}\n';
      final bytes = utf8.encode(line);
      if (_currentBytes + bytes.length > maxSessionBytes) {
        _full = true;
        return;
      }
      await file.parent.create(recursive: true);
      // 不在每行 flush：C 盘紧张时同步刷盘会拖慢整机（拖窗口时尤其明显）。
      await file.writeAsBytes(bytes, mode: FileMode.append, flush: false);
      _currentBytes += bytes.length;
    });
  }

  Future<List<ConsoleLogSessionInfo>> listSessions() async {
    if (!await root.exists()) return [];
    final files = await root
        .list()
        .where((e) => e is File && e.path.endsWith('.jsonl'))
        .cast<File>()
        .toList();
    final items = <ConsoleLogSessionInfo>[];
    for (final file in files) {
      final stat = await file.stat();
      items.add(
        ConsoleLogSessionInfo(
          file: file,
          name: file.uri.pathSegments.last,
          bytes: stat.size,
          modified: stat.modified,
          isCurrent: _current != null && file.path == _current!.path,
        ),
      );
    }
    items.sort((a, b) => b.modified.compareTo(a.modified));
    return items;
  }

  Future<void> deleteSession(File file) {
    return _enqueue(() async {
      if (_current != null && file.path == _current!.path) {
        throw StateError('不能删除当前正在写入的会话，请重启应用后再删');
      }
      if (await file.exists()) await file.delete();
    });
  }

  Future<int> deleteAllExceptCurrent() {
    return _enqueue(() async {
      var removed = 0;
      for (final item in await listSessions()) {
        if (item.isCurrent) continue;
        if (await item.file.exists()) {
          await item.file.delete();
          removed++;
        }
      }
      return removed;
    });
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _trimOldSessions() async {
    final items = await listSessions();
    var total = items.fold<int>(0, (sum, item) => sum + item.bytes);
    for (final item in items.reversed) {
      if (total <= maxTotalBytes) break;
      if (item.isCurrent) continue;
      if (await item.file.exists()) {
        total -= item.bytes;
        await item.file.delete();
      }
    }
  }
}

class ConsoleLogSessionInfo {
  const ConsoleLogSessionInfo({
    required this.file,
    required this.name,
    required this.bytes,
    required this.modified,
    required this.isCurrent,
  });

  final File file;
  final String name;
  final int bytes;
  final DateTime modified;
  final bool isCurrent;
}
