import 'dart:convert';
import 'dart:io';

/// Serialize writes and retain the previous complete file during replacement.
class TranslationCheckpoint {
  TranslationCheckpoint(this.file);
  final File file;
  Future<void> _pending = Future.value();
  Future<void> write(Object data) {
    final text = jsonEncode(data);
    final operation = _pending.then((_) async {
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      final backup = File('${file.path}.bak');
      await temporary.writeAsString(text, flush: true);
      if (await file.exists()) {
        if (await backup.exists()) await backup.delete();
        await file.rename(backup.path);
      }
      // Windows 不能 rename 覆盖已有目标；上面已移走主文件。
      if (await file.exists()) await file.delete();
      await temporary.rename(file.path);
    });
    _pending = operation.catchError((Object _) {});
    return operation;
  }

  Future<dynamic> read() async {
    await _pending;
    Object? failure;
    for (final source in [file, File('${file.path}.bak')]) {
      if (!await source.exists()) continue;
      try {
        return jsonDecode(await source.readAsString());
      } catch (error) {
        failure = error;
      }
    }
    if (failure != null) throw StateError('本地恢复文件读取失败：$failure');
    return null;
  }
}
