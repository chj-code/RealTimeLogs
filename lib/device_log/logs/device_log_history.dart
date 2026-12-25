import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../core/app_support_paths.dart';

/// 串口原文按采集会话记录。只在有数据时启动一次性定时器，保存与界面筛选无关。
class DeviceLogHistory {
  DeviceLogHistory({Directory? root, this.onError})
    : root = root ?? AppSupportPaths.directory('device_logs');

  final Directory root;
  final void Function()? onError;
  static const _batchSize = 64 * 1024;
  static const _partSize = 4 * 1024 * 1024;
  static const _pageSize = 64 * 1024;
  static final _name = RegExp(
    r'^serial_(\d{16})_(\d+)_(\d+)_([a-zA-Z0-9._-]+)\.log$',
  );
  final _pending = BytesBuilder(copy: false);
  Future<void> _writes = Future.value();
  Timer? _timer;
  File? _file;
  int _size = 0;
  int _lastStamp = 0;
  bool _enabled = true;
  bool get enabled => _enabled;
  String error = '';

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    if (!value) {
      await finish();
    } else {
      error = '';
    }
  }

  void add(String port, int baud, String time, String raw) {
    if (!_enabled) return;
    final line = utf8.encode('[$time] $raw\n');
    if (_file != null && _size + line.length > _partSize) {
      unawaited(finish());
    }
    if (_file == null) {
      final now = DateTime.now();
      _lastStamp = max(_lastStamp + 1, now.microsecondsSinceEpoch);
      final label = port
          .split(RegExp(r'[/\\]'))
          .last
          .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final name = 'serial_${_lastStamp}_${pid}_${baud}_$label.log';
      _file = File.fromUri(root.uri.resolve(name));
      final header = utf8.encode(
        '# ${now.toIso8601String()} port=$port baud=$baud\n',
      );
      _pending.add(header);
      _size = header.length;
    }
    _pending.add(line);
    _size += line.length;
    if (_pending.length >= _batchSize) {
      unawaited(_flush());
    } else {
      _timer ??= Timer(const Duration(seconds: 3), _flush);
    }
  }

  Future<void> _flush() {
    _timer?.cancel();
    _timer = null;
    final file = _file;
    if (file == null || _pending.isEmpty) return _writes;
    final bytes = _pending.takeBytes();
    final first = _size == bytes.length;
    // 先取走本批，后续串口输入可继续累积；不同批次严格按接收顺序追加。
    return _writes = _writes.then((_) async {
      if (error.isNotEmpty) return;
      try {
        if (first) {
          await root.create(recursive: true);
          await file.create(exclusive: true);
        }
        await file.writeAsBytes(bytes, mode: FileMode.append);
      } on FileSystemException catch (e) {
        error = '日志自动保存失败，请检查磁盘空间和目录权限后重新勾选：$e';
        _enabled = false;
        _timer?.cancel();
        _timer = null;
        _pending.clear();
        _file = null;
        onError?.call();
      }
    });
  }

  Future<void> finish() {
    final done = _flush();
    _file = null;
    _size = 0;
    return done;
  }

  Future<List<Map<String, dynamic>>> list() async {
    await _flush();
    final items = <Map<String, dynamic>>[];
    if (!await root.exists()) return items;
    await for (final file in root.list(followLinks: false)) {
      if (file is! File) continue;
      final name = file.uri.pathSegments.last;
      final match = _name.firstMatch(name);
      if (match == null) continue;
      final stamp = DateTime.fromMicrosecondsSinceEpoch(int.parse(match[1]!));
      final stat = await file.stat();
      if (stat.size <= 0) continue;
      items.add({
        'name': name,
        'time': stamp.toString().substring(0, 19),
        'baud': match[3],
        'port': match[4],
        'size': stat.size,
        'active': file.path == _file?.path,
      });
    }
    items.sort((a, b) => (b['name'] as String).compareTo(a['name'] as String));
    return items;
  }

  /// 只接受本目录生成的文件名。按换行字节分页，不拆分多字节字符。
  Future<Map<String, dynamic>> read(String name, int offset) async {
    if (!_name.hasMatch(name) || offset < 0) {
      throw const FormatException('无效的历史日志');
    }
    final file = File.fromUri(root.uri.resolve(name));
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FileSystemException('历史日志不存在或已移动');
    }
    final handle = await file.open();
    try {
      final length = await handle.length();
      if (offset > length) throw const FormatException('日志已变化，请刷新列表');
      await handle.setPosition(offset);
      final bytes = await handle.read(_pageSize);
      var end = bytes.length;
      if (offset + end < length) {
        end = bytes.lastIndexOf(10) + 1;
        if (end == 0) throw const FormatException('日志单行过长，请在文件夹中查看');
      }
      return {
        'text': utf8.decode(
          Uint8List.sublistView(bytes, 0, end),
          allowMalformed: true,
        ),
        'next': offset + end < length ? offset + end : null,
      };
    } finally {
      await handle.close();
    }
  }
}
