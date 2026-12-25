import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../core/app_support_paths.dart';

/// 开发工具页的本机状态：上次打开的工具与各工具的输入内容。
class ToolsStore {
  ToolsStore([File? file])
    : file =
          file ??
          AppSupportPaths.file('tools${Platform.pathSeparator}state.json');

  final File file;
  Future<void> _queue = Future.value();

  /// 单次落盘上限；超出时由网页端裁剪大字段后再保存。
  static const maxBytes = 16 * 1024 * 1024;

  Future<Map<String, dynamic>> read() async {
    try {
      final path = file.path;
      return await Isolate.run(() => ToolsStore(File(path))._readLocal());
    } on FileSystemException {
      return {};
    }
  }

  Future<void> get pending => _queue;

  Future<void> _persist(String text) async {
    if (text.length > maxBytes || utf8.encode(text).length > maxBytes) {
      throw StateError('工具内容超过 16 MB，请先导出或精简');
    }
    await file.parent.create(recursive: true);
    final temporary = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await temporary.writeAsString(text, flush: true);
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> write(Map<String, dynamic> data) {
    final text = jsonEncode(data);
    return _queue = _queue.catchError((_) {}).then((_) => _persist(text));
  }

  // 读、合并、写入都在同一队列中，避免切换工具时覆盖刚保存的输入。
  Future<void> update(Map<String, dynamic> patch) {
    final snapshot = Map<String, dynamic>.of(patch);
    final path = file.path;
    return _queue = _queue
        .catchError((_) {})
        .then((_) => _merge(path, snapshot));
  }

  // 大草稿的反序列化、合并、编码和写盘均在后台执行。
  static Future<void> _merge(String path, Map<String, dynamic> patch) =>
      Isolate.run(() async {
        final store = ToolsStore(File(path));
        await store.file.parent.create(recursive: true);
        final lock = await File('$path.lock').open(mode: FileMode.append);
        try {
          await lock.lock(FileLock.blockingExclusive);
          final data = await store._readLocal();
          final merged = {...data, ...patch};
          // 被网页省略的超限字段沿用上次成功保存的版本。
          final web = patch['web'];
          if (web is Map && web['skipped'] is List && web['fields'] is Map) {
            final old = data['web'];
            final previous = old is Map ? old['fields'] : null;
            final fields = Map<String, dynamic>.from(web['fields'] as Map);
            if (previous is Map) {
              for (final key in (web['skipped'] as List).whereType<String>()) {
                if (previous.containsKey(key)) fields[key] = previous[key];
              }
            }
            merged['web'] = {...web, 'fields': fields}..remove('skipped');
          }
          await store._persist(jsonEncode(merged));
        } finally {
          await lock.close();
        }
      });

  Future<Map<String, dynamic>> _readLocal() async {
    if (!await file.exists() || await file.length() > maxBytes) return {};
    try {
      final raw = jsonDecode(await file.readAsString());
      return raw is Map<String, dynamic> ? raw : {};
    } on FormatException {
      return {};
    }
  }
}
