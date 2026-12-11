import 'dart:convert';
import 'package:flutter_app_console/translation/translation_sync_state.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';

void main() {
  test('参数模块多层访问换行后仍可定位代码引用', () async {
    final root = await Directory.systemTemp.createTemp('l10n-refs');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/lib/page.dart');
    await file.parent.create();
    await file.writeAsString(
      'void f() {\n print(L10n.parameters.material\n .common.spoolCount(1));\n}',
    );
    final refs = await TranslationProject(
      root.path,
    ).scanReferences('parameters.material.common.spoolCount', null);
    expect(refs, hasLength(1));
    expect(refs.single['line'], 2);
  });

  test('代码引用优先截取所在 Widget 调用整段', () async {
    final root = await Directory.systemTemp.createTemp('l10n-refs-widget');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/lib/page.dart');
    await file.parent.create();
    await file.writeAsString('''
class Page extends StatelessWidget {
  Widget build(BuildContext context) {
    return AppBar(
      title: Text(
        L10n.account.title,
        maxLines: 1,
      ),
      actions: const [],
    );
  }
}
''');
    final refs = await TranslationProject(
      root.path,
    ).scanReferences('account.title', null);
    expect(refs, hasLength(1));
    expect(refs.single['line'], 5);
    final code = refs.single['code'] as String;
    expect(code, contains('Text('));
    expect(code, contains('L10n.account.title'));
    expect(code, contains('maxLines: 1'));
    expect(code, isNot(contains('AppBar(')));
    expect(code, isNot(contains('actions:')));
  });

  test('原生位置参数无需定义，数量不一致或混用拒绝保存', () {
    TranslationSnapshot source(String zh, String en) => TranslationSnapshot(
      name: 'app',
      branch: 'dev',
      entries: {
        'account.title': {'zh': zh, 'en': en},
      },
      pages: {},
      reviews: {},
    );
    expect(
      () => TranslationProject.validate(source('%s / %s', '%s of %s')),
      returnsNormally,
    );
    expect(
      () => TranslationProject.validate(source('%s / %s', '%s')),
      throwsFormatException,
    );
    expect(
      () => TranslationProject.validate(source('%s @name', '%s @name')),
      throwsFormatException,
    );
  });
  test('拆分生成结果读取实际 part，子文件修改或丢失不会假装同步', () async {
    final root = await Directory.systemTemp.createTemp('translation-parts');
    addTearDown(() => root.delete(recursive: true));
    final project = TranslationProject(root.path);
    final main = project.file('lib/lang/generated/l10n.dart');
    await main.parent.create(recursive: true);
    await main.writeAsString('''part 'account.dart';
const generatedTranslations = <String, Map<String, String>>{
 'zh_CN': {
  ..._AccountZh,
 },
 'en_US': {
  ..._AccountEn,
 },
};
''');
    final part = project.file('lib/lang/generated/account.dart');
    await part.writeAsString('''part of 'l10n.dart';
String title(Object arg1) { return "account.title".trArgs([arg1.toString()]); }
const _AccountZh = <String, String>{
 "account.title": "你好%s",
};
const _AccountEn = <String, String>{
 "account.title": "Hello %s",
};
''');
    final snapshot = TranslationSnapshot(
      name: 'app',
      branch: 'dev',
      entries: {
        'account.title': {'zh': '你好%s', 'en': 'Hello %s'},
      },
      pages: {},
      reviews: {},
    );
    final state = TranslationSyncState()
      ..readGenerated(await TranslationSyncState.readSource(project));
    expect(state.changes(snapshot), isEmpty);
    await part.writeAsString(
      (await part.readAsString()).replaceAll('Hello %s', 'Changed %s'),
    );
    state.readGenerated(await TranslationSyncState.readSource(project));
    expect(state.changes(snapshot), ['account.title']);
    await part.delete();
    await state.load(project);
    expect(state.translations, isNull);
    expect(state.changes(snapshot), ['account.title']);
  });

  test('格式化后的长译文、getter与参数换行仍正确核对同步状态', () {
    final source = TranslationSnapshot(
      name: 'app',
      branch: 'dev',
      entries: {
        'account.title': {'zh': '标题', 'en': 'Title', 'legacyKey': '标题'},
        'account.version': {
          'zh': '版本@version',
          'en': 'Version @version',
          'parameters': {
            'version': {'type': 'String'},
          },
        },
      },
      pages: {},
      reviews: {},
    );
    const code = r'''
String get title =>
  "account.title".tr;
String version({
 required String version,
}) {
 return "account.version".trParams({'version': version});
}
const generatedTranslations = <String, Map<String, String>>{
 'zh_CN': {
  "account.title":
      "标题",
  "标题": "标题",
  "account.version": "版本@version",
 },
 'en_US': {
  "account.title": "Title",
  "标题": "Title",
  "account.version":
    "Version @version",
 },
};
''';
    final state = TranslationSyncState()..readGenerated(code);
    expect(state.translations, isNotNull);
    expect(state.changes(source), isEmpty);
    state.readGenerated(code.replaceFirst('"account.title":', 'invalid:'));
    expect(state.translations, isNull);
  });

  test('分组源展开为完整 Key，保存后保留分组和空英文', () async {
    final root = await Directory.systemTemp.createTemp('translation-groups');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/localization/account.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'account.settings': {
          'title': {'zh': '设置', 'en': '', 'legacyKey': '设置'},
        },
        'account.about.title': {'zh': '关于', 'en': 'About'},
      }),
    );
    final project = TranslationProject(root.path);
    final snapshot = await project.load();
    expect(snapshot.entries.keys, [
      'account.settings.title',
      'account.about.title',
    ]);
    snapshot.entries['account.settings.title']['zh'] = '新设置';
    await project.save(snapshot);
    final grouped = jsonDecode(await file.readAsString());
    expect(grouped['account.settings']['title']['en'], '');
    expect(grouped['account.settings']['title']['zh'], '新设置');
    expect((await project.load()).entries, snapshot.entries);
  });
  test('混合格式展开后重复 Key 拒绝加载', () async {
    final root = await Directory.systemTemp.createTemp(
      'translation-duplicates',
    );
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/localization/account.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'account.settings': {
          'title': {'zh': '一', 'en': 'One'},
        },
        'account.settings.title': {'zh': '二', 'en': 'Two'},
      }),
    );
    await expectLater(
      TranslationProject(root.path).load(),
      throwsFormatException,
    );
  });
}
