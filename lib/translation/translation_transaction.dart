import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'translation_paths.dart';

/// A durable redo journal protects the entire set of translation JSON files.
/// Readers share the lock and finish interrupted writes before loading a snapshot.
class TranslationTransaction {
  static final _pending = <String, Future<void>>{};
  static Future<T> run<T>(String root, Future<T> Function() action) {
    final operation = (_pending[root] ?? Future<void>.value()).then((_) async {
      if (!await Directory('$root/localization').exists()) {
        throw StateError('所选目录没有 localization');
      }
      final directory = Directory('$root/localization/.console-state');
      await directory.create(recursive: true);
      final lock = await File(
        '${directory.path}/write.lock',
      ).open(mode: FileMode.append);
      await lock.lock(FileLock.blockingExclusive);
      try {
        await recover(root);
        return await action();
      } finally {
        await lock.unlock();
        await lock.close();
      }
    });
    _pending[root] = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  static Future<File> checkedFile(String root, String relative) async {
    if (!RegExp(
      r'^localization/(?:[A-Za-z][A-Za-z0-9]*\.json|metadata/reviews\.json)$',
    ).hasMatch(relative)) {
      throw StateError('无效翻译事务路径：$relative');
    }
    final file = File('$root/$relative');
    await file.parent.create(recursive: true);
    final base = await Directory(root).resolveSymbolicLinks();
    if (!isPathInside(await file.parent.resolveSymbolicLinks(), base)) {
      throw StateError('写入目录越出项目');
    }
    if (await file.exists() &&
        !isPathInside(await file.resolveSymbolicLinks(), base)) {
      throw StateError('写入文件越出项目');
    }
    return file;
  }

  static Future<void> write(String root, Map<String, String> writes) async {
    final records = <Map<String, dynamic>>[];
    for (final entry in writes.entries) {
      final file = await checkedFile(root, entry.key);
      records.add({
        'path': entry.key,
        'before': await file.exists() ? await file.readAsString() : null,
        'after': entry.value,
      });
    }
    final journal = File('$root/localization/.console-state/transaction.json');
    final temporary = File('${journal.path}.tmp');
    await temporary.writeAsString(jsonEncode(records), flush: true);
    await temporary.rename(journal.path);
    await recover(root);
  }

  static Future<void> recover(String root) async {
    final journal = File('$root/localization/.console-state/transaction.json');
    if (await journal.exists()) {
      final records = jsonDecode(await journal.readAsString()) as List;
      // Preflight every entry before changing any file; never overwrite an external edit.
      for (final record in records) {
        final file = await checkedFile(root, record['path'] as String);
        final current = await file.exists() ? await file.readAsString() : null;
        if (current != null &&
            current != record['before'] &&
            current != record['after']) {
          throw StateError('保存恢复遇到外部修改：${record['path']}；事务和原内容已保留，请先备份处理');
        }
        jsonDecode(record['after'] as String);
      }
      for (final record in records) {
        final file = await checkedFile(root, record['path'] as String);
        final temporary = File('${file.path}.console-tmp');
        final backup = File('${file.path}.console-old');
        await temporary.writeAsString(record['after'] as String, flush: true);
        if (Platform.isWindows && await file.exists()) {
          if (await backup.exists()) await backup.delete();
          await file.rename(backup.path);
        }
        await temporary.rename(file.path);
      }
      // A remaining journal is safe to replay after any interruption, including cleanup.
      for (final record in records) {
        final backup = File('$root/${record['path']}.console-old');
        if (await backup.exists()) await backup.delete();
      }
      await journal.delete();
    }
    // Recover a missing module left by the former delete-then-rename implementation.
    final directory = Directory('$root/localization');
    if (!await directory.exists()) return;
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || !entity.path.endsWith('.json.console-tmp')) {
        continue;
      }
      final relative = entity.path
          .substring(root.length + 1)
          .replaceAll(Platform.pathSeparator, '/')
          .replaceFirst(RegExp(r'\.console-tmp$'), '');
      final destination = await checkedFile(root, relative);
      if (!await destination.exists()) {
        jsonDecode(await entity.readAsString());
        await entity.rename(destination.path);
      }
    }
  }
}
