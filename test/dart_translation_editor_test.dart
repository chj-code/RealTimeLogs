import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_editor.dart';

void main() {
  test('启动恢复项目时静默保留旧版草稿，手动打开时仍可提示', () async {
    final dir = await Directory.systemTemp.createTemp('draft_startup');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/drafts.json');
    final original = jsonEncode({
      '/project': {
        'legacy': {'saved': true},
      },
      jsonEncode(['/project', 'main']): {
        'current': {'saved': false},
      },
    });
    await file.writeAsString(original);
    final editor = DartTranslationEditor(storage: file);
    await editor.load('/project', branch: 'main', notifyLegacyDrafts: false);
    expect(editor.notice, isNull);
    expect(editor.hasLegacyDrafts, isTrue);
    expect(editor.drafts.keys, ['current']);
    expect(await file.readAsString(), original);

    await editor.load('/project', branch: 'main');
    expect(editor.notice, contains('旧版草稿'));

    await file.rename('${file.path}.bak');
    await file.writeAsString('{broken');
    await editor.load('/project', branch: 'main', notifyLegacyDrafts: false);
    expect(editor.notice, contains('已从备份恢复'));
    expect(editor.notice, isNot(contains('旧版草稿')));
  });

  test('恢复旧版草稿保留原始记录和当前草稿，恢复项须重新保存', () async {
    final dir = await Directory.systemTemp.createTemp('legacy_restore');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/drafts.json');
    final entry = {
      'templates': {
        'zh': [
          {'text': '旧'},
        ],
        'en': [
          {'text': 'Old'},
        ],
      },
      'parameterNames': [],
    };
    final legacy = {
      'base': entry,
      'values': {'zh': '新', 'en': 'New'},
      'saved': true,
    };
    await file.writeAsString(
      jsonEncode({
        '/project': {'restore': legacy, 'existing': legacy, 'removed': legacy},
      }),
    );
    final editor = DartTranslationEditor(storage: file);
    await editor.load('/project', branch: 'main');
    editor.drafts = {
      'existing': {
        'values': {'en': 'Keep'},
      },
    };
    await editor.persist();
    expect(editor.hasLegacyDrafts, true);
    expect(
      await editor.restoreLegacy({'restore': entry, 'existing': entry}),
      1,
    );
    expect(editor.drafts['restore']['saved'], false);
    expect(editor.drafts['existing']['values']['en'], 'Keep');
    expect(editor.drafts.containsKey('removed'), false);
    expect(await editor.restoreLegacy({'restore': entry}), 0);
    await editor.load('/project', branch: 'other');
    expect(editor.drafts, isEmpty);
    await editor.load('/project');
    expect(editor.drafts.length, 3);
  });

  test('分支草稿独立，撤销当前分支不影响其他分支和旧版草稿', () async {
    final dir = await Directory.systemTemp.createTemp('draft_branches');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/drafts.json');
    await file.writeAsString('{"/project":{"legacy":{"saved":true}}}');
    final editor = DartTranslationEditor(storage: file);
    await editor.load('/project', branch: 'A');
    expect(editor.drafts, isEmpty);
    expect(editor.notice, contains('旧版草稿'));
    editor.drafts = {
      'a': {'saved': true},
    };
    await editor.persist();
    await editor.load('/project', branch: 'B');
    expect(editor.drafts, isEmpty);
    editor.drafts = {
      'b': {'saved': false},
    };
    await editor.persist();
    await editor.load('/project', branch: 'A');
    expect(editor.drafts.keys, ['a']);
    await editor.discardAll();
    final restarted = DartTranslationEditor(storage: file);
    await restarted.load('/project', branch: 'B');
    expect(restarted.drafts.keys, ['b']);
    await restarted.load('/project');
    expect(restarted.drafts.keys, ['legacy']);
  });
  test('主文件和备份都损坏时保留数据并报错', () async {
    final dir = await Directory.systemTemp.createTemp('draft_invalid');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/drafts.json');
    await file.writeAsString('{broken');
    await File('${file.path}.bak').writeAsString('{also broken');
    await expectLater(
      DartTranslationEditor(storage: file).load('/project'),
      throwsFormatException,
    );
    expect(await file.readAsString(), '{broken');
  });

  test('损坏主文件从备份恢复并保留损坏内容', () async {
    final dir = await Directory.systemTemp.createTemp('draft_recovery');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/drafts.json');
    await file.writeAsString('{broken');
    await File(
      '${file.path}.bak',
    ).writeAsString('{"/project":{"key":{"saved":true}}}');
    final editor = DartTranslationEditor(storage: file);
    await editor.load('/project');
    expect(editor.drafts.containsKey('key'), true);
    expect(await file.readAsString(), contains('key'));
    expect(
      await dir.list().where((f) => f.path.contains('.corrupt-')).length,
      1,
    );
  });

  test('保存草稿保留绿色状态，撤销全部只清本项目草稿', () async {
    final temp = await Directory.systemTemp.createTemp('fac_saved_drafts');
    addTearDown(() => temp.delete(recursive: true));
    final source = File('${temp.path}/source.dart');
    await source.writeAsString('already synced source');
    final editor = DartTranslationEditor(
      storage: File('${temp.path}/drafts.json'),
    );
    await editor.load('/project');
    final entry = {
      'templates': {
        'zh': [
          {'text': '旧'},
        ],
        'en': [
          {'text': 'Old'},
        ],
      },
      'parameterNames': [],
    };
    editor.drafts['key'] = {
      'base': entry,
      'values': {'zh': '新', 'en': 'New'},
      'saved': false,
    };
    await editor.saveDrafts(['key'], {'key': entry});
    expect(editor.drafts['key']['saved'], true);
    await editor.load('/project');
    expect(editor.drafts['key']['saved'], true);
    await editor.discardAll();
    await editor.load('/project');
    expect(editor.drafts, isEmpty);
    expect(await source.readAsString(), 'already synced source');
  });
  test('批量保存校验失败不会把部分条目标绿', () async {
    final temp = await Directory.systemTemp.createTemp('fac_invalid_drafts');
    addTearDown(() => temp.delete(recursive: true));
    final editor = DartTranslationEditor(
      storage: File('${temp.path}/drafts.json'),
    );
    await editor.load('/project');
    final entry = {
      'templates': {
        'zh': [
          {'text': '旧'},
        ],
        'en': [
          {'text': 'Old'},
        ],
      },
      'parameterNames': [],
    };
    editor.drafts = {
      'good': {
        'values': {'zh': '新', 'en': 'New'},
      },
      'bad': {
        'values': {'zh': '', 'en': 'Bad'},
      },
    };
    await expectLater(
      editor.saveDrafts(['good', 'bad'], {'good': entry, 'bad': entry}),
      throwsFormatException,
    );
    expect(editor.drafts['good']['saved'], isNull);
  });

  test('drafts survive restart and remain isolated by project', () async {
    final temp = await Directory.systemTemp.createTemp('fac_draft_test');
    addTearDown(() => temp.delete(recursive: true));
    final file = File('${temp.path}/drafts.json');
    final editor = DartTranslationEditor(storage: file);
    await editor.load('/project-a');
    editor.drafts['title'] = {
      'values': {'zh': '第一版', 'en': ''},
    };
    final first = editor.persist();
    editor.drafts['title'] = {
      'values': {'zh': '第二版', 'en': 'Second'},
    };
    final second = editor.persist();
    await Future.wait([first, second]);
    await editor.load('/project-b');
    expect(editor.drafts, isEmpty);
    editor.drafts['other'] = {
      'values': {'zh': '另一个', 'en': 'Other'},
    };
    await editor.persist();
    final restored = DartTranslationEditor(storage: file);
    await restored.load('/project-a');
    expect(restored.drafts['title']['values']['zh'], '第二版');
    await restored.load('/project-b');
    expect(restored.drafts.containsKey('other'), isTrue);
    // Simulate interruption after the old file was renamed to backup.
    await File('${file.path}.bak').delete();
    await file.rename('${file.path}.bak');
    await restored.load('/project-a');
    expect(restored.drafts['title']['values']['zh'], '第二版');
  });
}
