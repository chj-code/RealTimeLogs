import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/translation/translation_directory_access.dart';
import 'package:flutter_app_console/translation/translation_project.dart';
import 'package:flutter_app_console/translation/translation_git_branch.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_entry_editor.dart';
import 'package:flutter_app_console/translation/reference_search.dart';
import 'package:flutter_app_console/translation/translation_sync_state.dart';
import 'package:flutter_app_console/translation/translation_local_draft.dart';
import 'package:flutter_app_console/translation/translation_collaboration.dart';
import 'package:flutter_app_console/translation/translation_page.dart';
import 'package:flutter_app_console/translation/translation_refresh_merge.dart';
import 'package:flutter_app_console/translation/translation_changes_dialog.dart';
import 'package:flutter_app_console/translation/translation_checkpoint.dart';
import 'package:flutter_app_console/relay/relay_server.dart';

class DraftSocket extends Fake implements WebSocket {
  @override
  int get readyState => WebSocket.open;
  @override
  void add(dynamic data) {}
}

TranslationSnapshot fixture() => TranslationSnapshot(
  name: 'app',
  branch: 'dev',
  entries: {
    'account.title': {'zh': '账户', 'en': 'Account', 'legacyKey': '账户'},
  },
  pages: {
    'account': {'name': '用户'},
  },
  reviews: {},
);
Future<void> until(bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('等待条件超时');
}

void main() {
  test('修改数量按 Key 去重，区分未保存与已保存待提交', () {
    final base = fixture(), draft = fixture();
    draft.entries['account.title']['zh'] = '账户编辑';
    draft.entries['account.title']['en'] = 'Edited';
    Map<String, int> counts(
      TranslationSnapshot saved,
      TranslationSnapshot submitted,
    ) => TranslationSyncState.editCounts(
      pending: draft,
      saved: saved,
      submitted: submitted,
    );
    expect(counts(base, base), {'total': 1, 'unsaved': 1, 'saved': 0});
    expect(counts(draft, base), {'total': 1, 'unsaved': 0, 'saved': 1});
    expect(counts(draft, draft), {'total': 0, 'unsaved': 0, 'saved': 0});
    final saved = draft.clone();
    draft.entries['account.added'] = {'zh': '新增', 'en': ''};
    expect(counts(saved, base), {'total': 2, 'unsaved': 1, 'saved': 1});
    draft.entries.remove('account.title');
    expect(counts(saved, base), {'total': 2, 'unsaved': 2, 'saved': 0});
    final reviewed = fixture();
    reviewed.reviews['account.title'] = {'en': 'approved'};
    expect(
      TranslationSyncState.editCounts(
        pending: reviewed,
        saved: base,
        submitted: base,
      )['total'],
      1,
    );
    expect(
      TranslationSyncState.editCounts(
        pending: base,
        saved: base,
        submitted: base,
        invalidInputKey: 'account.title',
      )['total'],
      1,
    );
  });

  test('协作译文编辑橙色、保存绿色、收到提交回执后恢复正常', () {
    final base = fixture(), draft = fixture();
    draft.entries['account.title']['en'] = 'Edited';
    final sync = TranslationSyncState();
    String color(
      String language,
      TranslationSnapshot saved,
      TranslationSnapshot submitted,
    ) => sync.languageState(
      key: 'account.title',
      language: language,
      pending: draft,
      saved: saved,
      disk: saved,
      remote: true,
      remoteBase: submitted,
    );
    expect(color('en', base, base), 'edited');
    expect(color('zh', base, base), 'normal');
    expect(color('en', draft, base), 'saved');
    final submitted = draft.clone();
    expect(color('en', draft, submitted), 'normal');
    draft.entries['account.title']['zh'] = '编辑中文';
    expect(color('zh', submitted, submitted), 'edited');
    expect(color('en', submitted, submitted), 'normal');
    expect(color('zh', draft, submitted), 'saved');
  });

  test('本地保存允许空英文，保留字段与独立审核状态', () async {
    final dir = await Directory.systemTemp.createTemp('biqu-translation-test');
    addTearDown(() => dir.delete(recursive: true));
    await Directory('${dir.path}/localization').create();
    await File(
      '${dir.path}/localization/account.json',
    ).writeAsString(jsonEncode(fixture().entries));
    final project = TranslationProject(dir.path);
    final data = await project.load();
    data.entries['account.title']['en'] = '';
    data.reviews['account.title'] = {'en': 'needs_review'};
    await project.save(data);
    final read = await project.load();
    expect(read.entries['account.title']['en'], '');
    expect(read.entries['account.title']['legacyKey'], '账户');
    expect(read.entries['account.title'].containsKey('review'), false);
    expect(read.reviews['account.title']['en'], 'needs_review');
  });
  test('外部修改不被旧草稿覆盖', () async {
    final dir = await Directory.systemTemp.createTemp('biqu-translation-test');
    addTearDown(() => dir.delete(recursive: true));
    await Directory('${dir.path}/localization').create();
    final file = File('${dir.path}/localization/account.json');
    await file.writeAsString(jsonEncode(fixture().entries));
    final project = TranslationProject(dir.path);
    final data = await project.load();
    await file.writeAsString('{}');
    await expectLater(project.save(data), throwsStateError);
    expect(await file.readAsString(), '{}');
  });
  test('校验参数及非法Key', () {
    final data = fixture();
    data.entries['account.title']['zh'] = '你好 @name';
    expect(() => TranslationProject.validate(data), throwsFormatException);
    data.entries.clear();
    data.entries['bad'] = {};
    expect(() => TranslationProject.validate(data), throwsFormatException);
  });
  test('引用搜索返回源码片段且排除生成文件', () async {
    final dir = await Directory.systemTemp.createTemp('biqu-translation-test');
    addTearDown(() => dir.delete(recursive: true));
    await Directory('${dir.path}/lib/generated').create(recursive: true);
    await File(
      '${dir.path}/lib/page.dart',
    ).writeAsString('title: L10n.account.title');
    await File(
      '${dir.path}/lib/generated/l10n.dart',
    ).writeAsString('L10n.account.title');
    final refs = await TranslationProject(
      dir.path,
    ).references('account.title', '账户');
    expect(refs.length, 1);
    expect(refs.single['line'], 1);
  });
  test('编辑协作仅提交草稿，主端收到后不自动合并', () async {
    final host = TranslationCollaboration();
    final guest = TranslationCollaboration();
    final server = RelayServer(loadViewer: () async => '');
    guest.onInvite = (_, _) async => true;
    server.onTranslationRequest = guest.accept;
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      guest.dispose();
      await server.dispose();
    });
    await host.invite('127.0.0.1', server.port, true, fixture());
    await until(() => guest.remote != null);
    guest.markDirty(true);
    await until(() => host.peers.single.dirty);
    guest.markDirty(true, counts: {'total': 3, 'unsaved': 2, 'saved': 1});
    await until(() => host.peers.single.editCounts?['total'] == 3);
    expect(host.peers.single.editCounts, {
      'total': 3,
      'unsaved': 2,
      'saved': 1,
    });
    guest.markDirty(false, counts: {'total': 0, 'unsaved': 0, 'saved': 0});
    await until(() => !host.peers.single.dirty);
    expect(host.peers.single.editCounts?['total'], 0);

    final draft = guest.remote!.clone();
    draft.entries['account.title']['en'] = 'User';
    guest.submit(draft);
    await until(() => host.submissions.isNotEmpty);
    expect(
      host.submissions.single.changes['account.title']['entry']['en'],
      'User',
    );
    expect(guest.remoteBaseline!.entries['account.title']['en'], 'Account');
  });
  test('提交回执、未读提醒、主端更新与本地三方合并', () async {
    final host = TranslationCollaboration(), guest = TranslationCollaboration();
    final notices = <String>[];
    host.onNotice = notices.add;
    guest.onInvite = (_, _) async => true;
    final server = RelayServer(loadViewer: () async => '');
    server.onTranslationRequest = guest.accept;
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      guest.dispose();
      await server.dispose();
    });
    await host.invite('127.0.0.1', server.port, true, fixture());
    await until(() => guest.remote != null);
    final draft = guest.remote!.clone();
    expect(guest.canSubmit(draft), false);
    draft.entries['account.title']['en'] = 'User';
    expect(guest.canSubmit(draft), true);
    guest.submit(draft);
    expect(guest.canSubmit(draft), false);
    await until(() => guest.lastSubmitted != null);
    expect(host.unreadSubmissions, 1);
    expect(notices.single, contains('收到'));
    host.markRead(host.submissions.single);
    expect(host.unreadSubmissions, 0);
    expect(guest.canSubmit(draft), false);
    draft.entries['account.title']['en'] = 'Users';
    expect(guest.canSubmit(draft), true);
    final latest = fixture();
    latest.entries['account.added'] = {'zh': '新增', 'en': 'New'};
    host.publishHost(latest);
    await until(() => guest.pendingRemote != null);
    expect(guest.canSubmit(draft), false);
    expect(guest.remote!.entries.containsKey('account.added'), false);
    final version = guest.remoteUpdateId;
    host.publishHost(latest);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(guest.remoteUpdateId, version);
    final merged = TranslationRefreshMerge(
      guest.remoteBaseline!,
      draft,
      guest.pendingRemote!,
    );
    expect(merged.conflicts, isEmpty);
    expect(merged.merged.entries['account.title']['en'], 'Users');
    expect(merged.merged.entries.containsKey('account.added'), true);
    guest.acceptHostUpdate();
    expect(guest.canSubmit(merged.merged), true);
    latest.entries['account.title']['en'] = 'Host version';
    host.publishHost(latest);
    await until(() => guest.pendingRemote != null);
    final conflict = TranslationRefreshMerge(
      guest.remoteBaseline!,
      merged.merged,
      guest.pendingRemote!,
    );
    expect(conflict.conflicts, ['account.title']);
    final resolved = conflict.resolve({
      'account.title': {'choice': 'local'},
    });
    expect(resolved.entries['account.title']['en'], 'Users');
  });
  testWidgets('提交对比展示译文前后值，取消不确认', (tester) async {
    final before = fixture(), after = fixture();
    after.entries['account.title']['en'] = 'Users';
    List<String>? confirmed;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              confirmed = await showTranslationChanges(
                context,
                title: '确认提交主端',
                before: before,
                after: after,
                keys: ['account.title'],
                confirm: '确认推送主端',
              );
            },
            child: const Text('查看'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    expect(find.text('修改前'), findsNWidgets(2));
    expect(find.text('修改后'), findsNWidgets(2));
    expect(find.text('账户'), findsNWidgets(2));
    expect(find.text('已修改'), findsOneWidget);
    expect(find.text('未改动'), findsOneWidget);
    expect(find.text('Account'), findsOneWidget);
    expect(find.text('Users'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(confirmed, isNull);
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认推送主端'));
    await tester.pumpAndSettle();
    expect(confirmed, ['account.title']);
  });
  test('主端确认收到前已落盘，重启恢复未读提交及合并进度', () async {
    final dir = await Directory.systemTemp.createTemp('translation-inbox');
    final file = File('${dir.path}/inbox.json');
    final host = TranslationCollaboration(), guest = TranslationCollaboration();
    final restarted = TranslationCollaboration();
    final server = RelayServer(loadViewer: () async => '');
    guest.onInvite = (_, _) async => true;
    server.onTranslationRequest = guest.accept;
    await host.openInbox(file);
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      guest.dispose();
      restarted.dispose();
      await server.dispose();
      await dir.delete(recursive: true);
    });
    await host.invite('127.0.0.1', server.port, true, fixture());
    await until(() => guest.remote != null);
    final draft = fixture();
    draft.entries['account.title']['en'] = 'Persisted';
    guest.submit(draft);
    await until(() => guest.lastSubmitted != null);
    expect(await file.exists(), true);
    await restarted.openInbox(file);
    expect(restarted.unreadSubmissions, 1);
    expect(restarted.submissions.single.peer, isNull);
    expect(
      restarted.submissions.single.changes['account.title']['entry']['en'],
      'Persisted',
    );
    await restarted.markRead(restarted.submissions.single);
    restarted.submissions.clear();
    await restarted.persistInbox();
    final result = await TranslationCheckpoint(file).read();
    expect(result, isEmpty);
  });
  testWidgets('协作输入未保存也落盘，重新邀请恢复，主端更新按冲突选择合并', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('translation-guest-draft'),
    ))!;
    final collab = TranslationCollaboration();
    collab.upstream = TranslationPeer(
      DraftSocket(),
      name: 'test host',
      editable: true,
      hostSide: false,
    );
    final prefs = TranslationPreferences(
      file: File('${dir.path}/preferences.json'),
    );
    Future<void> mount() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TranslationPage(
              useHtml: false,
              collaboration: collab,
              preferences: prefs,
            ),
          ),
        ),
      );
    }

    await mount();
    collab.remote = fixture();
    collab.remoteBaseline = fixture();
    dynamic state = tester.state(find.byType(TranslationPage));
    await tester.runAsync(() async {
      collab.changed();
      await state.guestRecovery;
    });
    state.selected = 'account.title';
    await tester.runAsync(() async {
      await state.webAction({
        'action': 'draft',
        'key': 'account.title',
        'value': {
          'zh': '账户',
          'en': 'Local draft',
          'description': '',
          'parameters': '{}',
          'status': 'needs_review',
        },
      });
    });
    await tester.pumpWidget(const SizedBox.shrink());
    await mount();
    final latest = fixture();
    latest.entries['account.title']['en'] = 'Host changed';
    collab.remote = latest;
    collab.remoteBaseline = latest.clone();
    state = tester.state(find.byType(TranslationPage));
    await tester.runAsync(() async {
      collab.changed();
      await state.guestRecovery;
    });
    expect(state.webDraft['en'], 'Local draft');
    expect(collab.pendingRemote, isNotNull);
    await tester.runAsync(() async {
      await state.webAction({'action': 'syncHost'});
    });
    expect(state.refreshMerge.conflicts, ['account.title']);
    final version = state.refreshMergeId;
    collab.remoteUpdateId++;
    await tester.runAsync(() async {
      await expectLater(
        state.webAction({
          'action': 'resolveRefresh',
          'id': version,
          'decisions': {
            'account.title': {'choice': 'local'},
          },
        }),
        throwsStateError,
      );
      await state.webAction({'action': 'syncHost'});
      await state.webAction({
        'action': 'resolveRefresh',
        'id': state.refreshMergeId,
        'decisions': {
          'account.title': {'choice': 'local'},
        },
      });
    });
    expect(state.snapshot.entries['account.title']['en'], 'Local draft');
    expect(
      collab.remoteBaseline!.entries['account.title']['en'],
      'Host changed',
    );
    expect(collab.pendingRemote, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    collab.dispose();
    await tester.runAsync(() => dir.delete(recursive: true));
  });
  test('检查点串行写入并从完整备份恢复', () async {
    final dir = await Directory.systemTemp.createTemp('translation-checkpoint');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/draft.json');
    final store = TranslationCheckpoint(file);
    await Future.wait([
      store.write({'value': 1}),
      store.write({'value': 2}),
    ]);
    expect((await store.read())['value'], 2);
    await file.writeAsString('{broken');
    expect((await store.read())['value'], 1);
  });
  test('审核权限可以提交审核，伪造译文写入被主端拒绝', () async {
    final host = TranslationCollaboration();
    final guest = TranslationCollaboration();
    final server = RelayServer(loadViewer: () async => '');
    guest.onInvite = (_, _) async => true;
    server.onTranslationRequest = guest.accept;
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      guest.dispose();
      await server.dispose();
    });
    await host.invite('127.0.0.1', server.port, false, fixture());
    await until(() => guest.remote != null);
    final draft = guest.remote!.clone();
    draft.reviews['account.title'] = {'en': 'approved'};
    guest.submit(draft);
    await until(() => host.submissions.isNotEmpty);
    expect(
      host.submissions.single.changes['account.title'].containsKey('entry'),
      false,
    );
    guest.send(guest.upstream!, {
      'type': 'translation_submit',
      'changes': {
        'account.title': {
          'entry': {'zh': '伪造', 'en': 'Bad'},
        },
      },
    });
    await until(() => host.peers.isEmpty);
    expect(host.submissions.length, 1);
    expect(
      host.submissions.single.changes['account.title'].containsKey('entry'),
      false,
    );
  });
  testWidgets('翻译入口空状态与操作可显示', (tester) async {
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collaboration,
            preferences: TranslationPreferences(
              file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
            ),
          ),
        ),
      ),
    );
    expect(find.widgetWithText(OutlinedButton, '选择项目'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '刷新'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '新增'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '邀请协作'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '保存全部'), findsOneWidget);
    await tester.tap(find.byTooltip('生成工具设置'));
    await tester.pumpAndSettle();
    expect(find.text('Python 可执行文件'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.textContaining('选择含 localization'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  test('切换项目清理旧快照和待合并内容', () {
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    collaboration.remote = fixture();
    collaboration.remoteBaseline = fixture();
    collaboration.resetProject();
    expect(collaboration.remote, isNull);
    expect(collaboration.remoteBaseline, isNull);
    expect(collaboration.submissions, isEmpty);
  });

  testWidgets('已加载翻译在桌面尺寸正常布局', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collaboration,
            preferences: TranslationPreferences(
              file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
            ),
          ),
        ),
      ),
    );
    collaboration.remote = fixture();
    collaboration.remoteBaseline = fixture();
    collaboration.changed();
    await tester.pump();
    expect(find.textContaining('分支：dev'), findsOneWidget);
    expect(find.textContaining('account.title'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
  for (final brightness in Brightness.values) {
    for (final width in [800.0, 1280.0]) {
      testWidgets('翻译多行列表 $brightness / $width', (tester) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final collaboration = TranslationCollaboration();
        addTearDown(collaboration.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness, useMaterial3: true),
            home: Scaffold(
              body: TranslationPage(
                useHtml: false,
                collaboration: collaboration,
                preferences: TranslationPreferences(
                  file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
                ),
              ),
            ),
          ),
        );
        final data = fixture();
        data.entries['account.title'] = {
          'zh': '这是一段较长的中文翻译，需要自动换行完整展示，不能在第一行截断或显示省略号。',
          'en':
              'This longer English translation must wrap naturally across multiple lines without truncation or an ellipsis.',
        };
        data.entries['account.next'] = {
          'zh': '下一条翻译',
          'en': 'Next translation',
        };
        collaboration.remote = data;
        collaboration.remoteBaseline = data.clone();
        collaboration.changed();
        await tester.pumpAndSettle();
        final key = find.text('account.title');
        final zh = find.text(data.entries['account.title']['zh']);
        final en = find.text(data.entries['account.title']['en']);
        expect(tester.getTopLeft(key).dy, lessThan(tester.getTopLeft(zh).dy));
        expect(tester.getTopLeft(zh).dy, lessThan(tester.getTopLeft(en).dy));
        expect(tester.widget<Text>(zh).maxLines, 2);
        expect(tester.widget<Text>(en).maxLines, 2);
        expect(tester.getSize(en).height, greaterThan(25));
        expect(find.byType(Divider), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    }
  }
  test('项目目录和搜索开关可持久化，后一次设置优先', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-preferences',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = TranslationPreferences(
      file: File('${dir.path}/preferences.json'),
    );
    expect(await store.load(), isEmpty);
    final first = store.save('/project/one', true);
    final second = store.save('/project/two', false);
    await Future.wait([first, second]);
    final restored = await TranslationPreferences(file: store.file).load();
    expect(restored['project'], '/project/two');
    expect(restored['searchReferences'], false);
  });
  test('后台搜索在启动阶段即可取消', () async {
    final search = ReferenceSearch();
    final result = search.start(
      '/tmp/nonexistent-translation-project',
      'account.title',
      null,
    );
    search.cancel();
    expect(await result, isEmpty);
  });
  testWidgets('详情页内编辑校验与审核权限', (tester) async {
    final editor = GlobalKey<TranslationEntryEditorState>();
    Map<String, dynamic>? applied;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TranslationEntryEditor(
              key: editor,
              id: 'account.title',
              entry: {'zh': '账户', 'en': 'Account'},
              status: 'needs_review',
              editable: true,
              busy: false,
              onDirty: () {},
              onApply: (value, status) {
                if (value['zh'] == '') throw const FormatException('中文不能为空');
                applied = value;
              },
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byKey(const ValueKey('中文 · ZH（必填）')), '');
    expect(editor.currentState!.apply(), false);
    await tester.pump();
    expect(find.textContaining('中文不能为空'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('中文 · ZH（必填）')), '用户账户');
    await tester.enterText(find.byKey(const ValueKey('英文 · EN（允许为空）')), '');
    expect(editor.currentState!.apply(), true);
    expect(applied?['zh'], '用户账户');
    expect(applied?['en'], '');
    expect(find.byType(AlertDialog), findsNothing);
  });
  testWidgets('选择翻译默认不搜索，分栏可拖动', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collaboration,
            preferences: TranslationPreferences(
              file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
            ),
          ),
        ),
      ),
    );
    collaboration.remote = fixture();
    collaboration.changed();
    await tester.pumpAndSettle();
    await tester.tap(find.text('account.title'));
    await tester.pumpAndSettle();
    expect(find.text('翻译详情'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('搜索失败'), findsNothing);
    final handle = find.byKey(const ValueKey('详情分隔线'));
    final before = tester.getCenter(handle).dx;
    await tester.drag(handle, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(tester.getCenter(handle).dx, greaterThan(before));
    expect(tester.takeException(), isNull);
  });
  test('协作端取消搜索会通知主端并丢弃旧结果', () async {
    final host = TranslationCollaboration(), guest = TranslationCollaboration();
    final server = RelayServer(loadViewer: () async => '');
    guest.onInvite = (_, _) async => true;
    server.onTranslationRequest = guest.accept;
    final search = Completer<List<Map<String, dynamic>>>();
    String? active;
    bool cancelled = false;
    host.onReferenceSearch = (id, key) {
      active = id;
      return search.future;
    };
    host.onCancelReferenceSearch = (id) {
      cancelled = id == active;
      search.complete([]);
    };
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      guest.dispose();
      await server.dispose();
    });
    await host.invite('127.0.0.1', server.port, true, fixture());
    await until(() => guest.remote != null);
    final result = guest.references('account.title');
    await until(() => active != null);
    guest.cancelReferenceRequests();
    expect(await result, isEmpty);
    await until(() => cancelled);
  });
  testWidgets('恢复项目目录并直接编辑，切换条目保留草稿', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('translation-restoration'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final store = (await tester.runAsync(
      () async =>
          TranslationPreferences(file: File('${dir.path}/settings.json')),
    ))!;
    await tester.runAsync(() async {
      await Directory('${dir.path}/localization').create();
      await File('${dir.path}/localization/account.json').writeAsString(
        jsonEncode({
          'account.title': {'zh': '账户', 'en': 'Account'},
          'account.next': {'zh': '下一页', 'en': 'Next'},
        }),
      );
      await Directory('${dir.path}/tool/l10n').create(recursive: true);
      await File('${dir.path}/tool/l10n/cli.py').writeAsString(r'''import json
from pathlib import Path
raw = json.loads(Path('localization/account.json').read_text())
entries = {}
for group, value in raw.items():
    if 'zh' in value: entries[group] = value
    else: entries.update({group+'.'+name: entry for name, entry in value.items()})
lines = [f'String get {key.split(".")[-1]} => {json.dumps(key)}.tr;' for key in entries]
lines.append('const generatedTranslations = <String, Map<String, String>>{')
for locale, lang in [('zh_CN', 'zh'), ('en_US', 'en')]:
    lines.append("  '%s': {" % locale)
    for key, entry in entries.items():
        lines.append('    %s: %s,' % (json.dumps(key), json.dumps(entry[lang], ensure_ascii=False)))
    lines.append('  },')
lines.append('};')
p = Path('lib/lang/generated/l10n.dart')
p.parent.mkdir(parents=True, exist_ok=True)
p.write_text('\n'.join(lines))
''');
      await store.save(dir.path, false);
    });
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TranslationPage(
              useHtml: false,
              collaboration: collaboration,
              preferences: store,
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    for (
      var i = 0;
      i < 30 && find.text('account.title').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(find.text('项目目录：${dir.path}'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '更改项目'), findsOneWidget);
    await tester.tap(find.text('account.title'));
    await tester.pumpAndSettle();
    final dynamic pageState = tester.state(find.byType(TranslationPage));
    await tester.runAsync(() async {
      await pageState.webAction({
        'action': 'draft',
        'key': 'account.title',
        'value': {
          'zh': '我的账户',
          'en': 'Account',
          'description': '',
          'parameters': '{}',
          'status': 'needs_review',
        },
      });
    });
    await tester.pump();
    await tester.tap(find.text('account.next'));
    await tester.pumpAndSettle();
    expect(find.text('我的账户'), findsOneWidget);
    expect(find.text('有未保存修改'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('搜索失败'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('英文 · EN（允许为空）')),
      'Next updated',
    );
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(OutlinedButton, '保存当前'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    final disk =
        (await tester.runAsync(
              () async => jsonDecode(
                await File(
                  '${dir.path}/localization/account.json',
                ).readAsString(),
              ),
            ))
            as Map;
    expect(disk['account']['title']['zh'], '账户');
    expect(disk['account']['next']['en'], 'Next updated');
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(OutlinedButton, '同步到代码'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('确认同步'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('取消'));
      await tester.pump(const Duration(milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(
      await tester.runAsync(
        () => File('${dir.path}/lib/lang/generated/l10n.dart').exists(),
      ),
      false,
    );
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(OutlinedButton, '同步到代码'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() async {
      await tester.tap(find.text('确认同步'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.runAsync(() async {
      for (var i = 0; i < 250 && pageState.busy == true; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(pageState.busy, false, reason: '等待生成及持久化回执完成');
    await tester.pumpAndSettle();
    expect(find.text('正常 · 已同步'), findsNWidgets(2));
    expect(find.text('有未保存修改'), findsNothing);
    await tester.runAsync(() async {
      final cache = TranslationSyncState().cache(dir.path);
      if (await cache.exists()) await cache.delete();
    });
    expect(tester.takeException(), isNull);
  });
  test('无历史记录时按当前 Dart 内容比较，只列实际差异', () {
    final state = TranslationSyncState();
    state.readGenerated(r'''String get title => "account.title".tr;
const generatedTranslations = <String, Map<String, String>>{
  'zh_CN': {
    "account.title": "账户",
    "账户": "账户",
  },
  'en_US': {
    "account.title": "Account",
    "账户": "Account",
  },
};
''');
    final current = fixture();
    expect(state.baseline, isNull);
    expect(state.changes(current), isEmpty);
    current.reviews['account.title'] = {'en': 'approved'};
    current.entries['account.title']['description'] = '仅说明';
    expect(state.changes(current), isEmpty);
    current.entries['account.title']['en'] = 'Updated';
    expect(state.changes(current), ['account.title']);
    current.entries['account.title']['en'] = 'Account';
    expect(state.changes(current), isEmpty);
    current.entries['account.title'].remove('legacyKey');
    expect(state.changes(current), ['account.title']);
    current.entries.clear();
    expect(state.changes(current), ['account.title']);
  });

  test('结构比较忽略字段顺序与空默认值，还原文本不算修改', () {
    final current = fixture();
    final changed = current.clone();
    changed.entries['account.title'] = {
      'en': 'Account',
      'description': '',
      'parameters': {},
      'legacyKey': '账户',
      'zh': '账户',
    };
    changed.reviews['account.title'] = {'en': 'needs_review'};
    expect(TranslationSyncState.equal(current, changed, 'account.title'), true);
    changed.entries['account.title']['en'] = 'Changed';
    expect(
      TranslationSyncState.equal(current, changed, 'account.title'),
      false,
    );
  });

  testWidgets('保存判断核对最新磁盘，不把外部修改当本机修改', (tester) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('translation-latest'),
    ))!;
    addTearDown(() => tester.runAsync(() => dir.delete(recursive: true)));
    final project = TranslationProject(dir.path);
    final initial = fixture();
    await tester.runAsync(() async {
      await Directory('${dir.path}/localization').create();
      await project
          .file('localization/account.json')
          .writeAsString(jsonEncode(initial.entries));
      await project.load();
    });
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: TranslationPage(
          useHtml: false,
          collaboration: collaboration,
          preferences: TranslationPreferences(
            file: File('${dir.path}/preferences.json'),
          ),
        ),
      ),
    );
    final dynamic state = tester.state(find.byType(TranslationPage));
    state.project = project;
    state.snapshot = initial.clone();
    state.saved = initial.clone();
    state.selected = 'account.title';
    final latest = initial.clone();
    latest.entries['account.title']['en'] = 'Latest';
    await tester.runAsync(() async {
      await project
          .file('localization/account.json')
          .writeAsString(jsonEncode(latest.entries));
      await state.refreshDiskComparison();
    });
    expect(state.dirty, false);
    state.webDraft = {
      'zh': '账户',
      'en': 'Latest',
      'description': '',
      'parameters': '{}',
      'status': 'needs_review',
    };
    state.inlineDirty = true;
    expect(state.dirty, false);
    state.webDraft['en'] = 'My change';
    expect(state.dirty, true);
    state.webDraft['en'] = 'Account';
    expect(state.dirty, false);
    await tester.pumpWidget(const SizedBox());
  });

  test('同步基线记录和外部代码变化核验', () async {
    final dir = await Directory.systemTemp.createTemp('translation-sync');
    final project = TranslationProject(dir.path);
    final state = TranslationSyncState();
    addTearDown(() async {
      await dir.delete(recursive: true);
      if (await state.cache(dir.path).exists()) {
        await state.cache(dir.path).delete();
      }
    });
    await Directory('${dir.path}/lib/lang/generated').create(recursive: true);
    await project
        .file('lib/lang/generated/l10n.dart')
        .writeAsString('generated');
    final initial = fixture();
    expect(state.changes(initial), ['account.title']);
    await state.record(project, initial);
    final restored = TranslationSyncState();
    await restored.load(project);
    expect(restored.changes(initial), isEmpty);
    final modified = initial.clone();
    modified.entries['account.title']['en'] = 'Changed';
    expect(restored.changes(modified), ['account.title']);
    await project
        .file('lib/lang/generated/l10n.dart')
        .writeAsString('external edit');
    await restored.load(project);
    expect(restored.baseline, isNull);
  });
  for (final brightness in Brightness.values) {
    testWidgets('全宽按钮主题下详情不产生无限宽度 $brightness', (tester) async {
      tester.view.physicalSize = const Size(800, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final collaboration = TranslationCollaboration();
      addTearDown(collaboration.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            brightness: brightness,
            outlinedButtonTheme: OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(40),
              ),
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(40),
              ),
            ),
          ),
          home: Scaffold(
            body: TranslationPage(
              useHtml: false,
              collaboration: collaboration,
              preferences: TranslationPreferences(
                file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
              ),
            ),
          ),
        ),
      );
      collaboration.remote = fixture();
      collaboration.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('account.title'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final search = find.widgetWithText(OutlinedButton, '搜索');
      await tester.ensureVisible(search);
      await tester.pumpAndSettle();
      expect(tester.getSize(search).width, lessThan(150));
    });
  }
  testWidgets('HTML 桥接限制审核权限与非法操作', (tester) async {
    final collaboration = TranslationCollaboration();
    addTearDown(collaboration.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collaboration,
            preferences: TranslationPreferences(
              file: File('/tmp/biqu-no-settings-for-widget-tests.json'),
            ),
          ),
        ),
      ),
    );
    collaboration.remote = fixture();
    collaboration.changed();
    await tester.pumpAndSettle();
    final dynamic pageState = tester.state(find.byType(TranslationPage));
    await pageState.webAction({'action': 'select', 'key': 'account.title'});
    await tester.pump();
    await expectLater(
      pageState.webAction({
        'action': 'create',
        'key': 'account.bad',
        'zh': '错误',
        'en': 'Bad',
      }),
      throwsStateError,
    );
    await expectLater(
      pageState.webAction({
        'action': 'draft',
        'key': 'account.title',
        'value': {
          'zh': '伪造修改',
          'en': 'Account',
          'description': '',
          'parameters': '{}',
          'status': 'approved',
        },
      }),
      throwsStateError,
    );
    await pageState.webAction({
      'action': 'draft',
      'key': 'account.title',
      'value': {
        'zh': '账户',
        'en': 'Account',
        'description': '',
        'parameters': '{}',
        'status': 'approved',
      },
    });
    expect(pageState.webState()['dirty'], true);
    final undo = {
      'zh': '账户',
      'en': 'Account',
      'description': '',
      'parameters': '{}',
      'status': 'needs_review',
    };
    await pageState.webAction({
      'action': 'draft',
      'key': 'account.title',
      'value': undo,
    });
    expect(pageState.webState()['dirty'], false);
    await pageState.webAction({
      'action': 'draft',
      'key': 'account.title',
      'value': {...undo, 'status': 'approved'},
    });
    expect(pageState.flushEditor(), true);
    final result = await pageState.webAction({'action': 'state'});
    expect(
      result['state']['snapshot']['reviews']['account.title']['en'],
      'approved',
    );
    expect(result['state']['snapshot']['entries']['account.title']['zh'], '账户');
    await expectLater(
      pageState.webAction({'action': 'execute', 'command': 'arbitrary'}),
      throwsStateError,
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
  test('本机草稿恢复保留最新文件及输入框未提交内容', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-local-draft',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = TranslationLocalDraft(dir);
    final base = fixture();
    final draft = base.clone();
    draft.entries['account.title']['en'] = 'Draft account';
    final input = {
      'zh': '尚未完成的输入',
      'en': 'Typing',
      'description': '',
      'parameters': '{',
      'status': 'needs_review',
    };
    await store.write('/project', base, draft, 'account.title', input);
    final latest = base.clone();
    latest.entries['account.added'] = {'zh': '新代码条目', 'en': 'New code'};
    final restored = await TranslationLocalDraft(
      dir,
    ).restore('/project', latest);
    expect(restored.snapshot.entries['account.added']['en'], 'New code');
    expect(restored.snapshot.entries['account.title']['en'], 'Draft account');
    expect(restored.input?['parameters'], '{');
    expect(restored.warning, isNull);
  });
  test('冲突保留最新代码并备份完整草稿，已保存项不复活', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-local-draft',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = TranslationLocalDraft(dir);
    final base = fixture(), draft = fixture(), latest = fixture();
    draft.entries['account.title']['en'] = 'Draft';
    latest.entries['account.title']['en'] = 'New code';
    await store.write('/project', base, draft, null, null);
    final restored = await store.restore('/project', latest);
    expect(restored.snapshot.entries['account.title']['en'], 'New code');
    expect(restored.warning, contains('account.title'));
    expect(
      await dir.list().where((e) => e.path.contains('.conflict-')).length,
      1,
    );
    await store.write('/project', latest, latest, null, null);
    final saved = await store.restore('/project', latest);
    expect(saved.snapshot.entries['account.title']['en'], 'New code');
    expect(saved.warning, isNull);
  });
  test('损坏的本机草稿不阻止读取最新项目', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-corrupt-draft',
    );
    addTearDown(() => dir.delete(recursive: true));
    final store = TranslationLocalDraft(dir);
    await store.file('/project').writeAsString('{broken');
    final restored = await store.restore('/project', fixture());
    expect(restored.snapshot.entries['account.title']['en'], 'Account');
    expect(restored.warning, contains('草稿读取失败'));
    expect(await store.file('/project').readAsString(), '{broken');
  });
  test('macOS 恢复目录先取得原生持久授权，支持目录迁移', () async {
    const channel = MethodChannel('flutter_app_console/translation_directory');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return '/moved/project';
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    expect(
      await TranslationDirectoryAccess().restore('/old/project'),
      '/moved/project',
    );
    expect(calls.single.method, 'restore');
    expect(calls.single.arguments['path'], '/old/project');
  }, skip: !Platform.isMacOS);
  test('macOS 缺少目录授权时不能假装恢复成功', () async {
    const channel = MethodChannel('flutter_app_console/translation_directory');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(
            code: 'authorization_required',
            message: '请重新选择项目',
          );
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    await expectLater(
      TranslationDirectoryAccess().restore('/old/project'),
      throwsA(isA<PlatformException>()),
    );
  }, skip: !Platform.isMacOS);
  test('刷新自动恢复授权，缺失时打开系统选择框', () async {
    const channel = MethodChannel('flutter_app_console/translation_directory');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'restore') {
            throw PlatformException(code: 'authorization_required');
          }
          return '/authorized/project';
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    expect(
      await TranslationDirectoryAccess().restoreOrPick('/old/project'),
      '/authorized/project',
    );
    expect(calls.map((c) => c.method).toList(), ['restore', 'pick']);
    expect(calls.last.arguments['initialPath'], '/old/project');
  }, skip: !Platform.isMacOS);
  test('取消刷新授权返回空值，有效授权无需再次弹窗', () async {
    const channel = MethodChannel('flutter_app_console/translation_directory');
    bool authorized = false;
    int pickCount = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'restore') {
            if (authorized) return '/valid/project';
            throw PlatformException(code: 'directory_access');
          }
          pickCount++;
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    expect(
      await TranslationDirectoryAccess().restoreOrPick('/old/project'),
      isNull,
    );
    authorized = true;
    expect(
      await TranslationDirectoryAccess().restoreOrPick('/old/project'),
      '/valid/project',
    );
    expect(pickCount, 1);
  }, skip: !Platform.isMacOS);
  test('直接读取 Git HEAD，兼容子目录、worktree 和 detached HEAD', () async {
    final dir = await Directory.systemTemp.createTemp('translation-git');
    addTearDown(() => dir.delete(recursive: true));
    await Directory(
      '${dir.path}/repo/.git/worktrees/demo',
    ).create(recursive: true);
    await Directory('${dir.path}/repo/module').create();
    await File(
      '${dir.path}/repo/.git/HEAD',
    ).writeAsString('ref: refs/heads/dev_v1.2.0\n');
    expect(
      (await TranslationGitBranch.read('${dir.path}/repo')).branch,
      'dev_v1.2.0',
    );
    expect(
      (await TranslationGitBranch.read('${dir.path}/repo/module')).branch,
      'dev_v1.2.0',
    );
    await Directory('${dir.path}/worktree').create();
    await File(
      '${dir.path}/worktree/.git',
    ).writeAsString('gitdir: ../repo/.git/worktrees/demo\n');
    await File(
      '${dir.path}/repo/.git/worktrees/demo/HEAD',
    ).writeAsString('ref: refs/heads/feature/test\n');
    expect(
      (await TranslationGitBranch.read('${dir.path}/worktree')).branch,
      'feature/test',
    );
    await File(
      '${dir.path}/repo/.git/HEAD',
    ).writeAsString('abcdef01abcdef01abcdef01abcdef01abcdef01');
    expect(
      (await TranslationGitBranch.read('${dir.path}/repo')).branch,
      'detached HEAD · abcdef01',
    );
  });
  test('Git 元数据异常不能显示为非 Git 项目', () async {
    final dir = await Directory.systemTemp.createTemp(
      'translation-git-invalid',
    );
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/.git').writeAsString('gitdir: missing-directory');
    final result = await TranslationGitBranch.read(dir.path);
    expect(result.branch, '分支读取失败');
    expect(result.error, isNotEmpty);
    await File('${dir.path}/.git').delete();
    expect((await TranslationGitBranch.read(dir.path)).branch, '非 Git 项目');
  });
}
