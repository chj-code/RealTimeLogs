import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';
import 'package:flutter_app_console/translation/translation_refresh_merge.dart';
import 'package:flutter_app_console/translation/translation_page.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_collaboration.dart';

TranslationSnapshot sample() => TranslationSnapshot(
  name: 'app',
  branch: 'dev',
  entries: {
    'account.title': {'zh': '账户', 'en': 'Account', 'legacyKey': '账户'},
    'account.language': {'zh': '语言', 'en': 'Language'},
    'account.theme': {'zh': '主题', 'en': 'Theme'},
  },
  pages: {
    'account': {'name': '账户'},
  },
  reviews: {},
);

void main() {
  test('独立修改、双方新增、单边删除自动合并，不改变输入快照', () {
    final base = sample(), local = sample(), disk = sample();
    local.entries['account.title']['en'] = 'Local';
    local.entries['account.added'] = {'zh': '新增', 'en': ''};
    disk.entries['account.language']['en'] = 'Disk';
    disk.entries['account.remote'] = {'zh': '磁盘新增', 'en': 'New'};
    disk.entries.remove('account.theme');
    final merge = TranslationRefreshMerge(base, local, disk);
    expect(merge.conflicts, isEmpty);
    final result = merge.resolve({});
    expect(result.entries['account.title']['en'], 'Local');
    expect(result.entries['account.language']['en'], 'Disk');
    expect(result.entries.containsKey('account.added'), true);
    expect(result.entries.containsKey('account.remote'), true);
    expect(result.entries.containsKey('account.theme'), false);
    expect(base.entries['account.title']['en'], 'Account');
    expect(disk.entries.containsKey('account.added'), false);
  });

  test('同 Key 冲突必须选择，支持磁盘、本地、另存两端且拒绝重复 Key', () {
    final base = sample(), local = sample(), disk = sample();
    local.entries['account.title']['en'] = 'Local';
    disk.entries['account.title']['en'] = 'Disk';
    final merge = TranslationRefreshMerge(base, local, disk);
    expect(merge.conflicts, ['account.title']);
    expect(() => merge.resolve({}), throwsFormatException);
    expect(
      merge.resolve({
        'account.title': {'choice': 'disk'},
      }).entries['account.title']['en'],
      'Disk',
    );
    expect(
      merge.resolve({
        'account.title': {'choice': 'local'},
      }).entries['account.title']['en'],
      'Local',
    );
    final result = merge.resolve({
      'account.title': {'choice': 'both', 'newKey': 'account.titleCopy'},
    });
    expect(result.entries['account.title']['en'], 'Disk');
    expect(result.entries['account.titleCopy']['en'], 'Local');
    expect(result.entries['account.titleCopy'].containsKey('legacyKey'), false);
    expect(
      () => merge.resolve({
        'account.title': {'choice': 'both', 'newKey': 'account.language'},
      }),
      throwsFormatException,
    );
    expect(
      () => merge.resolve({
        'account.title': {'choice': 'both', 'newKey': 'bad key'},
      }),
      throwsFormatException,
    );
  });

  test('修改对删除、删除对修改、双方同 Key 新增均需处理', () {
    final base = sample(), local = sample(), disk = sample();
    local.entries['account.title']['en'] = 'Local';
    disk.entries.remove('account.title');
    local.entries.remove('account.language');
    disk.entries['account.language']['en'] = 'Disk';
    local.entries['account.added'] = {'zh': '本地', 'en': ''};
    disk.entries['account.added'] = {'zh': '磁盘', 'en': ''};
    final merge = TranslationRefreshMerge(base, local, disk);
    expect(merge.conflicts.toSet(), {
      'account.title',
      'account.language',
      'account.added',
    });
    expect(merge.details.first['canKeepBoth'], false);
    final result = merge.resolve({
      for (final key in merge.conflicts) key: {'choice': 'local'},
    });
    expect(result.entries['account.title']['en'], 'Local');
    expect(result.entries.containsKey('account.language'), false);
    expect(result.entries['account.added']['zh'], '本地');
  });

  test('磁盘位置调整和本地编辑产生冲突，插入新条目不误报移动', () {
    final base = sample(), local = sample(), disk = sample();
    local.entries['account.title']['en'] = 'Local';
    final title = disk.entries.remove('account.title');
    disk.entries['account.title'] = title;
    final merge = TranslationRefreshMerge(base, local, disk);
    expect(merge.conflicts, ['account.title']);
    expect(
      merge
          .resolve({
            'account.title': {'choice': 'local'},
          })
          .entries
          .keys
          .first,
      'account.title',
    );
    expect(
      merge
          .resolve({
            'account.title': {'choice': 'disk'},
          })
          .entries
          .keys
          .last,
      'account.title',
    );
    final inserted = sample();
    final entries = {...inserted.entries};
    inserted.entries
      ..clear()
      ..addAll({
        'account.added': {'zh': '新', 'en': ''},
        ...entries,
      });
    expect(TranslationRefreshMerge(base, local, inserted).conflicts, isEmpty);
    expect(TranslationRefreshMerge.sameFiles(base, disk), false);
  });

  test('双方相同修改自动合并，审核状态冲突也展示', () {
    final base = sample(), local = sample(), disk = sample();
    local.entries['account.title']['en'] = disk.entries['account.title']['en'] =
        'Same';
    expect(TranslationRefreshMerge(base, local, disk).conflicts, isEmpty);
    local.reviews['account.title'] = {'en': 'approved'};
    disk.reviews['account.title'] = {'en': 'translated'};
    expect(TranslationRefreshMerge(base, local, disk).conflicts, [
      'account.title',
    ]);
  });

  testWidgets('刷新保留草稿与新增、提示更新、确认前不写盘，磁盘再次变更阻止旧合并', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('translation-refresh'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final project = TranslationProject(dir.path), initial = sample();
    Future<void> write(TranslationSnapshot value) async {
      await Directory('${dir.path}/localization').create(recursive: true);
      await project
          .file('localization/account.json')
          .writeAsString(jsonEncode(value.entries));
      await Directory(
        '${dir.path}/localization/metadata',
      ).create(recursive: true);
      await project
          .file('localization/metadata/pages.json')
          .writeAsString(jsonEncode(value.pages));
    }

    await tester.runAsync(() async {
      await write(initial);
      await project.load();
    });
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: TranslationPage(
            useHtml: false,
            collaboration: collaboration,
            preferences: TranslationPreferences(
              file: File('${dir.path}/prefs.json'),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    final dynamic state = tester.state(find.byType(TranslationPage));
    state.project = project;
    state.saved = initial.clone();
    state.snapshot = initial.clone();
    state.snapshot.entries['account.title']['en'] = 'Local';
    state.snapshot.entries['account.added'] = {'zh': '新增', 'en': ''};
    final disk = initial.clone();
    disk.entries['account.language']['en'] = 'Disk';
    await tester.runAsync(() async {
      await write(disk);
      await state.refreshDiskComparison();
    });
    expect(state.diskUpdated, true);
    await tester.runAsync(() => state.refresh() as Future<void>);
    expect(state.diskUpdated, false);
    expect(state.snapshot.entries['account.title']['en'], 'Local');
    expect(state.snapshot.entries['account.added']['zh'], '新增');
    expect(state.snapshot.entries['account.language']['en'], 'Disk');
    expect(state.dirty, true);
    expect(
      await tester.runAsync(
        () => project.file('localization/account.json').readAsString(),
      ),
      jsonEncode(disk.entries),
    );
    disk.entries['account.title']['en'] = 'Conflict';
    await tester.runAsync(() async {
      await write(disk);
      await state.refresh();
    });
    expect(state.refreshMerge.conflicts, ['account.title']);
    await tester.runAsync(() async {
      await state.webAction({'action': 'cancelRefresh'});
    });
    expect(state.refreshMerge, isNull);
    expect(state.snapshot.entries['account.title']['en'], 'Local');
    expect(state.snapshot.entries.containsKey('account.added'), true);
    await tester.runAsync(() => state.refresh() as Future<void>);
    final id = state.refreshMergeId;
    disk.entries['account.title']['en'] = 'Newer';
    await tester.runAsync(() async {
      await write(disk);
      await expectLater(
        state.resolveRefresh({
          'id': id,
          'decisions': {
            'account.title': {'choice': 'local'},
          },
        }),
        throwsStateError,
      );
    });
    expect(state.snapshot.entries['account.title']['en'], 'Local');
    await tester.runAsync(() => state.refresh() as Future<void>);
    await tester.runAsync(
      () =>
          state.resolveRefresh({
                'id': state.refreshMergeId,
                'decisions': {
                  'account.title': {'choice': 'both', 'newKey': 'account.copy'},
                },
              })
              as Future<void>,
    );
    expect(state.snapshot.entries['account.title']['en'], 'Newer');
    expect(state.snapshot.entries['account.copy']['en'], 'Local');
    expect(state.snapshot.entries.containsKey('account.added'), true);
    expect(state.diskUpdated, false);
    expect(
      await tester.runAsync(
        () => project.file('localization/account.json').readAsString(),
      ),
      jsonEncode(disk.entries),
    );
    await tester.pumpWidget(const SizedBox());
  });
}
