import 'package:flutter_app_console/translation/translation_excel.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_excel.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> entry(String module, {bool plural = false}) => {
  'mode': plural ? 'plural' : 'resolve',
  'source': {'file': 'lib/lang/texts/$module.dart'},
  'parameterNames': plural ? ['count'] : [],
  if (plural) 'countParameter': 'count',
  'templates': plural
      ? {
          'zh': [
            {'parameter': 'count'},
            {'text': '卷'},
          ],
          'one': [
            {'parameter': 'count'},
            {'text': ' spool'},
          ],
          'other': [
            {'parameter': 'count'},
            {'text': ' spools'},
          ],
        }
      : {
          'zh': [
            {'text': '中文'},
          ],
          'en': [
            {'text': 'English'},
          ],
        },
};

void main() {
  test('模块选择、合并与多 sheet 导出可无损回导，导出不修改草稿', () async {
    final entries = {
      'account.name': entry('account'),
      'material.count': entry('material', plural: true),
      'debug.log': entry('debug'),
      'unused.old': entry('unused'),
    };
    final drafts = {
      'account.name': {
        'values': {'zh': '新中文', 'en': 'New English'},
      },
    };
    for (final split in [false, true]) {
      final sheets = translationExcelSheets(entries, drafts, {
        'account',
        'material',
      }, split: split);
      expect(sheets.length, split ? 2 : 1);
      final rows = await TranslationExcel.readWorkbook(
        await TranslationExcel.buildWorkbook(sheets),
      );
      expect(rows.map((r) => r['key']), ['account.name', 'material.count']);
      expect(rows.first['zh'], '新中文');
      expect(rows.last['one'], '{{count}} spool');
      expect(translationExcelChanges(rows, entries, drafts), isEmpty);
      expect(drafts.length, 1);
    }
  });

  test('Debug / Unused 合并导出时仍各自独立 sheet', () {
    final entries = {
      'account.name': entry('account'),
      'debug.log': entry('debug'),
      'unused.old': entry('unused'),
    };
    final sheets = translationExcelSheets(entries, {}, {
      'account',
      'debug',
      'unused',
    }, split: false);
    expect(sheets.map((s) => s['name']), ['translations', 'debug', 'unused']);
    expect((sheets[0]['rows'] as List).single['key'], 'account.name');
    expect((sheets[1]['rows'] as List).single['key'], 'debug.log');
    expect((sheets[2]['rows'] as List).single['key'], 'unused.old');
  });
  test('同步仅生成新草稿，预览后代码或草稿变化时拒绝同步', () {
    final disk = {'account.name': entry('account')};
    final rows = translationExcelChanges(
      [
        {
          'module': 'account',
          'key': 'account.name',
          'mode': 'resolve',
          'zh': '新',
          'en': 'New',
          'one': '',
          'other': '',
        },
      ],
      disk,
      {},
    );
    final review = {'disk': disk, 'drafts': <String, dynamic>{}, 'rows': rows};
    final drafts = <String, dynamic>{};
    final next = translationExcelDrafts(review, disk, drafts, {'account.name'});
    expect(drafts, isEmpty);
    expect(next['account.name']['values']['en'], 'New');
    expect(
      () => translationExcelDrafts(review, {}, drafts, {'account.name'}),
      throwsStateError,
    );
    expect(
      () => translationExcelDrafts(review, disk, next, {'account.name'}),
      throwsStateError,
    );
    expect(
      () => translationExcelDrafts(review, disk, drafts, {'missing'}),
      throwsStateError,
    );
  });

  test('差异区分草稿冲突、未知 key、结构变更及参数错误', () {
    final entries = {
      'account.name': entry('account'),
      'material.count': entry('material', plural: true),
    };
    final rows = <Map<String, dynamic>>[
      {
        'module': 'account',
        'key': 'account.name',
        'mode': 'resolve',
        'zh': '改动',
        'en': 'Changed',
        'one': '',
        'other': '',
      },
      {
        'module': 'material',
        'key': 'material.count',
        'mode': 'plural',
        'zh': '{{newCount}}数量',
        'en': '',
        'one': 'one',
        'other': 'other',
      },
      {
        'module': 'account',
        'key': 'missing',
        'mode': 'resolve',
        'zh': '未知',
        'en': 'Unknown',
        'one': '',
        'other': '',
      },
    ];
    final drafts = {
      'account.name': {
        'values': {'zh': '本地修改', 'en': 'Local'},
      },
    };
    final changes = translationExcelChanges(rows, entries, drafts);
    expect(changes.length, 3);
    expect(changes.first['conflict'], true);
    expect(changes.first['error'], isNull);
    expect(changes[1]['error'], contains('参数'));
    expect(changes[2]['error'], contains('不存在'));
    rows.first['module'] = 'wrong';
    expect(
      translationExcelChanges(rows, entries, {})[0]['error'],
      contains('模块'),
    );
    expect(drafts['account.name']!['values']!['zh'], '本地修改');
  });
}
