import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_reader.dart';

void main() {
  test('缺失提取工具时报告明确错误', () async {
    final dir = await Directory.systemTemp.createTemp('translation-reader-');
    final reader = DartTranslationReader();
    try {
      await expectLater(reader.read(dir.path), throwsA(isA<StateError>()));
    } finally {
      reader.cancel();
      await dir.delete(recursive: true);
    }
  });
  test('拒绝旧版提取协议，不进行兼容转换', () async {
    final dir = await Directory.systemTemp.createTemp('translation-reader-');
    final reader = DartTranslationReader();
    try {
      final script = File('${dir.path}/tool/l10n/dart_source.py');
      await script.parent.create(recursive: true);
      await script.writeAsString('print(\'{"format":1,"entries":{}}\')');
      await expectLater(reader.read(dir.path), throwsA(isA<FormatException>()));
    } finally {
      reader.cancel();
      await dir.delete(recursive: true);
    }
  });
  test('风险检测通过独立进程传递 risk 参数', () async {
    final dir = await Directory.systemTemp.createTemp('translation-risk-');
    final reader = DartTranslationReader();
    try {
      final script = File('${dir.path}/tool/l10n/dart_source.py');
      await script.parent.create(recursive: true);
      await script.writeAsString(
        'import json, sys\nassert "--risk" in sys.argv\nprint(json.dumps({"format":2,"entries":{},"risks":[]}))',
      );
      final result = await reader.read(dir.path, risks: true);
      expect(result['risks'], isEmpty);
    } finally {
      reader.cancel();
      await dir.delete(recursive: true);
    }
  });
  test('通过独立进程读取 UTF-8 JSON，不写入翻译源', () async {
    final dir = await Directory.systemTemp.createTemp('translation-reader-');
    final reader = DartTranslationReader();
    try {
      final script = File('${dir.path}/tool/l10n/dart_source.py');
      await script.parent.create(recursive: true);
      const content =
          'import json\nprint(json.dumps({"format":2,"entries":{"account.title":{"zh":"标题","en":"Title"}}},ensure_ascii=False))\n';
      await script.writeAsString(content);
      final result = await reader.read(dir.path);
      expect(result['entries']['account.title']['zh'], '标题');
      expect(await script.readAsString(), content);
    } finally {
      reader.cancel();
      await dir.delete(recursive: true);
    }
  });
}
