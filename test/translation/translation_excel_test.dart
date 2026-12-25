import 'dart:io';

import 'package:flutter_app_console/translation/translation_excel.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('导出 Excel 仅含 key / 中文 / 英文三列', () async {
    final bytes = await TranslationExcel.buildKeyZhEn({
      'account.title': {'zh': '账户', 'en': 'Account'},
      'account.theme': {'zh': '主题', 'en': 'Theme'},
    });
    expect(bytes.length, greaterThan(100));
    final dir = await Directory.systemTemp.createTemp('fac_xlsx_verify_');
    try {
      final file = File('${dir.path}/out.xlsx');
      await file.writeAsBytes(bytes);
      final probe = await Process.run('python3', [
        '-c',
        r'''
import zipfile,sys,re,xml.etree.ElementTree as ET
z=zipfile.ZipFile(sys.argv[1])
sheet=z.read("xl/worksheets/sheet1.xml").decode()
sst=z.read("xl/sharedStrings.xml").decode()
texts=[node.text for node in ET.fromstring(sst).iter('{http://schemas.openxmlformats.org/spreadsheetml/2006/main}t')]
assert "key" in texts and "中文" in texts and "英文" in texts
assert "account.title" in texts and "账户" in texts and "Account" in texts
assert "description" not in texts and "legacyKey" not in texts
print("ok")
''',
        file.path,
      ]);
      expect(probe.exitCode, 0, reason: '${probe.stdout}${probe.stderr}');
      expect('${probe.stdout}'.trim(), 'ok');
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });
}
