import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';
import 'package:flutter_app_console/translation/translation_sync_state.dart';
import 'package:flutter_app_console/translation/translation_delete_dialog.dart';
import 'package:flutter_app_console/translation/translation_page.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_collaboration.dart';

TranslationSnapshot sample() => TranslationSnapshot(
  name: 'app',
  branch: 'dev',
  entries: {
    'account.title': {'zh': '账户', 'en': 'Account'},
  },
  pages: {},
  reviews: {},
);
const generated = '''String get title => "account.title".tr;
const generatedTranslations = <String, Map<String, String>>{
  'zh_CN': {
    "account.title": "账户",
  },
  'en_US': {
    "account.title": "Account",
  },
};
''';

void main() {
  test('逐语言区分未保存、已保存及已同步，审核描述不改变文本颜色', () {
    final sync = TranslationSyncState()..readGenerated(generated);
    final saved = sample(), pending = sample();
    String color(String language) => sync.languageState(
      key: 'account.title',
      language: language,
      pending: pending,
      saved: saved,
      disk: saved,
    );
    expect(color('zh'), 'normal');
    expect(color('en'), 'normal');
    pending.entries['account.title']['zh'] = '新账户';
    expect(color('zh'), 'edited');
    expect(color('en'), 'normal');
    saved.entries['account.title']['zh'] = '新账户';
    expect(color('zh'), 'saved');
    expect(color('en'), 'normal');
    pending.entries['account.title']['en'] = 'Updated';
    expect(color('zh'), 'saved');
    expect(color('en'), 'edited');
    saved.entries['account.title']['en'] = 'Updated';
    expect(color('en'), 'saved');
    sync.baseline = saved.clone();
    expect(color('zh'), 'normal');
    expect(color('en'), 'normal');
    pending.entries['account.title']['description'] = '描述';
    pending.reviews['account.title'] = {'en': 'approved'};
    expect(color('zh'), 'normal');
    expect(color('en'), 'normal');
  });

  test('空英文回退中文时只标记真正编辑的中文', () {
    final sync = TranslationSyncState()
      ..readGenerated(generated.replaceAll('"Account"', '"账户"'));
    final saved = sample(), pending = sample();
    saved.entries['account.title']['en'] =
        pending.entries['account.title']['en'] = '';
    saved.entries['account.title']['zh'] =
        pending.entries['account.title']['zh'] = '新账户';
    expect(
      sync.languageState(
        key: 'account.title',
        language: 'zh',
        pending: pending,
        saved: saved,
        disk: saved,
      ),
      'saved',
    );
    expect(
      sync.languageState(
        key: 'account.title',
        language: 'en',
        pending: pending,
        saved: saved,
        disk: saved,
      ),
      'normal',
    );
  });

  testWidgets('删除弹窗先搜索，失败不可确认，有引用也能确认', (tester) async {
    final refs = Completer<List<Map<String, dynamic>>>();
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationDeleteDialog(
          translationKey: 'account.title',
          references: refs.future,
        ),
      ),
    );
    FilledButton confirm() =>
        tester.widget(find.widgetWithText(FilledButton, '确认删除翻译'));
    expect(confirm().onPressed, isNull);
    refs.complete([
      {'file': 'lib/page.dart', 'line': 12, 'code': 'Text(L10n.account.title)'},
    ]);
    await tester.pumpAndSettle();
    expect(find.text('lib/page.dart:12'), findsOneWidget);
    expect(find.text('Text(L10n.account.title)'), findsOneWidget);
    expect(confirm().onPressed, isNotNull);
    final failed = Completer<List<Map<String, dynamic>>>();
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationDeleteDialog(
          translationKey: 'account.title',
          references: failed.future,
        ),
      ),
    );
    failed.completeError(StateError('search failed'));
    await tester.pumpAndSettle();
    expect(confirm().onPressed, isNull);
    expect(find.textContaining('引用搜索失败'), findsOneWidget);
  });

  testWidgets('有引用删除须确认，取消不删除，确认及保存均不修改引用和生成代码', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('translation-delete'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final project = TranslationProject(dir.path), initial = sample();
    const reference = 'Text(L10n.account.title)';
    await tester.runAsync(() async {
      await Directory('${dir.path}/localization').create();
      await Directory('${dir.path}/lib/lang/generated').create(recursive: true);
      await project
          .file('localization/account.json')
          .writeAsString(jsonEncode(initial.entries));
      await project.file('lib/page.dart').writeAsString(reference);
      await project
          .file('lib/lang/generated/l10n.dart')
          .writeAsString(generated);
      await project.load();
    });
    final collab = TranslationCollaboration();
    addTearDown(collab.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TranslationPage(
              useHtml: false,
              collaboration: collab,
              preferences: TranslationPreferences(
                file: File('${dir.path}/prefs.json'),
              ),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    final dynamic state = tester.state(find.byType(TranslationPage));
    state.project = project;
    state.snapshot = initial.clone();
    state.saved = initial.clone();
    state.selected = 'account.title';
    Future<dynamic>? operation;
    Future<void> openDelete() async {
      await tester.runAsync(() async {
        operation = state.webAction({'action': 'delete'});
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      for (var i = 0; i < 40; i++) {
        await tester.pump();
        if (find.text('lib/page.dart:1').evaluate().isNotEmpty) return;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
      }
      fail('引用搜索未完成');
    }

    await openDelete();
    expect(state.snapshot.entries.containsKey('account.title'), true);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.runAsync(() async {
      await operation;
    });
    await tester.pumpAndSettle();
    expect(state.snapshot.entries.containsKey('account.title'), true);
    await openDelete();
    await tester.tap(find.widgetWithText(FilledButton, '确认删除翻译'));
    await tester.runAsync(() async {
      await operation;
    });
    await tester.pumpAndSettle();
    expect(state.snapshot.entries.containsKey('account.title'), false);
    expect(state.dirty, true);
    await tester.runAsync(() async {
      expect(
        jsonDecode(
          await project.file('localization/account.json').readAsString(),
        ).containsKey('account.title'),
        true,
      );
      expect(await project.file('lib/page.dart').readAsString(), reference);
      expect(
        await project.file('lib/lang/generated/l10n.dart').readAsString(),
        generated,
      );
      await state.save();
      expect(
        jsonDecode(
          await project.file('localization/account.json').readAsString(),
        ).containsKey('account.title'),
        false,
      );
      expect(await project.file('lib/page.dart').readAsString(), reference);
      expect(
        await project.file('lib/lang/generated/l10n.dart').readAsString(),
        generated,
      );
    });
    await tester.pumpWidget(const SizedBox());
  });
}
