import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/translation/translation_directory_access.dart';
import 'package:flutter_app_console/translation/translation_python.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_project.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Python 目录授权与项目选择隔离，取消不返回目录，恢复使用持久授权', () async {
    const channel = MethodChannel('flutter_app_console/translation_directory');
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return call.method == 'restorePython' ? '/chosen/python' : null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    expect(await TranslationDirectoryAccess().authorizePython(), isNull);
    expect(
      await TranslationDirectoryAccess().restorePython(),
      '/chosen/python',
    );
    expect(calls, ['authorizePython', 'restorePython']);
  }, skip: !Platform.isMacOS);

  test('显式无效解释器不静默回退到系统 Python', () async {
    await expectLater(
      TranslationPython.command('/missing/python3.15'),
      throwsA(predicate((e) => '$e'.contains('/missing/python3.15'))),
    );
  });
  test('脚本执行中推送输出并可从脚本目录导入本地模块', () async {
    final root = await Directory.systemTemp.createTemp('translation-stream');
    addTearDown(() => root.delete(recursive: true));
    final script = File('${root.path}/tool/l10n/cli.py');
    await script.parent.create(recursive: true);
    await File(
      '${script.parent.path}/local_helper.py',
    ).writeAsString('value = "local import OK"');
    await script.writeAsString('''from pathlib import Path
import time
import local_helper
print(local_helper.value)
for _ in range(200):
    if Path('received').exists():
        print('complete')
        break
    time.sleep(.01)
else:
    raise RuntimeError('output was not streamed')
''');
    final output = await TranslationProject(root.path).run(
      'python3',
      'generate',
      onOutput: (text) {
        if (text.contains('local import OK')) {
          File('${root.path}/received').writeAsStringSync('yes');
        }
      },
    );
    expect(output, contains('complete'));
  });
  test('Python 配置随项目偏好保存，重启读取保持原路径', () async {
    final root = await Directory.systemTemp.createTemp('translation-python');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/preferences.json');
    await TranslationPreferences(
      file: file,
    ).save('/project', false, python: '/custom/python3.15');
    expect(
      (await TranslationPreferences(file: file).load())['python'],
      '/custom/python3.15',
    );
  });
  test('脚本导入失败保留运行目录、命令和完整 stderr，并推送实时输出', () async {
    final root = await Directory.systemTemp.createTemp('translation-command');
    addTearDown(() => root.delete(recursive: true));
    final script = File('${root.path}/tool/l10n/cli.py');
    await script.parent.create(recursive: true);
    await script.writeAsString(
      'print("generation started", flush=True)\nimport missing_translation_module_for_test\n',
    );
    final messages = <String>[];
    await expectLater(
      TranslationProject(
        root.path,
      ).run('python3', 'generate', onOutput: messages.add),
      throwsA(
        predicate(
          (e) =>
              '$e'.contains('missing_translation_module_for_test') &&
              '$e'.contains(root.path) &&
              '$e'.contains('退出码：1'),
        ),
      ),
    );
    expect(messages.join(), contains('generation started'));
    expect(messages.join(), contains('ModuleNotFoundError'));
  });
}
