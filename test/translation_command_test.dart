import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/translation/translation_directory_access.dart';
import 'package:flutter_app_console/translation/translation_python.dart';
import 'package:flutter_app_console/translation/translation_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
