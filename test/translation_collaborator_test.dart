import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_collaborator_window.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_collaboration.dart';
import 'package:flutter_app_console/translation/translation_page.dart';
import 'package:flutter_app_console/translation/translation_project.dart';

void main() {
  test('独立窗口不继承主窗口的暂停和固定调试端口，保留系统环境', () {
    final parent = <String, String>{
      'FLUTTER_ENGINE_SWITCHES': '2',
      'FLUTTER_ENGINE_SWITCH_1': 'start-paused=true',
      'FLUTTER_ENGINE_SWITCH_2': 'vm-service-port=12345',
      'PATH': '/usr/bin',
      'HOME': '/Users/test',
      'BIQU_TRANSLATION_COLLABORATOR': 'old',
    };
    final child = TranslationCollaboratorWindow.launchEnvironment(
      parent,
      '123',
    );
    expect(child, {
      'PATH': '/usr/bin',
      'HOME': '/Users/test',
      'BIQU_TRANSLATION_COLLABORATOR': '123',
    });
    expect(parent['FLUTTER_ENGINE_SWITCH_1'], 'start-paused=true');
  });
  tearDown(() => TranslationCollaboratorWindow.configure([]));
  test('协作者启动参数隔离每个窗口偏好，非法参数不切换模式', () {
    TranslationCollaboratorWindow.configure([]);
    final main = TranslationPreferences.defaultFile.path;
    TranslationCollaboratorWindow.configure(['--collaborator=12345']);
    final first = TranslationPreferences.defaultFile.path;
    expect(TranslationCollaboratorWindow.enabled, true);
    expect(first, contains('collaborators/12345'));
    expect(first, isNot(main));
    TranslationCollaboratorWindow.configure(['--collaborator=67890']);
    expect(TranslationPreferences.defaultFile.path, isNot(first));
    TranslationCollaboratorWindow.configure(['--collaborator=../invalid']);
    expect(TranslationCollaboratorWindow.enabled, false);
    expect(TranslationPreferences.defaultFile.path, main);
  });

  test('环境标记可独立启动协作者，命令行参数优先', () {
    TranslationCollaboratorWindow.configure([], environmentSession: '123456');
    expect(TranslationCollaboratorWindow.session, '123456');
    TranslationCollaboratorWindow.configure([
      '--collaborator=789',
    ], environmentSession: '123456');
    expect(TranslationCollaboratorWindow.session, '789');
    TranslationCollaboratorWindow.configure(
      [],
      environmentSession: '../invalid',
    );
    expect(TranslationCollaboratorWindow.enabled, false);
  });
  testWidgets('邀请端口独立编辑，粘贴地址拆分，无效端口不能发送', (tester) async {
    final collab = TranslationCollaboration();
    addTearDown(collab.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TranslationPage(
            useHtml: false,
            collaboration: collab,
            preferences: TranslationPreferences(
              file: File('/tmp/biqu-no-invite-preferences.json'),
            ),
          ),
        ),
      ),
    );
    final dynamic state = tester.state(find.byType(TranslationPage));
    final data = TranslationSnapshot(
      name: 'test',
      branch: 'main',
      entries: {
        'account.title': {'zh': '账户', 'en': 'Account'},
      },
      pages: {},
      reviews: {},
    );
    state.project = TranslationProject('/tmp/biqu-invite-test');
    state.snapshot = data;
    state.saved = data.clone();
    final pending = state.invite() as Future<void>;
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), '127.0.0.1:54321');
    await tester.pump();
    expect(
      tester.widget<TextField>(fields.at(0)).controller!.text,
      '127.0.0.1',
    );
    expect(tester.widget<TextField>(fields.at(1)).controller!.text, '54321');
    await tester.enterText(fields.at(1), '53123');
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '发送邀请'))
          .onPressed,
      isNotNull,
    );
    await tester.enterText(fields.at(1), '99999');
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '发送邀请'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    await pending;
    expect(collab.peers, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
