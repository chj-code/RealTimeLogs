import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/translation/translation_directory_access.dart';
import 'package:flutter_app_console/translation/translation_git_branch.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_app_console/translation/translation_checkpoint.dart';
import 'package:flutter_app_console/translation/reference_search.dart';
import 'package:flutter_app_console/translation/reference_scanner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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
    final refs = await ReferenceScanner(
      dir.path,
    ).scanReferences('account.title');
    expect(refs.length, 1);
    expect(refs.single['line'], 1);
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
    );
    search.cancel();
    expect(await result, isEmpty);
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
  test('参数模块多层访问换行后仍可定位代码引用', () async {
    final root = await Directory.systemTemp.createTemp('l10n-refs');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/lib/page.dart');
    await file.parent.create();
    await file.writeAsString(
      'void f() {\n print(L10n.parameters.material\n .common.spoolCount(1));\n}',
    );
    final refs = await ReferenceScanner(
      root.path,
    ).scanReferences('parameters.material.common.spoolCount');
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
    final refs = await ReferenceScanner(
      root.path,
    ).scanReferences('account.title');
    expect(refs, hasLength(1));
    expect(refs.single['line'], 5);
    final code = refs.single['code'] as String;
    expect(code, contains('Text('));
    expect(code, contains('L10n.account.title'));
    expect(code, contains('maxLines: 1'));
    expect(code, isNot(contains('AppBar(')));
    expect(code, isNot(contains('actions:')));
  });
  test('两层 Key 引用搜索兼容空格与换行', () async {
    final root = await Directory.systemTemp.createTemp('short-l10n-');
    try {
      final page = File('${root.path}/lib/page.dart');
      await page.parent.create(recursive: true);
      await page.writeAsString('final text = L10n.power\n .disablingAutoOff;');
      final found = await ReferenceScanner(
        root.path,
      ).scanReferences('power.disablingAutoOff');
      expect(found, isNotEmpty);
      expect(found.first['file'], 'lib/page.dart');
    } finally {
      await root.delete(recursive: true);
    }
  });
}
