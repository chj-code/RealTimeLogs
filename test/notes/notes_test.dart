import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show LogicalKeyboardKey, PhysicalKeyboardKey, SystemChannels;
import 'package:flutter_app_console/home/panel_window.dart';
import 'package:flutter_app_console/home/panel_workspace.dart';
import 'package:flutter_app_console/notes/note_code.dart';
import 'package:flutter_app_console/notes/note_backup.dart';
import 'package:flutter_app_console/notes/note_cursors.dart';
import 'package:flutter_app_console/notes/note_format.dart';
import 'package:flutter_app_console/notes/note_page.dart';
import 'package:flutter_app_console/notes/note_picture.dart';
import 'package:flutter_app_console/notes/note_store.dart';
import 'package:flutter_app_console/notes/note_search.dart';
import 'package:flutter_app_console/notes/note_txt.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

final class _TxtFile extends PlatformFile {
  @override
  String get name => '测试.txt';
  @override
  Future<Uint8List> readAsBytes() async => utf8.encode('  文本\r\n{"v":1}\n');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker extends FilePickerPlatform {
  String? savedName;
  Uint8List? savedData;

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => [_TxtFile()];

  @override
  Future<Uri?> saveFile({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
    String? dialogTitle,
    String? initialDirectory,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    savedName = fileName;
    savedData = bytes;
    return Uri.file(fileName);
  }
}

class _Memory extends NoteStore {
  final records = <String, Note>{};
  List<Note> versions = [];
  @override
  Future<Note> move(Note note) => save(note.change(deleted: !note.deleted));

  @override
  Future<void> purge(List<Note> targets) async {
    for (final n in targets) {
      expect(records[n.id]!.deleted, isTrue);
      records.remove(n.id);
    }
  }

  @override
  Future<Note> restoreVersion(Note current, Note version) async {
    versions.insert(0, current);
    return save(
      current.change(
        title: version.title,
        text: version.text,
        format: version.format,
        language: version.language,
      ),
    );
  }

  @override
  Future<List<Note>> history(Note note) async => versions;
  Completer<void>? wait;
  bool fail = false;
  @override
  Future<NoteList> load() async {
    final snapshot = records.values.toList();
    await loading?.future;
    return (notes: snapshot, recovered: 0, unreadable: 0);
  }

  Completer<void>? loading;
  @override
  Future<Note> save(Note draft) async {
    await wait?.future;
    if (fail) throw const FileSystemException('full');
    final current = records[draft.id];
    if (current != null && current.revision != draft.revision) {
      final copy = Note(
        id: 'conflict-${draft.id}',
        title: '${draft.label}（冲突副本）',
        text: draft.text,
        format: draft.format,
        language: draft.language,
        pinned: draft.pinned,
        revision: 1,
      );
      records[copy.id] = copy;
      return copy;
    }
    return records[draft.id] = Note(
      id: draft.id,
      title: draft.title,
      text: draft.text,
      format: draft.format,
      language: draft.language,
      pinned: draft.pinned,
      deleted: draft.deleted,
      revision: draft.revision + 1,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mixed =
      r'''请求 {"large":999999999999999999999999,"large":1.00,"escaped":"\"}","url":"https://example.org"} 尾
[INFO] [1,{"v":true},null] 普通 https://example.com
{"partial":''';
  test('多段 JSON 只改变空白，保留半截内容、重复键、大整数、转义与链接', () {
    final output = formatNote(mixed);
    expect(noteJsonRanges(mixed), hasLength(2));
    expect(
      output,
      startsWith(
        '请求 {\n  "large": 999999999999999999999999,\n  "large": 1.00,',
      ),
    );
    expect(output, contains(r'"escaped": "\"}"'));
    expect(output, contains('[INFO] [\n  1,'));
    expect(output, endsWith('普通 https://example.com\n{"partial":'));
    expect(formatNote(output), output);
    expect(formatNote('{"a":[1,2]'), '{"a":[1,2]');
    expect(
      formatNote('[1](https://example.test)'),
      '[1](https://example.test)',
    );
  });
  test('Markdown 不解析 JSON 内的标记，保留链接和本地附件', () {
    final id = '0' * 64;
    final blocks = noteBlocks(
      '# 标题\n\n**加粗** {"a":"**原文**"}\n\n![图片](attachment:$id)\n\n```json\n[1,2]\n```',
      format: NoteFormat.markdown,
      dark: false,
    );
    expect(blocks.where((b) => b.image != null).single.image, id);
    final text = blocks.map((b) => b.span?.toPlainText() ?? '').join();
    expect(text, contains('标题'));
    expect(text, contains('加粗 {\n  "a": "**原文**"'));
    expect(text, contains('[\n  1,\n  2\n]'));
  });
  test('持久化校验、跨窗口版本冲突、备份恢复及损坏隔离', () async {
    final dir = await Directory.systemTemp.createTemp('notes-中文 ');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final n = await store.save(
      Note.blank().change(
        title: '第一篇',
        text: mixed,
        format: NoteFormat.markdown,
      ),
    );
    final latest = await store.save(n.change(text: '更新'));
    final other = await NoteStore(dir).save(n.change(text: '旧窗口'));
    expect(other.id, isNot(n.id));
    expect(other.title, contains('冲突副本'));
    final read = await store.load();
    expect(read.notes.map((e) => e.text), unorderedEquals(['旧窗口', '更新']));
    final primary = File.fromUri(dir.uri.resolve('${latest.id}.json'));
    final tmp = File.fromUri(dir.uri.resolve('${latest.id}.tmp'));
    await primary.rename(tmp.path);
    final pending = await store.load();
    expect(pending.recovered, 1);
    expect(pending.notes.firstWhere((e) => e.id == latest.id).text, '更新');
    await tmp.rename(primary.path);
    await primary.writeAsString(
      (await primary.readAsString()).replaceAll('更新', '损坏'),
    );
    final recovered = await store.load();
    expect(recovered.recovered, 1);
    final backup = recovered.notes.firstWhere((e) => e.id == n.id);
    expect(backup.text, mixed);
    expect(backup.format, NoteFormat.markdown);
    await store.save(backup.change(text: '恢复写入'));
    expect((await store.load()).recovered, 0);
    await primary.writeAsString('bad');
    await File.fromUri(dir.uri.resolve('${n.id}.bak')).writeAsString('bad');
    expect((await store.load()).unreadable, 1);
    expect((await store.load()).notes.single.id, other.id);
    await expectLater(store.save(backup), throwsFormatException);
    expect(() => store.image('../file'), throwsFormatException);
  });

  test('同目录同时写入保留两份内容，滚动备份和分时快照可独立取回', () async {
    final dir = await Directory.systemTemp.createTemp('history-');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final initial = await store.save(Note.blank().change(text: '初稿'));
    final saves = await Future.wait([
      store.save(initial.change(text: '窗口一')),
      NoteStore(dir).save(initial.change(text: '窗口二')),
    ]);
    expect(saves.map((n) => n.id).toSet(), hasLength(2));
    expect(
      (await store.load()).notes.map((n) => n.text),
      unorderedEquals(['窗口一', '窗口二']),
    );
    final original = saves.firstWhere((n) => n.id == initial.id);
    final last = await store.save(original.change(text: '新稿'));
    final versions = await store.history(last);
    expect(versions.map((n) => n.text), [original.text, '初稿']);
    await expectLater(
      store.history(const Note(id: '../bad')),
      throwsFormatException,
    );
    await File.fromUri(
      dir.uri.resolve('${initial.id}.bak'),
    ).writeAsString('invalid');
    expect((await store.history(last)).single.text, '初稿');
    expect(
      (await store.load()).notes.firstWhere((n) => n.id == initial.id).text,
      '新稿',
    );
  });

  test('清空只处理确认版本，清除临时文件、备份和历史，保留其他版本引用的图片', () async {
    final dir = await Directory.systemTemp.createTemp('purge-');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final other = NoteStore(dir);
    final shared = await store.addImage([1, 2, 3]);
    final own = await store.addImage([4, 5, 6]);
    final protected = await store.save(
      Note.blank().change(text: '![保留](attachment:$shared)'),
    );
    await store.save(protected.change(text: '仅历史引用'));
    final initial = await store.save(
      Note.blank().change(text: '![旧](attachment:$own)'),
    );
    final changed = await store.save(
      initial.change(text: '![共享](attachment:$shared)'),
    );
    final deleted = await store.save(changed.change(deleted: true));
    final second = await store.save(
      Note.blank().change(text: '第二篇', deleted: true),
    );
    final restored = await other.save(second.change(deleted: false));
    await expectLater(store.purge([deleted, second]), throwsStateError);
    await expectLater(store.purge([restored]), throwsFormatException);
    expect((await store.load()).notes, hasLength(3));
    final temp = File.fromUri(dir.uri.resolve('${deleted.id}.tmp'));
    await temp.writeAsString('invalid');
    final more = await store.save(
      Note.blank().change(text: '新移入', deleted: true),
    );
    await store.purge([deleted]);
    expect(
      (await store.load()).notes.map((e) => e.id),
      unorderedEquals([restored.id, protected.id, more.id]),
    );
    expect(await store.history(deleted), isEmpty);
    expect(await store.image(shared).exists(), isTrue);
    expect(await store.image(own).exists(), isFalse);
    expect(
      await dir.list(recursive: true).any((e) => e.path.contains(deleted.id)),
      isFalse,
    );
    await store.purge([more]);
    expect((await store.load()).notes.where((e) => e.deleted), isEmpty);
  });

  test('恢复历史生成新修订并保留恢复前现稿，拒绝跨窗口覆盖', () async {
    final dir = await Directory.systemTemp.createTemp('note-restore-');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final initial = await store.save(
      Note.blank().change(title: '一', text: '旧文', format: NoteFormat.plain),
    );
    final now = await store.save(
      initial.change(
        title: '二',
        text: '现稿',
        format: NoteFormat.code,
        pinned: true,
      ),
    );
    final restored = await store.restoreVersion(now, initial);
    expect(restored.id, now.id);
    expect(restored.revision, now.revision + 1);
    expect(restored.pinned, isTrue);
    expect(restored.format, NoteFormat.plain);
    expect(restored.text, '旧文');
    final latest = await store.save(restored.change(text: '继续编辑'));
    expect((await store.history(latest)).map((e) => e.text), contains('现稿'));
    await expectLater(store.restoreVersion(now, initial), throwsStateError);
    expect((await store.load()).notes.single.text, '继续编辑');
  });

  test('移入回收站再恢复后保留采样间隔内的编辑记录，过期操作不会复活已删除内容', () async {
    final dir = await Directory.systemTemp.createTemp('note-move-');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final first = await store.save(Note.blank().change(text: '初稿'));
    final second = await store.save(first.change(text: '第二版'));
    final last = await store.save(second.change(text: '最后编辑'));
    final deleted = await store.move(last);
    final restored = await store.move(deleted);
    expect((await store.history(restored)).map((e) => e.text), ['第二版', '初稿']);
    final again = await store.move(restored);
    await store.purge([again]);
    await expectLater(store.move(again), throwsStateError);
    expect((await store.load()).notes, isEmpty);
  });

  Finder editor() => find.byWidgetPredicate(
    (w) => w is TextField && w.controller is NoteEditorController,
  );
  Future<void> open(WidgetTester t, _Memory store, {bool small = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = small ? const Size(385, 340) : const Size(1200, 710);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: small ? ShellTheme.dark() : ShellTheme.light(),
        home: Scaffold(body: NotePage(active: true, store: store)),
      ),
    );
    await t.pumpAndSettle();
  }

  test('TXT 以新笔记导入，保留空格、CRLF 和正文，识别 BOM，拒绝损坏编码', () async {
    const text = '  # 标题\r\n{"a":1}  \r\nhttps://example.com\n';
    final note = importTxt(
      '示例.TXT',
      Uint8List.fromList([239, 187, 191, ...utf8.encode(text)]),
    );
    expect(note.title, '示例');
    expect(note.text, text);
    expect(note.format, NoteFormat.plain);
    expect(txtFileName(note), '示例.txt');
    expect(txtFileName(note.change(title: 'NUL.txt')), '_NUL.txt');
    expect(
      importTxt('a.txt', Uint8List.fromList([255, 254, 45, 78])).text,
      '中',
    );
    expect(
      importTxt('b.txt', Uint8List.fromList([254, 255, 78, 45])).text,
      '中',
    );
    expect(
      () => importTxt('c.txt', Uint8List.fromList([254, 255, 78])),
      throwsFormatException,
    );
    expect(
      () => importTxt('d.txt', Uint8List.fromList([128])),
      throwsFormatException,
    );
    final literal = '$text![图片](attachment:${"a" * 64})';
    final blocks = noteBlocks(literal, format: note.format, dark: true);
    expect(blocks.single.span!.toPlainText(), literal);
    expect(blocks.single.span!.children, isNull);
    final dir = await Directory.systemTemp.createTemp('txt-note');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    final saved = await store.save(note);
    final restored = (await store.load()).notes.single;
    expect(restored.format, NoteFormat.plain);
    expect(restored.text, note.text);
    final file = File.fromUri(dir.uri.resolve('${saved.id}.json'));
    final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(data.containsKey('markdown'), isFalse);
    expect(data['format'], 'plain');
    expect(data['language'], 'auto');
    for (final field in ['format', 'language']) {
      final fields = {...data}
        ..remove('checksum')
        ..remove(field);
      final invalid = jsonEncode({
        ...fields,
        'checksum': sha256.convert(utf8.encode(jsonEncode(fields))).toString(),
      });
      await file.writeAsString(invalid);
      final read = await store.load();
      expect(read.notes, isEmpty);
      expect(read.unreadable, 1);
      expect(await file.readAsString(), invalid);
    }
  });

  testWidgets('纯文本模式关闭自动排版，切换格式不改正文，每篇独立保存', (t) async {
    final store = _Memory();
    await open(t, store);
    await t.enterText(editor(), mixed);
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    Future<void> choose(String name) async {
      await t.tap(find.byTooltip('笔记格式'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(InkWell, name).last);
      await t.pumpAndSettle();
      await t.pump(const Duration(milliseconds: 310));
    }

    await choose('纯文本 .txt');
    final c = t.widget<TextField>(editor()).controller!;
    expect(
      c
          .buildTextSpan(context: t.element(editor()), withComposing: false)
          .children,
      isNull,
    );
    expect(find.text('整理 JSON'), findsNothing);
    expect(find.byTooltip('插入图片'), findsNothing);
    expect(find.text(formatNote(mixed)), findsNothing);
    expect(store.records.values.single.format, NoteFormat.plain);
    expect(store.records.values.single.text, mixed);
    await choose('Markdown');
    expect(find.byTooltip('加粗'), findsOneWidget);
    expect(c.text, mixed);
    await choose('智能');
    expect(find.text(formatNote(mixed)), findsOneWidget);
    expect(c.text, mixed);
    expect(t.takeException(), isNull);
  });

  testWidgets('键盘缩放覆盖主键盘、小键盘和预览，保留选区与内容', (t) async {
    final store = _Memory();
    await open(t, store);
    await t.enterText(editor(), 'abc');
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    final controller = t.widget<TextField>(editor()).controller!;
    const selection = TextSelection(baseOffset: 0, extentOffset: 2);
    controller.selection = selection;
    final saved = store.records.values.single.revision;
    Future<void> chord(
      LogicalKeyboardKey key, {
      bool mac = false,
      bool shift = false,
    }) async {
      final mod = mac
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await t.sendKeyDownEvent(mod);
      if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyEvent(
        key,
        physicalKey: key == LogicalKeyboardKey.add
            ? PhysicalKeyboardKey.equal
            : null,
      );
      if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyUpEvent(mod);
      await t.pumpAndSettle();
    }

    await chord(LogicalKeyboardKey.equal, mac: true);
    expect(find.text('110%'), findsOneWidget);
    expect(
      MediaQuery.textScalerOf(t.element(editor())).scale(10),
      closeTo(11, 0.01),
    );
    await chord(LogicalKeyboardKey.equal, shift: true);
    expect(find.text('120%'), findsOneWidget);
    await chord(LogicalKeyboardKey.numpadAdd);
    await chord(LogicalKeyboardKey.numpadSubtract);
    await chord(LogicalKeyboardKey.minus, mac: true);
    expect(find.text('110%'), findsOneWidget);
    expect(controller.selection, selection);
    await chord(LogicalKeyboardKey.digit0);
    expect(find.text('100%'), findsOneWidget);
    await t.tap(find.text('预览'));
    await t.pumpAndSettle();
    await chord(LogicalKeyboardKey.add, shift: true, mac: true);
    expect(find.text('110%'), findsOneWidget);
    expect(
      MediaQuery.textScalerOf(
        t.element(
          find.descendant(
            of: find.byType(SelectionArea),
            matching: find.text('abc'),
          ),
        ),
      ).scale(10),
      closeTo(11, 0.01),
    );
    expect(store.records.values.single.revision, saved);
    expect(controller.text, 'abc');
    expect(t.takeException(), isNull);
  });

  testWidgets('TXT 菜单先保存旧笔记再导入，导出仅含新笔记正文', (t) async {
    final original = FilePickerPlatform.instance;
    final picker = _Picker();
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = original);
    final store = _Memory();
    await open(t, store, small: true);
    await t.enterText(editor(), '保留原来的笔记');
    Future<void> choose(String text) async {
      await t.tap(find.text('文件'));
      await t.pumpAndSettle();
      await t.tap(find.text(text));
      await t.pumpAndSettle();
    }

    await choose('导入 .txt 为新笔记');
    const raw = '  文本\r\n{"v":1}\n';
    expect(
      store.records.values.map((e) => e.text),
      unorderedEquals(['保留原来的笔记', raw]),
    );
    expect(t.widget<TextField>(editor()).controller!.text, raw);
    expect(find.text('纯文本 .txt'), findsOneWidget);
    await choose('导出正文为 .txt');
    expect(picker.savedName, '测试.txt');
    expect(utf8.decode(picker.savedData!), raw);
    expect(t.takeException(), isNull);
  });

  for (final mac in [true, false]) {
    testWidgets('键盘复制、粘贴、剪切只操作当前输入框，保存替换后的选区 mac=$mac', (t) async {
      final store = _Memory();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String clip = '';
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clip = call.arguments['text'] as String;
        }
        if (call.method == 'Clipboard.getData') return {'text': clip};
        if (call.method == 'Clipboard.hasStrings') {
          return {'value': clip.isNotEmpty};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await open(t, store);
      final mod = mac
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      Future<void> cmd(LogicalKeyboardKey key) async {
        await t.sendKeyDownEvent(mod);
        await t.sendKeyEvent(key);
        await t.sendKeyUpEvent(mod);
        await t.pumpAndSettle();
      }

      final body = t.widget<TextField>(editor()).controller!;
      await t.enterText(editor(), 'abc123def');
      body.selection = const TextSelection(baseOffset: 3, extentOffset: 6);
      await t.pump();
      await cmd(LogicalKeyboardKey.keyC);
      expect(clip, '123');
      clip = '你好\n{"a":1}';
      await cmd(LogicalKeyboardKey.keyV);
      expect(body.text, 'abc你好\n{"a":1}def');
      expect(body.selection.extentOffset, 3 + clip.length);
      clip = '!';
      await cmd(LogicalKeyboardKey.keyV);
      final source = body.text;
      expect(source, 'abc你好\n{"a":1}!def');
      for (final hint in ['未命名笔记', '搜索标题或正文']) {
        final target = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == hint,
        );
        await t.enterText(target, 'hello');
        await cmd(LogicalKeyboardKey.keyA);
        await cmd(LogicalKeyboardKey.keyX);
        expect(clip, 'hello');
        expect(t.widget<TextField>(target).controller!.text, isEmpty);
        await cmd(LogicalKeyboardKey.keyV);
        expect(t.widget<TextField>(target).controller!.text, 'hello');
        expect(body.text, source);
      }
      await t.pump(const Duration(milliseconds: 400));
      expect(store.records.values.single.text, source);
      expect(store.records.values.single.title, 'hello');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('多笔记切回时恢复原文选区和滚动位置', (t) async {
    final store = _Memory();
    final first = Note.blank().change(title: '长文', text: '一行\n' * 200);
    final second = Note.blank().change(title: '短文', text: '第二篇');
    store.records.addAll({first.id: first, second.id: second});
    await open(t, store);
    final field = t.widget<TextField>(editor());
    field.controller!.selection = const TextSelection(
      baseOffset: 90,
      extentOffset: 92,
    );
    await t.pumpAndSettle();
    field.scrollController!.jumpTo(500);
    await t.pumpAndSettle();
    await t.tap(find.text('短文').first);
    await t.pumpAndSettle();
    expect(field.controller!.text, '第二篇');
    await t.tap(find.text('长文').first);
    await t.pumpAndSettle();
    expect(
      field.controller!.selection,
      const TextSelection(baseOffset: 90, extentOffset: 92),
    );
    expect(field.scrollController!.offset, closeTo(500, 1));
  });

  testWidgets('记事本四级折叠只作用于预览，展开后保留精度和多个 JSON 片段', (t) async {
    final store = _Memory();
    await open(t, store);
    const raw =
        '{"a":{"b":[{"c":{"隐藏":"} ]"}}]},"精度":9007199254740993123}\n[1,2]';
    await t.enterText(editor(), raw);
    await t.pump(const Duration(milliseconds: 450));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('note-json-4')));
    await t.pumpAndSettle();
    final preview = find.descendant(
      of: find.byType(SelectionArea),
      matching: find.byType(Text),
    );
    final folded = t
        .widgetList<Text>(preview)
        .map((w) => w.textSpan?.toPlainText() ?? '')
        .join();
    expect(folded, contains('{…}'));
    expect(folded, isNot(contains('隐藏')));
    expect(folded, contains('9007199254740993123'));
    expect(t.widget<TextField>(editor()).controller!.text, raw);
    expect(store.records.values.single.text, raw);
    await t.tap(find.byKey(const ValueKey('note-json-0')));
    await t.pumpAndSettle();
    expect(find.text(formatNote(raw)), findsOneWidget);
  });

  testWidgets('记事本按逻辑行跳转、显示选区和专注编辑，不改动内容', (t) async {
    final store = _Memory();
    await open(t, store, small: true);
    const text = '第一行\n\n第三行😀\n末尾';
    await t.enterText(editor(), text);
    await t.pumpAndSettle();
    final body = t.widget<TextField>(editor()).controller!;
    await t.tap(find.byTooltip('跳转到行（⌘L / Ctrl+L）'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).last, '3');
    await t.pump();
    await t.tap(find.text('跳转'));
    await t.pumpAndSettle();
    expect(body.selection.extentOffset, text.indexOf('第三行'));
    expect(find.text('行 3，列 1'), findsOneWidget);
    await t.tap(find.byTooltip('隐藏行号'));
    await t.pump();
    expect(find.byTooltip('显示行号'), findsOneWidget);
    await t.tap(find.byTooltip('专注模式'));
    await t.pumpAndSettle();
    expect(find.byTooltip('笔记格式'), findsNothing);
    await t.sendKeyEvent(LogicalKeyboardKey.f11);
    await t.pumpAndSettle();
    expect(find.byTooltip('笔记格式'), findsOneWidget);
    expect(body.text, text);
    expect(store.records.values.single.text, text);
  });

  testWidgets('窄窗口放大后，首行和滚动到底部的光标留在输入框边距内', (t) async {
    await open(t, _Memory(), small: true);
    final field = editor();
    final state = t.state<EditableTextState>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    Future<void> within(String text) async {
      await t.enterText(field, text);
      await t.pumpAndSettle();
      final editable = state.renderEditable;
      final caret = editable.getLocalRectForCaret(
        TextPosition(offset: text.length),
      );
      final bounds = t.getRect(field).deflate(5);
      expect(bounds.contains(editable.localToGlobal(caret.topLeft)), isTrue);
      expect(
        bounds.contains(editable.localToGlobal(caret.bottomRight)),
        isTrue,
      );
    }

    await within('输入');
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    for (int i = 0; i < 17; i++) {
      await t.sendKeyEvent(LogicalKeyboardKey.equal);
    }
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(find.text('250%'), findsOneWidget);
    await within('第一行');
    await within('很长的一行内容并带有换行符\n' * 30 + '最后');
    await t.pump(const Duration(milliseconds: 400));
    expect(t.takeException(), isNull);
  });

  test('代码语言随正文保存，高亮保留每一个字符和换行', () async {
    const source = 'def greet(name):\r\n    return "你好"  # 😊\n';
    expect(detectCode(source), 'python');
    for (final dark in [true, false]) {
      final span = codeSpan(source, 'auto', dark);
      final colors = <Color>{};
      span.visitChildren((child) {
        if (child.style?.color case final color?) colors.add(color);
        return true;
      });
      expect(span.toPlainText(), source);
      expect(colors.length, greaterThan(1));
    }
    final dir = await Directory.systemTemp.createTemp('fac-code-');
    addTearDown(() => dir.delete(recursive: true));
    final store = NoteStore(dir);
    await store.save(
      Note.blank().change(
        text: source,
        format: NoteFormat.code,
        language: 'python',
      ),
    );
    final saved = (await store.load()).notes.single;
    expect(saved.format, NoteFormat.code);
    expect(saved.language, 'python');
    expect(saved.text, source);
  });

  testWidgets('代码模式手动选择语言后可继续键盘输入和自动保存', (t) async {
    final store = _Memory();
    await open(t, store);
    for (final choice in [('笔记格式', '代码'), ('代码语言', 'Dart')]) {
      await t.tap(find.byTooltip(choice.$1));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(InkWell, choice.$2).last);
      await t.pumpAndSettle();
    }
    final field = t.widget<TextField>(editor());
    expect(field.focusNode!.hasFocus, isTrue);
    const source = 'void main() {}';
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: source,
        selection: TextSelection.collapsed(offset: 14),
      ),
    );
    await t.pump(const Duration(milliseconds: 450));
    expect(store.records.values.single.language, 'dart');
    expect(store.records.values.single.text, source);
    expect(t.takeException(), isNull);
  });

  testWidgets('刷新尚未完成时键盘仍可输入、退格、向前删除并保存', (t) async {
    final store = _Memory();
    await open(t, store);
    await t.tap(editor());
    await t.pump();
    store.loading = Completer<void>();
    final refresh = t.state<NotePageState>(find.byType(NotePage)).refresh();
    await t.pump();
    expect(t.widget<TextField>(editor()).readOnly, isFalse);
    expect(t.testTextInput.hasAnyClients, isTrue);
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'abcd',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.backspace);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.delete);
    await t.pump(const Duration(milliseconds: 450));
    store.loading!.complete();
    await refresh;
    await t.pumpAndSettle();
    expect(t.widget<TextField>(editor()).controller!.text, 'ad');
    expect(store.records.values.single.text, 'ad');
  });

  test('输入法提交后才同步多光标，多行粘贴逐行分配', () {
    final controller = TextEditingController(text: 'a\nb');
    final cursors = NoteCursors(controller);
    addTearDown(cursors.dispose);
    addTearDown(controller.dispose);
    cursors.rectangle(1, 3);
    void edit(String text, int pos, {TextRange composing = TextRange.empty}) {
      controller.value = cursors.formatEditUpdate(
        controller.value,
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: pos),
          composing: composing,
        ),
      );
    }

    edit('ani\nb', 3, composing: const TextRange(start: 1, end: 3));
    expect(controller.text, 'ani\nb');
    edit('a你\nb', 2);
    expect(controller.text, 'a你\nb你');
    edit('a你1\n2\nb你', 5);
    expect(controller.text, 'a你1\nb你2');
  });

  for (final mac in [true, false]) {
    testWidgets(
      '多光标点击、跨行拖动、同步输入删除及退出 mac=$mac',
      (t) async {
        final store = _Memory();
        await open(t, store);
        await t.enterText(editor(), 'ab\ncd\nef');
        await t.pump();
        final body = t.widget<TextField>(editor()).controller!;
        final renderer = t
            .state<EditableTextState>(
              find.descendant(
                of: editor(),
                matching: find.byType(EditableText),
              ),
            )
            .renderEditable;
        Offset point(int i) => renderer.localToGlobal(
          renderer.getLocalRectForCaret(TextPosition(offset: i)).center,
        );
        body.selection = const TextSelection.collapsed(offset: 1);
        await t.pump();
        const alt = LogicalKeyboardKey.altLeft;
        await t.sendKeyDownEvent(alt);
        await t.tapAt(point(4), kind: ui.PointerDeviceKind.mouse);
        await t.sendKeyUpEvent(alt);
        await t.pump();
        expect(find.text('2 个光标'), findsOneWidget);
        expect(t.widget<TextField>(editor()).focusNode!.hasFocus, isTrue);
        expect(t.testTextInput.hasAnyClients, isTrue);
        t.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'a😊b\ncd\nef',
            selection: TextSelection.collapsed(offset: 3),
          ),
        );
        await t.pump();
        expect(body.text, 'a😊b\nc😊d\nef');
        await t.sendKeyEvent(LogicalKeyboardKey.backspace);
        await t.pump();
        expect(body.text, 'ab\ncd\nef');
        final mod = mac
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        await t.sendKeyDownEvent(mod);
        await t.sendKeyDownEvent(alt);
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.sendKeyUpEvent(alt);
        await t.sendKeyUpEvent(mod);
        await t.pump();
        expect(find.text('3 个光标'), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pump();
        expect(find.text('3 个光标'), findsNothing);
        await t.sendKeyDownEvent(alt);
        final drag = await t.startGesture(
          point(0),
          kind: ui.PointerDeviceKind.mouse,
        );
        await drag.moveTo(point(7));
        await drag.up();
        await t.sendKeyUpEvent(alt);
        await t.pump();
        expect(find.text('3 个光标'), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.delete);
        await t.pump(const Duration(milliseconds: 450));
        expect(body.text, 'b\nd\nf');
        expect(store.records.values.single.text, body.text);
        await t.tapAt(point(0), kind: ui.PointerDeviceKind.mouse);
        await t.pump();
        expect(find.text('3 个光标'), findsNothing);
        expect(t.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(
        mac ? TargetPlatform.macOS : TargetPlatform.windows,
      ),
    );
  }

  testWidgets(
    '多光标复制、剪切、粘贴与单次撤销不影响其他行',
    (t) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String clip = '';
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clip = call.arguments['text'] as String;
        }
        if (call.method == 'Clipboard.getData') return {'text': clip};
        if (call.method == 'Clipboard.hasStrings') {
          return {'value': clip.isNotEmpty};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final store = _Memory();
      await open(t, store);
      await t.enterText(editor(), 'ax\nby\ncz');
      await t.pump(const Duration(seconds: 1));
      final body = t.widget<TextField>(editor()).controller!;
      final cursors = t
          .widget<NoteCursorLayer>(find.byType(NoteCursorLayer))
          .cursors;
      cursors.rectangle(0, 7);
      await t.pump();
      Future<void> command(LogicalKeyboardKey key) async {
        const modifier = LogicalKeyboardKey.controlLeft;
        await t.sendKeyDownEvent(modifier);
        await t.sendKeyEvent(key);
        await t.sendKeyUpEvent(modifier);
        await t.pump(const Duration(seconds: 1));
        await t.pump();
      }

      await command(LogicalKeyboardKey.keyC);
      expect(clip, 'a\nb\nc');
      await command(LogicalKeyboardKey.keyX);
      expect(body.text, 'x\ny\nz');
      clip = 'A\nB\nC';
      await command(LogicalKeyboardKey.keyV);
      expect(body.text, 'Ax\nBy\nCz');
      await command(LogicalKeyboardKey.keyZ);
      expect(body.text, 'x\ny\nz');
      expect(t.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('编辑、对照、自动保存、搜索、撤销整理、多笔记与回收站', (t) async {
    final store = _Memory();
    await open(t, store);
    await t.enterText(editor(), mixed);
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    expect(store.records.values.single.text, mixed);
    final controller = t.widget<TextField>(editor()).controller!;
    final rich = controller.buildTextSpan(
      context: t.element(editor()),
      withComposing: false,
    );
    expect(rich.toPlainText(), mixed);
    expect(find.text(formatNote(mixed)), findsOneWidget);
    await t.tap(find.text('整理 JSON'));
    await t.pumpAndSettle();
    expect(controller.text, formatNote(mixed));
    await t.tap(find.byTooltip('撤销整理'));
    await t.pumpAndSettle();
    expect(controller.text, mixed);
    await t.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '搜索标题或正文',
      ),
      'large',
    );
    await t.pump();
    await t.tap(find.byTooltip('下一处'));
    await t.pumpAndSettle();
    expect(controller.selection.textInside(controller.text), 'large');
    await t.tap(find.text('新建'));
    await t.pumpAndSettle();
    await t.enterText(editor(), '新内容');
    await t.pump(const Duration(milliseconds: 400));
    await t.pumpAndSettle();
    expect(
      store.records.values.map((n) => n.text),
      unorderedEquals([mixed, '新内容']),
    );
    await t.tap(find.byTooltip('移入回收站').first);
    await t.pumpAndSettle();
    expect(store.records.values.where((n) => n.deleted), hasLength(1));
    await t.tap(find.byTooltip('回收站'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('恢复笔记'));
    await t.pumpAndSettle();
    expect(store.records.values.where((n) => n.deleted), isEmpty);
    expect(t.takeException(), isNull);
  });
  testWidgets('窄窗口连续编辑，保存中再次修改、磁盘失败、重试与立即保存', (t) async {
    final store = _Memory()..wait = Completer<void>();
    await open(t, store, small: true);
    await t.enterText(editor(), 'first');
    await t.pump(const Duration(milliseconds: 350));
    await t.enterText(editor(), 'second');
    store.wait!.complete();
    await t.pumpAndSettle();
    expect(store.records.values.single.text, 'second');
    store.fail = true;
    await t.enterText(editor(), 'third');
    final state = t.state<NotePageState>(find.byType(NotePage));
    expect(await state.flush(), false);
    await t.pump();
    expect(find.textContaining('保存失败'), findsOneWidget);
    store.fail = false;
    expect(await state.flush(), true);
    expect(store.records.values.single.text, 'third');
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('生成图片'));
    await t.pumpAndSettle();
    expect(find.text('保存 PNG'), findsOneWidget);
    await t.drag(find.byType(Slider), const Offset(-40, 0));
    await t.pumpAndSettle();
    expect(find.text('宽度 960 px'), findsNothing);
    await t.tap(find.byTooltip('关闭'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });
  testWidgets('小分屏切换时立即保存未到防抖时间的正文，恢复笔记可正常搜索', (t) async {
    final store = _Memory();
    final key = GlobalKey<NotePageState>();
    Future<void> render(Axis axis, bool active) async {
      await t.pumpWidget(
        MaterialApp(
          theme: ShellTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 650,
              height: 370,
              child: PanelWorkspace(
                pages: {
                  ConsolePanel.notes: NotePage(
                    key: key,
                    active: active,
                    store: store,
                  ),
                  ConsolePanel.logs: const SizedBox(),
                },
                active: active ? ConsolePanel.notes : ConsolePanel.logs,
                first: ConsolePanel.logs,
                second: active ? ConsolePanel.notes : null,
                axis: axis,
                onSelect: (_) {},
                onReplace: (_, _) {},
                onClose: (_) {},
                onOpen: (_) {},
              ),
            ),
          ),
        ),
      );
      await t.pump();
    }

    await render(Axis.vertical, true);
    await t.enterText(editor(), '新内容');
    await render(Axis.vertical, false);
    expect(store.records.values.single.text, '新内容');
    await render(Axis.horizontal, true);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(editor()).controller!.text, '新内容');
    expect(t.widget<TextField>(editor()).focusNode!.hasFocus, isTrue);
    expect(t.testTextInput.hasAnyClients, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.backspace);
    await t.pump();
    expect(t.widget<TextField>(editor()).controller!.text, '新内');
    await t.tap(find.byTooltip('搜索笔记'));
    await t.pumpAndSettle();
    expect(find.text('搜索标题或正文'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('页面销毁前保存未落盘正文，冲突后点开原稿读取磁盘版本', (t) async {
    final store = _Memory();
    await open(t, store);
    await t.enterText(editor(), '本窗口');
    await t.pumpWidget(const SizedBox());
    await t.pump();
    expect(store.records.values.single.text, '本窗口');

    await open(t, store);
    final title = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '未命名笔记',
    );
    await t.enterText(title, '原稿');
    expect(await t.state<NotePageState>(find.byType(NotePage)).flush(), isTrue);
    final id = store.records.values.single.id;
    store.records[id] = Note(
      id: id,
      title: '原稿',
      text: '另一窗口',
      revision: store.records[id]!.revision + 1,
    );
    await t.enterText(editor(), '本窗口再改');
    expect(await t.state<NotePageState>(find.byType(NotePage)).flush(), isTrue);
    await t.pumpAndSettle();
    expect(find.textContaining('冲突副本'), findsWidgets);
    await t.tap(find.text('原稿'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(editor()).controller!.text, '另一窗口');

    final locked = t.state<NotePageState>(find.byType(NotePage));
    expect(await locked.flushAndLock(), isTrue);
    await t.pump();
    expect(t.widget<TextField>(editor()).readOnly, isTrue);
    locked.unlock();
    await t.pump();
    expect(t.widget<TextField>(editor()).readOnly, isFalse);
    expect(t.takeException(), isNull);
  });

  testWidgets('冲突副本重读原稿期间继续输入也能保存', (t) async {
    final store = _Memory();
    await open(t, store);
    final state = t.state<NotePageState>(find.byType(NotePage));
    await t.enterText(editor(), '初稿');
    await state.flush();
    final id = store.records.keys.single;
    store.records[id] = Note(id: id, revision: 2, text: '远端');
    store.loading = Completer<void>();
    await t.enterText(editor(), '修改一');
    final saving = state.flush();
    await t.pump();
    await t.enterText(editor(), '修改二');
    store.loading!.complete();
    expect(await saving, isTrue);
    await t.pumpAndSettle();
    expect(
      store.records.values.map((n) => n.text),
      unorderedEquals(['远端', '修改二']),
    );
    expect(t.widget<TextField>(editor()).controller!.text, '修改二');
  });

  testWidgets('保存尚未结束时销毁页面，仍写入保存期间的新正文', (t) async {
    final store = _Memory()..wait = Completer<void>();
    await open(t, store);
    await t.enterText(editor(), 'first');
    await t.pump(const Duration(milliseconds: 350));
    await t.enterText(editor(), 'second');
    await t.pumpWidget(const SizedBox());
    store.wait!.complete();
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    expect(store.records.values.single.text, 'second');
  });

  test('多段 JSON 压缩不改变转义、重复键以及大整数', () {
    const raw =
        r'前 { "k":"a b \" c", "k": 99999999999999999991 }  后 [ 2.00, 1e6 ] {"半截": ';
    expect(
      formatNote(raw, compact: true),
      r'前 {"k":"a b \" c","k":99999999999999999991}  后 [2.00,1e6] {"半截": ',
    );
  });

  test('Markdown 与各代码扩展名识别、中文文件名、内容原样往返', () {
    const src = '  # 示例\r\n中文 😀\n';
    final data = utf8.encode(src);
    final note = importDocument('文档.MD', data);
    expect(note.title, '文档');
    expect(note.format, NoteFormat.markdown);
    expect(note.text, src);
    expect(noteFileName(note, documentExtension(note)), '文档.md');
    for (final entry in noteCodeFiles.entries) {
      final code = importDocument('a.${entry.key}', data);
      expect(code.format, NoteFormat.code);
      expect(code.language, entry.value);
      expect(code.text, src);
      expect(noteCodeFiles[documentExtension(code)], entry.value);
    }
    expect(noteFileName(note.change(title: 'CON'), 'png'), '_CON.png');
  });

  test('搜索匹配跨样式片段和表情，特殊字符保持字面量', () {
    const source = TextSpan(
      children: [
        TextSpan(
          text: '前😀',
          style: TextStyle(color: Colors.blue),
        ),
        TextSpan(text: '[a]后😀[A]'),
      ],
    );
    final findText = NoteSearch('😀[a]');
    final text = source.toPlainText();
    final hits = findText.offsets(text);
    expect(hits, [1, 7]);
    final marked = highlightMatches(source, hits, findText.query.length, true);
    expect(marked.toPlainText(), text);
    expect(findText.replace(text, hits, r'$1').text, r'前$1后$1');
  });

  testWidgets('本篇查找、区分大小写、逐项和全部替换可撤销，不修改其他笔记', (t) async {
    final store = _Memory();
    store.records['a'] = const Note(
      id: 'a',
      title: '当前',
      text: 'Aa aa Aa',
      revision: 1,
      format: NoteFormat.plain,
    );
    store.records['b'] = const Note(
      id: 'b',
      title: '其他',
      text: 'Aa',
      revision: 1,
    );
    await open(t, store);
    Finder field(String hint) => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == hint,
    );
    await t.enterText(field('搜索标题或正文'), 'Aa');
    await t.pump();
    expect(find.text('本篇 0/3'), findsOneWidget);
    await t.tap(find.byTooltip('区分大小写'));
    await t.tap(find.byTooltip('查找与替换'));
    await t.pumpAndSettle();
    expect(find.text('本篇 0/2'), findsOneWidget);
    await t.enterText(field('替换为（留空即删除）'), '新');
    await t.tap(find.text('替换'));
    await t.pumpAndSettle();
    final body = t.widget<TextField>(editor()).controller!;
    expect(body.text, '新 aa Aa');
    expect(body.selection.textInside(body.text), 'Aa');
    await t.tap(find.byTooltip('撤销替换'));
    await t.pumpAndSettle();
    expect(body.text, 'Aa aa Aa');
    await t.tap(find.text('本篇全部替换'));
    await t.pumpAndSettle();
    expect(body.text, '新 aa 新');
    await t.state<NotePageState>(find.byType(NotePage)).flush();
    expect(store.records['a']!.text, '新 aa 新');
    expect(store.records['b']!.text, 'Aa');
    expect(t.takeException(), isNull);
  });

  testWidgets('侧栏可拖动并复位，收起后仍可预览、取消删除、单删和清空', (t) async {
    final store = _Memory();
    store.records['keep'] = const Note(
      id: 'keep',
      title: '正文',
      text: '保留',
      revision: 1,
    );
    for (final title in ['A', 'B', 'C']) {
      store.records[title] = Note(
        id: title,
        title: title,
        text: '已删除$title',
        deleted: true,
        revision: 2,
      );
    }
    await open(t, store);
    final handle = find.byKey(const ValueKey('note-sidebar-divider'));
    final left = t.getTopLeft(editor()).dx;
    await t.drag(handle, const Offset(100, 0));
    await t.pumpAndSettle();
    expect(t.getTopLeft(editor()).dx, greaterThan(left + 45));
    await t.tap(handle);
    await t.pump(const Duration(milliseconds: 80));
    await t.tap(handle);
    await t.pumpAndSettle();
    expect(t.getTopLeft(editor()).dx, closeTo(left, 1));
    await t.tap(find.byTooltip('收起笔记列表'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('回收站'));
    await t.pumpAndSettle();
    await t.tap(find.text('A'));
    await t.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('彻底删除').first);
    await t.pumpAndSettle();
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(store.records, hasLength(4));
    await t.tap(find.byTooltip('彻底删除').first);
    await t.pumpAndSettle();
    await t.tap(find.text('确认删除'));
    await t.pumpAndSettle();
    expect(store.records, hasLength(3));
    await t.enterText(find.byType(TextField).last, 'B');
    await t.pumpAndSettle();
    await t.tap(find.text('清空回收站'));
    await t.pumpAndSettle();
    expect(find.textContaining('全部 2 篇'), findsOneWidget);
    await t.tap(find.text('确认删除'));
    await t.pumpAndSettle();
    expect(store.records.keys, ['keep']);
    expect(find.text('回收站为空'), findsOneWidget);
  });

  testWidgets('历史记录可切换现稿并确认恢复到同一篇', (t) async {
    final store = _Memory();
    store.records['a'] = const Note(id: 'a', text: '现稿内容', revision: 2);
    store.versions = [const Note(id: 'a', text: '旧文内容', revision: 1)];
    await open(t, store);
    await t.tap(find.byTooltip('查看历史版本'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('与现稿对照'));
    await t.pumpAndSettle();
    expect(find.text('旧文内容'), findsWidgets);
    expect(find.text('现稿内容'), findsWidgets);
    expect(find.byTooltip('备份所选版本（含图片）'), findsOneWidget);
    await t.tap(find.byTooltip('退出对照'));
    await t.pumpAndSettle();
    await t.tap(find.text('查看现稿'));
    await t.pumpAndSettle();
    expect(
      t.widget<SelectableText>(find.byType(SelectableText).last).data,
      '现稿内容',
    );
    await t.tap(find.text('返回历史'));
    await t.pumpAndSettle();
    await t.tap(find.text('恢复到本篇'));
    await t.pumpAndSettle();
    await t.tap(find.text('确认恢复'));
    await t.pumpAndSettle();
    expect(store.records.values.single.text, '旧文内容');
    expect(store.versions.first.text, '现稿内容');
  });

  testWidgets('历史版本另存为新笔记，创建副本保留格式，不覆盖现稿', (t) async {
    final store = _Memory();
    store.records['a'] = const Note(
      id: 'a',
      title: '当前',
      text: '现在',
      revision: 2,
    );
    store.versions = [
      const Note(
        id: 'a',
        title: '旧稿',
        text: '之前',
        revision: 1,
        format: NoteFormat.code,
        language: 'dart',
      ),
    ];
    await open(t, store, small: true);
    Future<void> choose(String label) async {
      await t.tap(find.byTooltip('笔记操作'));
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }

    await choose('历史版本');
    await t.tap(find.text('另存为新笔记'));
    await t.pumpAndSettle();
    await choose('创建副本');
    expect(store.records, hasLength(3));
    expect(store.records['a']!.text, '现在');
    expect(
      store.records.values.where(
        (n) =>
            n.text == '之前' &&
            n.language == 'dart' &&
            n.format == NoteFormat.code,
      ),
      hasLength(2),
    );
    expect(t.takeException(), isNull);
  });

  testWidgets('对照拖动、搜索定位长文末尾、选区压缩和长图导出不破坏原文', (t) async {
    final store = _Memory();
    await open(t, store);
    final width = t.getSize(editor()).width;
    await t.drag(
      find.byKey(const ValueKey('note-divider')),
      const Offset(110, 0),
    );
    await t.pumpAndSettle();
    expect(t.getSize(editor()).width, greaterThan(width));
    const fragment = '{ "key": 1 }';
    final prefix = '[ 1, 2 ]\n' * 90;
    await t.enterText(editor(), prefix + fragment);
    await t.pumpAndSettle();
    final field = t.widget<TextField>(editor());
    field.scrollController!.jumpTo(0);
    final search = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '搜索标题或正文',
    );
    await t.enterText(search, fragment);
    await t.pump();
    await t.tap(find.byTooltip('下一处'));
    await t.pumpAndSettle();
    expect(field.scrollController!.offset, greaterThan(0));
    await t.tap(find.byTooltip('压缩 JSON'));
    await t.pumpAndSettle();
    expect(field.controller!.text, '$prefix{"key":1}');
    await t.tap(find.text('生成图片'));
    await t.pumpAndSettle();
    expect(find.text('仅选中内容'), findsOneWidget);
    await t.tap(find.byType(Checkbox).last);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('关闭'));
    await t.pumpAndSettle();
    expect(field.controller!.text, '$prefix{"key":1}');
    expect(t.takeException(), isNull);
  });

  test('含图片备份可跨目录导入，校验失败不落盘，原稿和历史不被覆盖', () async {
    final dir = await Directory.systemTemp.createTemp('note_backup_');
    addTearDown(() => dir.delete(recursive: true));
    final source = NoteStore(Directory.fromUri(dir.uri.resolve('a/')));
    final target = NoteStore(Directory.fromUri(dir.uri.resolve('b/')));
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    final key = await source.addImage(bytes);
    final mark = '![图片](attachment:$key)';
    final note = await source.save(
      Note.blank().change(
        title: '图片',
        text: '$mark\n$mark',
        format: NoteFormat.markdown,
        pinned: true,
      ),
    );
    final backup = await exportNoteBackup(note, source);
    final data = jsonDecode(utf8.decode(backup));
    expect(data['images'], hasLength(1));
    data['images'][key] = 'AA==';
    await expectLater(
      importNoteBackup(utf8.encode(jsonEncode(data)), target),
      throwsFormatException,
    );
    expect(await target.image(key).exists(), isFalse);
    final read = await importNoteBackup(backup, target);
    expect(read.id, isNot(note.id));
    expect(read.revision, 0);
    expect(read.text, note.text);
    expect(read.title, note.title);
    expect(read.format, note.format);
    expect(read.pinned, isTrue);
    expect(await target.image(key).readAsBytes(), bytes);
    expect((await source.load()).notes.single.id, note.id);
    expect((await target.load()).notes, isEmpty);
  });

  testWidgets('窄分屏和暗色模式下查找替换、文件菜单和筛选可访问', (t) async {
    final store = _Memory();
    store.records['a'] = const Note(
      id: 'a',
      title: '第一篇',
      revision: 1,
      text: '文本',
      format: NoteFormat.plain,
    );
    store.records['b'] = const Note(
      id: 'b',
      title: '第二篇',
      revision: 1,
      text: '代码',
      format: NoteFormat.code,
    );
    await open(t, store, small: true);
    for (final w in [
      272,
      294,
      310,
      359,
      360,
      370,
      410,
      465,
      510,
      600,
      651,
      690,
      710,
      800,
    ]) {
      t.view.physicalSize = Size(w.toDouble(), 300);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull, reason: '窗口宽度 $w');
    }
    t.view.physicalSize = const Size(385, 340);
    await t.pumpAndSettle();
    await t.tap(find.text('文件'));
    await t.pumpAndSettle();
    expect(find.text('导入 Markdown、代码或日志'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('搜索笔记'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('排序与筛选'));
    await t.pumpAndSettle();
    final code = find.widgetWithText(CheckedPopupMenuItem<String>, '代码');
    await t.ensureVisible(code);
    await t.tap(code);
    await t.pumpAndSettle();
    expect(find.text('代码 · 1'), findsOneWidget);
    await t.tap(find.byTooltip('查找与替换'));
    await t.pumpAndSettle();
    expect(find.text('本篇全部替换'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('图片以内容存储，PNG 分段编码后可解码，保留长图底部图片', (t) async {
    final ok = await t.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('notes-image');
      final store = NoteStore(dir);
      final rec = ui.PictureRecorder();
      Canvas(rec).drawColor(Colors.red, BlendMode.src);
      final p = rec.endRecording();
      final red = await p.toImage(20, 20);
      final data = (await red.toByteData(
        format: ui.ImageByteFormat.png,
      ))!.buffer.asUint8List();
      red.dispose();
      p.dispose();
      final key = await store.addImage(data);
      expect(await store.addImage(data), key);
      final note = Note.blank().change(
        text: '${"测试文字\n" * 900}![图片](attachment:$key)',
      );
      final sheet = await NotePicture.build(note, store, 320, dark: false);
      final encoded = await sheet.png();
      expect(sheet.height, greaterThan(16384));
      expect(ByteData.sublistView(encoded).getUint32(20), sheet.height);
      final image = await decodeNoteImage(encoded, 320);
      expect(image.height, sheet.height);
      final bytes = await image.toByteData();
      expect(
        bytes!.getUint32(((sheet.height - 30) * 320 + 30) * 4),
        Colors.red.toARGB32() << 8 & 0xffffffff | 255,
      );
      image.dispose();
      sheet.picture.dispose();
      await dir.delete(recursive: true);
      return true;
    });
    expect(ok, true);
  });
}
