import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'translation_python.dart';

/// 翻译 Excel 导入导出；标准库实现，不新增运行时依赖。
class TranslationExcel {
  TranslationExcel._();

  static const _assetPath = 'tool/export_translation_xlsx.py';

  static Future<File> _resolveScript(Directory workDir) async {
    final local = File('${Directory.current.path}/$_assetPath');
    if (await local.exists()) return local;
    final bundled = File('${workDir.path}/export_translation_xlsx.py');
    final source = await rootBundle.loadString(_assetPath);
    await bundled.writeAsString(source, flush: true);
    return bundled;
  }

  static Future<Uint8List> buildWorkbook(
    List<Map<String, dynamic>> sheets, {
    String python = 'python3',
  }) async {
    return _workbookOperation(
      {'format': 'translation-excel-v1', 'sheets': sheets},
      null,
      python,
    );
  }

  static Future<List<Map<String, dynamic>>> readWorkbook(
    Uint8List bytes, {
    String python = 'python3',
  }) async {
    final result = await _workbookOperation(null, bytes, python);
    final decoded = jsonDecode(utf8.decode(result)) as Map;
    return (decoded['rows'] as List)
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList();
  }

  static Future<Uint8List> _workbookOperation(
    Map<String, dynamic>? data,
    Uint8List? bytes,
    String python,
  ) async {
    final dir = await Directory.systemTemp.createTemp('fac_translation_excel_');
    Process? process;
    try {
      final script = await _resolveScript(dir);
      final input = File('${dir.path}/input');
      final output = File('${dir.path}/output');
      if (bytes != null) {
        await input.writeAsBytes(bytes);
      } else {
        await input.writeAsString(jsonEncode(data));
      }
      final command = await TranslationPython.command(python);
      process = await Process.start(command.first, [
        ...command.skip(1),
        script.path,
        if (bytes != null) '--import',
        input.path,
        output.path,
      ], environment: TranslationPython.environment);
      final stdoutFuture = process.stdout.transform(utf8.decoder).join();
      final stderrFuture = process.stderr.transform(utf8.decoder).join();
      final code = await process.exitCode.timeout(const Duration(seconds: 60));
      final out = await stdoutFuture, error = await stderrFuture;
      if (code != 0) {
        throw FormatException(error.trim().isEmpty ? out : error.trim());
      }
      return await output.readAsBytes();
    } finally {
      process?.kill();
      await dir.delete(recursive: true);
    }
  }

  static Future<Uint8List> buildKeyZhEn(
    Map<String, Map<String, dynamic>> entries, {
    String python = 'python3',
  }) async {
    final dir = await Directory.systemTemp.createTemp('fac_xlsx_');
    try {
      final script = await _resolveScript(dir);
      final jsonPath = '${dir.path}/entries.json';
      final outPath = '${dir.path}/translations.xlsx';
      final payload = <String, Map<String, String>>{
        for (final item in entries.entries)
          item.key: {
            'zh': '${item.value['zh'] ?? ''}',
            'en': item.value['mode'] == 'plural'
                ? '单数：${(item.value['plural'] as Map)['one']}\n复数：${(item.value['plural'] as Map)['other']}'
                : '${item.value['en'] ?? ''}',
          },
      };
      await File(jsonPath).writeAsString(jsonEncode(payload), flush: true);
      final command = await TranslationPython.command(python);
      final process = await Process.start(command.first, [
        ...command.skip(1),
        script.path,
        jsonPath,
        outPath,
      ], environment: TranslationPython.environment);
      final stdoutFuture = process.stdout.transform(utf8.decoder).join();
      final stderrFuture = process.stderr.transform(utf8.decoder).join();
      final code = await process.exitCode;
      final out = await stdoutFuture;
      final err = await stderrFuture;
      if (code != 0) {
        throw StateError('生成精简 Excel 失败（退出码 $code）\n$out$err');
      }
      final bytes = await File(outPath).readAsBytes();
      if (bytes.isEmpty) throw StateError('生成的 Excel 为空');
      return Uint8List.fromList(bytes);
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }
}
