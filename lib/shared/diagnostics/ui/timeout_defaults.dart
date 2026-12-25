import 'dart:io';

import '../../../core/app_support_paths.dart';

/// 各工具独立保存毫秒值。仅在用户选择设为默认或恢复时写盘。
class TimeoutDefaults {
  TimeoutDefaults(this.directory);
  static final local = TimeoutDefaults(
    AppSupportPaths.directory('network_timeouts'),
  );
  final Directory directory;

  File _file(String key) {
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(key)) {
      throw ArgumentError.value(key);
    }
    return File.fromUri(directory.uri.resolve('$key.ms'));
  }

  int? read(String key) {
    final file = _file(key);
    try {
      if (!file.existsSync() || file.lengthSync() > 12) return null;
      return int.tryParse(file.readAsStringSync().trim());
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> save(String key, int? milliseconds) async {
    final file = _file(key);
    if (milliseconds == null) {
      if (await file.exists()) await file.delete();
      return;
    }
    await directory.create(recursive: true);
    final tmp = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await tmp.writeAsString('$milliseconds', flush: true);
      await tmp.rename(file.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }
}
