import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'translation_python.dart';

/// 生成仅含 key / 中文 / 英文 三列的最小 xlsx（标准库 zipfile，不依赖 openpyxl）。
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
