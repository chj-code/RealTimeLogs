import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';
import 'package:flutter_app_console/translation/reference_search.dart';

void main() {
  test('未引用扫描覆盖访问器、字符串、旧 Key、转义和 test，排除注释和生成定义', () async {
    final dir = await Directory.systemTemp.createTemp('translation-unused');
    addTearDown(() => dir.delete(recursive: true));
    final entries = <String, dynamic>{
      for (final name in [
        'accessor',
        'quoted',
        'legacy',
        'escaped',
        'tested',
        'method',
        'multiline',
        'interpolation',
        'commented',
        'generated',
        'unused',
        'prefix',
      ])
        'account.$name': {'zh': name, 'en': name},
    };
    entries['account.legacy']['legacyKey'] = '旧文案';
    await Directory('${dir.path}/lib/generated').create(recursive: true);
    await Directory('${dir.path}/lib/lang').create(recursive: true);
    await Directory('${dir.path}/test').create();
    await File('${dir.path}/lib/page.dart').writeAsString(r'''
L10n.account.accessor;
'account.quoted'.tr;
'旧文案'.tr;
'account.\u0065scaped'.tr;
L10n.account.method.trim();
L10n
 .account.multiline;
"value ${L10n.account.interpolation}";
// L10n.account.commented;
/* 'account.commented'.tr; */
L10n.account.prefixExtra;
''');
    await File(
      '${dir.path}/test/page_test.dart',
    ).writeAsString('L10n.account.tested;');
    await File(
      '${dir.path}/lib/generated/l10n.dart',
    ).writeAsString('L10n.account.generated;');
    await File(
      '${dir.path}/lib/lang/definitions.dart',
    ).writeAsString('"account.generated";');
    final result = await TranslationProject(
      dir.path,
    ).scanUnusedTranslations(entries);
    expect(result.map((row) => row['key']).toSet(), {
      'account.commented',
      'account.generated',
      'account.unused',
      'account.prefix',
    });
    final worker = ReferenceSearch();
    final background = await worker.startUnused(dir.path, entries);
    expect(background, result);
  });

  test('重新扫描读取当前调用代码并识别新增资源', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-unused-refresh',
    );
    addTearDown(() => dir.delete(recursive: true));
    final page = File('${dir.path}/lib/page.dart');
    await page.parent.create(recursive: true);
    final entries = <String, dynamic>{
      'account.first': {'zh': '第一条', 'en': 'First'},
      'account.second': {'zh': '第二条', 'en': 'Second'},
    };
    await page.writeAsString('L10n.account.first;');
    final initial = await ReferenceSearch().startUnused(dir.path, entries);
    expect(initial.map((row) => row['key']), ['account.second']);
    await page.writeAsString('L10n.account.second; // L10n.account.first;');
    entries['account.newEntry'] = {'zh': '新增', 'en': 'New'};
    final refreshed = await ReferenceSearch().startUnused(dir.path, entries);
    expect(refreshed.map((row) => row['key']).toSet(), {
      'account.first',
      'account.newEntry',
    });
  });

  test('未引用后台扫描可取消，失败不伪装为检索成功', () async {
    final worker = ReferenceSearch();
    final future = worker.startUnused('/does/not/exist', {});
    worker.cancel();
    expect(await future, isEmpty);
    final failure = ReferenceSearch();
    await expectLater(
      failure.startUnused('/does/not/exist', {}),
      throwsStateError,
    );
  });
}
