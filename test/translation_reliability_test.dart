import 'dart:convert';
import 'dart:async';
import 'package:flutter_app_console/translation/translation_glossary.dart';
import 'package:flutter_app_console/translation/translation_quality.dart';
import 'package:flutter_app_console/translation/translation_changes_dialog.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';
import 'package:flutter_app_console/translation/translation_collaboration.dart';
import 'package:flutter_app_console/translation/translation_checkpoint.dart';
import 'package:flutter_app_console/translation/translation_collaborator_window.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_page.dart';
import 'package:flutter_app_console/relay/relay_server.dart';

class DelayedOutcomeCollaboration extends TranslationCollaboration {
  final entered = Completer<void>(), finish = Completer<void>();
  @override
  Future<void> outcome(
    TranslationSubmission submission,
    List<String> keys,
    String status,
  ) async {
    entered.complete();
    await finish.future;
  }
}

class TestSocket extends Fake implements WebSocket {
  @override
  int get readyState => WebSocket.open;
  @override
  void add(dynamic data) {}
}

TranslationSnapshot fixture() => TranslationSnapshot(
  name: 'app',
  branch: 'main',
  entries: {
    'account.title': {'zh': '账户', 'en': 'Account'},
  },
  pages: {},
  reviews: {},
);
Future<void> waitFor(bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('timeout');
}

void main() {
  test('拒绝期间收到其它提交，重启不能恢复已拒绝项', () async {
    final directory = await Directory.systemTemp.createTemp(
      'console-inbox-race',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/inbox.json');
    final host = DelayedOutcomeCollaboration();
    addTearDown(host.dispose);
    await host.openInbox(file);
    final first = TranslationSubmission(
      sender: 'A',
      senderId: 'a',
      changes: {
        'account.title': {
          'review': {'en': 'approved'},
        },
      },
    );
    final second = TranslationSubmission(
      sender: 'B',
      senderId: 'b',
      changes: {
        'account.title': {
          'review': {'en': 'approved'},
        },
      },
    );
    host.submissions.add(first);
    await host.persistInbox();
    final rejection = host.rejectSubmission(first);
    await host.entered.future;
    host.submissions.add(second);
    await host.persistInbox();
    host.finish.complete();
    await rejection;
    final restored = TranslationCollaboration();
    addTearDown(restored.dispose);
    await restored.openInbox(file);
    expect(restored.submissions.map((s) => s.sender), ['B']);
  });
  test('译文推荐排除当前条目和空英文，并保持原文不变', () {
    final data = fixture();
    data.entries['account.other'] = {'zh': '账户', 'en': 'Profile'};
    final suggestions = TranslationGlossary.suggest(data, 'account.title', {
      '账户': 'Account',
    });
    expect(
      suggestions.map((s) => s['en']),
      containsAll(['Account', 'Profile']),
    );
    expect(data.entries['account.title']['en'], 'Account');
  });
  test('质量检查保留空英文规则，识别占位符及同文不同译', () {
    final data = fixture();
    data.entries['account.title']['en'] = '';
    expect(TranslationQuality.inspect(data), isEmpty);
    data.entries['account.count'] = {
      'zh': '已选 @count',
      'en': 'Selected @total',
    };
    data.entries['account.other'] = {'zh': '账户', 'en': 'Profile'};
    data.entries['account.more'] = {'zh': '账户', 'en': 'Account'};
    final issues = TranslationQuality.inspect(data);
    expect(issues.any((v) => v['key'] == 'account.count'), true);
    expect(issues.any((v) => v['message']!.contains('不同英文')), true);
  });
  test('协作提交记录原始版本，并标记主端同项修改冲突', () {
    final current = fixture();
    current.entries['account.title']['zh'] = '新的账户';
    final submission = TranslationSubmission(
      sender: 'a',
      senderId: 'id',
      baseline: {
        'account.title': {
          'entry': {'zh': '账户', 'en': 'Account'},
          'review': null,
        },
      },
      changes: {
        'account.title': {
          'entry': {'zh': '账户', 'en': 'Profile'},
        },
      },
    );
    expect(submission.conflicts(current), {'account.title'});
    expect(submission.conflicts(fixture()), isEmpty);
  });
  testWidgets('过期提交可查看和拒绝，且不允许勾选无效条目', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const Scaffold();
          },
        ),
      ),
    );
    final result = showTranslationChanges(
      context,
      title: '提交对比',
      before: fixture(),
      after: fixture(),
      keys: ['account.title'],
      confirm: '合并',
      selectable: true,
      blocked: {'account.title': '翻译已删除'},
      allowReject: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('无法合并：翻译已删除'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).onChanged, isNull);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '合并'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('拒绝本次提交'));
    await tester.pumpAndSettle();
    expect(await result, isEmpty);
  });
  test('持久事务重放多个模块，并清除事务清单', () async {
    final dir = await Directory.systemTemp.createTemp('console-transaction');
    addTearDown(() => dir.delete(recursive: true));
    await Directory(
      '${dir.path}/localization/.console-state',
    ).create(recursive: true);
    final account = jsonEncode(fixture().entries);
    final other = jsonEncode({
      'other.title': {'zh': '其它', 'en': 'Other'},
    });
    await File('${dir.path}/localization/account.json').writeAsString(account);
    await File(
      '${dir.path}/localization/.console-state/transaction.json',
    ).writeAsString(
      jsonEncode([
        {'path': 'localization/account.json', 'before': null, 'after': account},
        {'path': 'localization/other.json', 'before': null, 'after': other},
      ]),
    );
    final snapshot = await TranslationProject(dir.path).load();
    expect(
      snapshot.entries.keys,
      containsAll(['account.title', 'other.title']),
    );
    expect(
      await File(
        '${dir.path}/localization/.console-state/transaction.json',
      ).exists(),
      false,
    );
  });
  test('事务恢复不覆盖其它工具写入的不同内容', () async {
    final dir = await Directory.systemTemp.createTemp('console-conflict');
    addTearDown(() => dir.delete(recursive: true));
    await Directory(
      '${dir.path}/localization/.console-state',
    ).create(recursive: true);
    final file = File('${dir.path}/localization/account.json');
    await file.writeAsString('external');
    await File(
      '${dir.path}/localization/.console-state/transaction.json',
    ).writeAsString(
      jsonEncode([
        {
          'path': 'localization/account.json',
          'before': 'old',
          'after': jsonEncode(fixture().entries),
        },
      ]),
    );
    await expectLater(TranslationProject(dir.path).load(), throwsStateError);
    expect(await file.readAsString(), 'external');
  });
  test('Dart 保留字、父子 Key、生成类名冲突均在保存前拒绝', () {
    for (final entries in [
      {
        'account.class': {'zh': '类', 'en': 'Class'},
      },
      {
        'account.title': {'zh': '标题', 'en': 'Title'},
        'account.title.child': {'zh': '子级', 'en': 'Child'},
      },
      {
        'account.ab.c.title': {'zh': '甲', 'en': 'A'},
        'account.abC.title': {'zh': '乙', 'en': 'B'},
      },
    ]) {
      final snapshot = fixture()..entries.clear();
      snapshot.entries.addAll(entries);
      expect(
        () => TranslationProject.validate(snapshot),
        throwsFormatException,
      );
    }
  });

  test('修复回归: 两个窗口复用身份时，后提交不会覆盖前窗口待合并项', () async {
    final host = TranslationCollaboration(),
        a = TranslationCollaboration(),
        b = TranslationCollaboration();
    final sa = RelayServer(loadViewer: () async => ''),
        sb = RelayServer(loadViewer: () async => '');
    a.onInvite = (_, _) async => true;
    b.onInvite = (_, _) async => true;
    sa.onTranslationRequest = a.accept;
    sb.onTranslationRequest = b.accept;
    await sa.start(port: 0, address: InternetAddress.loopbackIPv4);
    await sb.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(() async {
      host.dispose();
      a.dispose();
      b.dispose();
      await sa.dispose();
      await sb.dispose();
    });
    await host.invite('127.0.0.1', sa.port, true, fixture());
    await host.invite('127.0.0.1', sb.port, true, fixture());
    await waitFor(() => a.remote != null && b.remote != null);
    a.clientId = 'shared-identity';
    b.clientId = 'shared-identity';
    final first = fixture();
    first.entries['account.title']['en'] = 'Window A';
    a.submit(first);
    await waitFor(() => a.lastSubmitted != null);
    final second = fixture();
    second.entries['account.title']['en'] = 'Window B';
    b.submit(second);
    await waitFor(() => b.lastSubmitted != null);
    expect(host.submissions.length, 2);
    expect(
      host.submissions.map((s) => s.changes['account.title']['entry']['en']),
      ['Window A', 'Window B'],
    );
    await host.rejectSubmission(host.submissions.first);
    await waitFor(() => a.lastSubmitted == null);
    expect(host.submissions.length, 1);
    expect(
      host.submissions.single.changes['account.title']['entry']['en'],
      'Window B',
    );
  });
  test('修复回归: 保存中断留下临时文件时，项目加载不恢复模块', () async {
    final dir = await Directory.systemTemp.createTemp('biqu-audit-crash');
    addTearDown(() => dir.delete(recursive: true));
    await Directory('${dir.path}/localization').create();
    await File(
      '${dir.path}/localization/account.json.console-tmp',
    ).writeAsString(jsonEncode(fixture().entries));
    final loaded = await TranslationProject(dir.path).load();
    expect(loaded.entries, fixture().entries);
    expect(
      await File('${dir.path}/localization/account.json.console-tmp').exists(),
      false,
    );
  });
  test('修复回归: 审核提交对应条目被主端删除后无法进入合并预览', () {
    final removed = fixture()..entries.clear();
    expect(
      () => TranslationCollaboration.applyChanges(removed, {
        'account.title': {
          'review': {'en': 'approved'},
        },
      }),
      throwsFormatException,
    );
  });
  testWidgets('修复回归: 新协作测试窗口继承另一窗口的 clientId', (tester) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('biqu-audit-session'),
    ))!;
    const identity = 'host/app/main';
    final path =
        '${root.path}/collaboration_drafts/${base64Url.encode(utf8.encode(identity))}/111.json';
    await tester.runAsync(
      () => TranslationCheckpoint(File(path)).write({
        'snapshot': fixture().toJson(),
        'baseline': fixture().toJson(),
        'clientId': 'existing-peer-identity',
      }),
    );
    TranslationCollaboratorWindow.session = '222';
    final collab = TranslationCollaboration();
    collab.upstream = TranslationPeer(
      TestSocket(),
      name: 'host',
      editable: true,
      hostSide: false,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collab,
            preferences: TranslationPreferences(
              file: File('${root.path}/collaborators/222/preferences.json'),
            ),
          ),
        ),
      ),
    );
    final dynamic state = tester.state(find.byType(TranslationPage));
    await tester.runAsync(() async {
      collab.remote = fixture();
      collab.remoteBaseline = fixture();
      collab.changed();
      await state.guestRecovery;
    });
    expect(collab.clientId, isNot('existing-peer-identity'));
    await tester.pumpWidget(const SizedBox.shrink());
    collab.dispose();
    TranslationCollaboratorWindow.session = null;
    await tester.runAsync(() => root.delete(recursive: true));
  });
}
