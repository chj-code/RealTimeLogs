import 'dart:io';
import 'package:flutter_app_console/notes/note_history.dart';
import 'package:flutter_app_console/notes/note_capture.dart';
import 'package:flutter_app_console/notes/note_find.dart';
import 'package:flutter_app_console/notes/note_format.dart';
import 'package:flutter_app_console/notes/note_markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/notes/note_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/notes/note_store.dart';

class _Collection extends NoteStore {
  @override
  Future<Note> save(Note draft) async => draft;

  @override
  Future<Note> move(Note note) async => note.change(deleted: !note.deleted);

  final first = Note.blank().change(title: '一号', text: 'a'),
      second = Note.blank().change(title: '二号', text: 'b');
  @override
  Future<NoteList> load() async =>
      (notes: [first, second], recovered: 0, unreadable: 0);
}

void main() {
  testWidgets('Markdown 表格插入、撤销、预览复选框回写原文', (t) async {
    final store = _Collection();
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1350, 830);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('笔记格式'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(InkWell, 'Markdown').last);
    await t.pumpAndSettle();
    final field = find.byKey(ValueKey(store.first.id));
    await t.enterText(field, '/');
    await t.pump();
    await t.tap(find.text('表格'));
    await t.pumpAndSettle();
    await t.tap(find.text('应用表格'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, contains('| 名称 | 值 |'));
    await t.tap(find.byTooltip('撤销表格'));
    await t.pumpAndSettle();
    await t.enterText(field, '- [ ] task');
    await t.pump(const Duration(milliseconds: 350));
    await t.pumpAndSettle();
    await t.tap(find.byType(Checkbox).last);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, '- [x] task');
  });

  test('历史差异仅标出插入和修改行', () {
    expect(sameVersionLines(['A', 'B', 'C'], ['new', 'A', 'Z', 'C']), {0, 2});
  });
  test('增量备份复用内容，迁移新目录保留附件、历史、回收站，坏清单拒绝写入', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final a = NoteStore(Directory.fromUri(root.uri.resolve('a/'))),
        b = NoteStore(Directory.fromUri(root.uri.resolve('b/')));
    final key = await a.addImage([1, 2, 3]);
    final v1 = await a.save(
      Note.blank().change(title: '旧笔记', text: '[附件](attachment:$key)'),
    );
    final v2 = await a.save(v1.change(text: '正文'));
    await a.patchSettings({
      v2.id: {
        'folder': '示例/中文',
        'tags': ['a'],
      },
    });
    await a.move(await a.save(Note.blank().change(text: '回收站')));
    final before = await b.save(Note.blank().change(text: '不动'));
    await a.snapshotLibrary();
    final objects = Directory.fromUri(a.snapshots.uri.resolve('objects/'));
    final count = objects.listSync().length;
    expect(await a.snapshotLibrary(intervalDays: 1), isNull);
    await a.snapshotLibrary();
    expect(objects.listSync().length, count);
    final manifest = File((await a.snapshotLibrary(destination: root))!);
    expect(await b.restoreLibrary(manifest), 2);
    final result = (await b.load()).notes;
    expect(result.length, 3);
    expect(result.singleWhere((n) => n.id == before.id).text, '不动');
    expect(result.singleWhere((n) => n.deleted).text, '回收站');
    final restored = result.singleWhere((n) => n.text == '正文');
    expect(restored.id, isNot(v2.id));
    expect((await b.history(restored)).first.text, v1.text);
    expect(await b.image(key).readAsBytes(), [1, 2, 3]);
    expect((await b.settings())[restored.id]['folder'], '示例/中文');
    final asset = File.fromUri(manifest.parent.uri.resolve('objects/$key'));
    await asset.writeAsBytes([0]);
    await expectLater(b.restoreLibrary(manifest), throwsFormatException);
    expect((await b.load()).notes.length, 3);
  });
  test('大笔记摘要不会覆盖正文，缓存损坏可恢复', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final s = NoteStore(root);
    final n = await s.save(Note.blank().change(text: '正文' * 90000));
    final stub = (await s.catalog('')).notes.single;
    expect(stub.excerpt, isTrue);
    await expectLater(s.save(stub.change(text: 'test')), throwsStateError);
    expect((await s.complete(stub)).text, n.text);
    await File.fromUri(
      root.uri.resolve('catalog/${n.id}.meta'),
    ).writeAsString('bad');
    expect((await s.complete((await s.catalog('')).notes.single)).text, n.text);
  });

  test('摘录保留日志中的 Markdown 围栏和反引号', () {
    const body = '\x60\x60\x60\n[]\n\x60\x60\x60';
    final section = captureSection('日志', body, DateTime(2026));
    expect(section, contains(body));
    expect(section, contains('\x60\x60\x60\x60text'));
    expect(detectNoteTool('{"key":1}'), 'json');
    expect(detectNoteTool('127.0.0.1'), 'http');
    expect(detectNoteTool('device/A/up/event'), 'mqtt');
  });
  testWidgets('分屏打开两篇不同笔记，结束分屏保留原稿', (t) async {
    final store = _Collection();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('笔记操作'));
    await t.pumpAndSettle();
    await t.tap(find.text('左右分屏'));
    await t.pumpAndSettle();
    await t.tap(find.text('二号').last);
    await t.pumpAndSettle();
    expect(find.byType(NotePage), findsNWidgets(2));
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    t.view.physicalSize = const Size(420, 360);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    t.view.physicalSize = const Size(1100, 730);
    await t.pumpAndSettle();
    expect(find.byKey(ValueKey(store.second.id)), findsOneWidget);
    await t.tap(find.byTooltip('笔记操作').first);
    await t.pumpAndSettle();
    await t.tap(find.text('结束分屏'));
    await t.pumpAndSettle();
    expect(find.byType(NotePage), findsOneWidget);
  });
  testWidgets('分屏删除当前笔记后不会重复打开另一侧正在编辑的笔记', (t) async {
    final store = _Collection();
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1680, 820);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('笔记操作'));
    await t.pumpAndSettle();
    await t.tap(find.text('左右分屏'));
    await t.pumpAndSettle();
    await t.tap(find.text('二号').last);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('展开笔记列表').first);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('移入回收站').first);
    await t.pumpAndSettle();
    expect(find.byKey(ValueKey(store.first.id)), findsNothing);
    expect(find.byKey(ValueKey(store.second.id)), findsOneWidget);
  });

  testWidgets('小窗口可以滚动预览并选择末尾的摘录目标', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(420, 320);
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    final notes = List.generate(12, (i) => Note.blank().change(title: '笔记 $i'));
    final selection = showCaptureDestination(
      t.element(find.byType(Scaffold)),
      '日志',
      '测试' * 500,
      notes,
      null,
    );
    await t.pumpAndSettle();
    await t.scrollUntilVisible(find.text('笔记 11'), 70);
    await t.pumpAndSettle();
    await t.tap(find.text('笔记 11'));
    await t.pumpAndSettle();
    expect(await selection, notes.last.id);
    expect(t.takeException(), isNull);
  });

  testWidgets('分屏保存后切换笔记，另一侧可以打开最新内容', (t) async {
    final store = _Collection();
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1680, 820);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('笔记操作'));
    await t.pumpAndSettle();
    await t.tap(find.text('左右分屏'));
    await t.pumpAndSettle();
    await t.tap(find.text('二号').last);
    await t.pumpAndSettle();
    final field = find.byKey(ValueKey(store.second.id));
    await t.enterText(field, '分屏修改');
    await t.pump();
    await t.tap(find.text('新建').last);
    await t.pumpAndSettle();
    expect(field, findsNothing);
    await t.tap(find.byTooltip('展开笔记列表').first);
    await t.pumpAndSettle();
    await t.tap(find.text('二号').first);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, '分屏修改');
  });

  test('高级查找全词行号和正则，整理 JSON 不修改未勾选任务', () {
    final notes = [Note.blank().change(text: 'abcs\nabc\nABC')];
    expect(searchNotes(notes, 'abc', whole: true).map((m) => m.line), [2, 3]);
    expect(
      searchNotes(notes, r'^abc$', regex: true, sensitive: true).single.line,
      2,
    );
    expect(formatNote('- [ ] task'), '- [ ] task');
  });
  for (final theme in [Brightness.light, Brightness.dark]) {
    testWidgets('GitHub Markdown 表格、代码、任务、提示 $theme', (t) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      const sample =
          '# 标题\n\n~~~text\n- [ ] 示例\n~~~\n\n- [ ] todo\n\n> [!NOTE]\n> message\n\n|A|B|\n|:-|--:|\n|1|2|\n\n\x60\x60\x60json\n{"x":"**"}\n\x60\x60\x60\n';
      var offset = -1;
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: theme),
          home: Scaffold(
            body: GithubPreview(
              text: sample,
              scroll: scroll,
              depth: 0,
              store: _Collection(),
              onTask: (s, i) => offset = i,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(Table), findsOneWidget);
      expect(find.text('Note'), findsOneWidget);
      await t.tap(find.byType(Checkbox));
      expect(offset, sample.lastIndexOf('[ ]') + 1);
      expect(find.byTooltip('复制代码'), findsNWidgets(2));
      expect(find.text('{"x":"**"}', findRichText: true), findsOneWidget);
    });
  }

  testWidgets('标签页打开、收藏和关闭，不改变笔记内容', (t) async {
    final store = _Collection();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('二号'));
    await t.pumpAndSettle();
    expect(find.byTooltip('标签页操作'), findsNWidgets(2));
    await t.tap(find.byTooltip('管理当前笔记'));
    await t.pumpAndSettle();
    await t.tap(find.text('收藏'));
    await t.pumpAndSettle();
    expect(find.text('★'), findsOneWidget);
    await t.tap(find.byTooltip('标签页操作').last);
    await t.pumpAndSettle();
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    expect(find.byTooltip('标签页操作'), findsNothing);
    expect(
      t
          .widget<TextField>(find.byKey(ValueKey(store.first.id)))
          .controller!
          .text,
      'a',
    );
  });

  test('整理工作区不重写旧笔记、备份和回收站，合并窗口间不同键', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final a = NoteStore(dir), b = NoteStore(dir);
    final n = await a.save(Note.blank().change(text: '# Hello\n内容'));
    expect(n.label, 'Hello');
    await a.move(await a.save(n.change(text: '改变')));
    final before = {
      for (final f in dir.listSync().whereType<File>())
        f.path: f.readAsBytesSync(),
    };
    await Future.wait([
      a.patchSettings({
        n.id: {
          'folder': 'A/B',
          'tags': ['x'],
        },
      }),
      b.patchSettings({
        'tabs': [n.id],
      }),
    ]);
    final data = await a.settings();
    expect(data[n.id]['folder'], 'A/B');
    expect(data['tabs'], [n.id]);
    for (final f in before.entries) {
      expect(File(f.key).readAsBytesSync(), f.value);
    }
    expect((await a.load()).notes.single.deleted, true);
  });
}
