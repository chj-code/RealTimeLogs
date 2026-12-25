import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/tools/hash_service.dart';
import 'package:flutter_app_console/tools/text_file.dart';
import 'package:flutter_app_console/tools/tools_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/tools/tools_page.dart';
import 'package:flutter_test/flutter_test.dart';

class _MenuStore extends ToolsStore {
  final data = <String, dynamic>{
    'recent': ['diff', 'json'],
  };
  @override
  Future<Map<String, dynamic>> read() async => Map.of(data);
  @override
  Future<void> update(Map<String, dynamic> patch) async {
    data.addAll(patch);
  }
}

void main() {
  testWidgets('窄分屏工具菜单支持收藏、取消和最近使用', (tester) async {
    final store = _MenuStore();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 290,
            child: ToolsPage(
              active: true,
              store: store,
              notes: (_) => const SizedBox(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> menu() async {
      await tester.tap(find.byTooltip('收藏与最近使用'));
      await tester.pumpAndSettle();
    }

    await menu();
    expect(find.text('最近使用'), findsOneWidget);
    expect(find.text('文本对比'), findsOneWidget);
    await tester.tap(find.text('收藏 · 记事本'));
    await tester.pumpAndSettle();
    expect(store.data['favorites'], ['notes']);
    await menu();
    await tester.tap(find.text('取消收藏 · 记事本'));
    await tester.pumpAndSettle();
    expect(store.data['favorites'], isEmpty);
  });

  test('hashText 计算摘要与 HMAC', () {
    final plain = hashText('abc');
    expect(plain['md5'], '900150983cd24fb0d6963f7d28e17f72');
    expect(plain['sha1'], 'a9993e364706816aba3e25717850c26c9cd0d89d');
    expect(
      plain['sha256'],
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(plain.keys, hashAlgorithms);
    expect(
      hashText('abc', key: '')['sha256'],
      'fd7adb152c05ef80dccf50a1fa4c05d5a3ec6da95575fc312ae7c5d091836351',
    );
    expect(
      hashText(
        'The quick brown fox jumps over the lazy dog',
        key: 'key',
      )['sha256'],
      'f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8',
    );
  });

  test('hashFile 与 hashText 结果一致', () async {
    final dir = await Directory.systemTemp.createTemp('tools_hash');
    addTearDown(() => dir.delete(recursive: true));
    final text = '中文 line\n' * 50000;
    final file = File('${dir.path}/a.txt')..writeAsStringSync(text);
    expect(await hashFile(file.path), hashText(text));
    expect(await hashFile(file.path, key: '测试'), hashText(text, key: '测试'));
  });

  test('decodeText 识别 BOM', () {
    expect(decodeText([0xEF, 0xBB, 0xBF, ...utf8.encode('中a')]), '中a');
    expect(decodeText([0xFF, 0xFE, 0x2D, 0x4E, 0x61, 0x00]), '中a');
    expect(decodeText([0xFE, 0xFF, 0x4E, 0x2D, 0x00, 0x61]), '中a');
    expect(() => decodeText([0xFF, 0xFE, 0x61]), throwsFormatException);
    expect(decodeText([0x61, 0xFF, 0x62]), 'a\uFFFDb');
  });

  test('ToolsStore 读写与合并', () async {
    final dir = await Directory.systemTemp.createTemp('tools_store');
    addTearDown(() => dir.delete(recursive: true));
    final store = ToolsStore(File('${dir.path}/sub/state.json'));
    expect(await store.read(), isEmpty);
    await store.write({
      'tool': 'json',
      'web': {'a': 1},
    });
    await store.update({'tool': 'diff'});
    expect(await store.read(), {
      'tool': 'diff',
      'web': {'a': 1},
    });
    await Future.wait([
      store.update({
        'web': {'draft': '未完成'},
      }),
      store.update({'tool': 'time'}),
    ]);
    expect(await store.read(), {
      'tool': 'time',
      'web': {'draft': '未完成'},
    });
    await store.update({
      'web': {
        'fields': {'textIn': '原有内容', 'diffA': 'a'},
      },
    });
    await store.update({
      'web': {
        'fields': {'diffA': 'b'},
        'skipped': ['textIn'],
      },
    });
    expect((await store.read())['web'], {
      'fields': {'textIn': '原有内容', 'diffA': 'b'},
    });
    await store.update({
      'web': {
        'fields': {'textIn': ''},
        'skipped': [],
      },
    });
    expect((await store.read())['web']['fields']['textIn'], '');
    await expectLater(
      store.write({'big': 'x' * (ToolsStore.maxBytes + 1)}),
      throwsStateError,
    );
    File(store.file.path).writeAsStringSync('{broken');
    expect(await store.read(), isEmpty);
  });
}
