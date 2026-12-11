import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../translation/translation_python.dart';

/// Independent process; does not evaluate or write the selected project's Dart.
class DartTranslationReader {
  Process? _process;
  int _revision = 0;

  void cancel() {
    _revision++;
    _process?.kill();
    _process = null;
  }

  Future<Map<String, dynamic>> read(
    String root, {
    String? sdk,
    String python = 'python3',
    bool risks = false,
  }) async {
    cancel();
    final revision = _revision;
    final script = File('$root/tool/l10n/dart_source.py');
    if (!await script.exists()) {
      throw StateError('项目缺少 tool/l10n/dart_source.py，请先更新项目翻译工具');
    }
    final command = await TranslationPython.command(python);
    if (revision != _revision) throw StateError('读取已取消');
    final process = await Process.start(
      command.first,
      [
        ...command.skip(1),
        script.path,
        if (risks) '--risk',
        '--root',
        root,
        if (sdk != null && sdk.isNotEmpty) ...['--flutter-sdk', sdk],
      ],
      workingDirectory: root,
      environment: TranslationPython.environment,
    );
    if (revision != _revision) {
      process.kill();
      throw StateError('读取已取消');
    }
    _process = process;
    final out = process.stdout.transform(utf8.decoder).join();
    final err = process.stderr.transform(utf8.decoder).join();
    try {
      final code = await process.exitCode.timeout(const Duration(seconds: 150));
      final output = await out, error = await err;
      if (revision != _revision) throw StateError('读取已取消');
      if (code != 0) throw StateError(error.trim().isEmpty ? output : error);
      final result = Map<String, dynamic>.from(jsonDecode(output) as Map);
      if (result['format'] != 2 || result['entries'] is! Map) {
        throw const FormatException('翻译数据格式不匹配，请同步更新项目提取工具与桌面端');
      }
      return result;
    } finally {
      process.kill();
      if (identical(_process, process)) _process = null;
    }
  }
}
