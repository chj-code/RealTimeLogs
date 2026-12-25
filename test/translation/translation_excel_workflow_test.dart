import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_excel.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_editor.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_excel.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final app = Platform.environment['FAC_TEST_APP'];
  test(
    'Excel 导入先存桌面草稿，确认保存才改临时项目源码',
    () async {
      final dir = await Directory.systemTemp.createTemp('fac_excel_workflow_');
      final root = Directory('${dir.path}/project');
      final scripts = Directory('${root.path}/tool/l10n');
      await scripts.create(recursive: true);
      for (final name in ['dart_source.py', 'extract_dart.dart']) {
        await File('$app/tool/l10n/$name').copy('${scripts.path}/$name');
      }
      final source = File('${root.path}/lib/lang/texts/l10n.dart');
      await source.parent.create(recursive: true);
      const original = '''class L10n { static const common = _Common(); }
class _Common {
  const _Common();
  String get title => L10n.resolve("标题", "Title");
}
''';
      await source.writeAsString(original);
      final sdk = await Directory(
        '$app/.fvm/flutter_sdk',
      ).resolveSymbolicLinks();
      final reader = DartTranslationReader();
      addTearDown(() async {
        reader.cancel();
        await dir.delete(recursive: true);
      });
      final disk = (await reader.read(root.path, sdk: sdk))['entries'] as Map;
      final sheets = translationExcelSheets(disk, {}, {'l10n'}, split: false);
      (sheets.single['rows'] as List).single['en'] = 'Reviewed in Excel';
      final bytes = await TranslationExcel.buildWorkbook(sheets);
      final rows = await TranslationExcel.readWorkbook(bytes);
      final changes = translationExcelChanges(rows, disk, {});
      final editor = DartTranslationEditor(
        storage: File('${dir.path}/drafts.json'),
      );
      await editor.load(root.path);
      editor.drafts = translationExcelDrafts(
        {'disk': disk, 'drafts': {}, 'rows': changes},
        disk,
        {},
        {'common.title'},
      );
      await editor.persist();
      expect(await source.readAsString(), original);
      await editor.saveDrafts(['common.title'], disk);
      expect(await source.readAsString(), original);
      expect(editor.drafts['common.title']['saved'], true);
      await editor.save(['common.title'], python: 'python3', sdk: sdk);
      expect(await source.readAsString(), contains('Reviewed in Excel'));
    },
    skip: app == null ? 'Set FAC_TEST_APP' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
