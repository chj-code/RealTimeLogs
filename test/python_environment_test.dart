import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/translation/translation_python.dart';
import 'package:flutter_app_console/ui/python_environment_button.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late PythonEnvironment env;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('python environment ');
    env = PythonEnvironment(dir);
  });
  tearDown(() => dir.delete(recursive: true));
  test('unset and conflicting paths require a choice', () async {
    await env.load();
    expect(env.version, isEmpty);
    for (final name in ['packaging', 'translation_preferences']) {
      await File(
        '${dir.path}/$name.json',
      ).writeAsString(jsonEncode({'python': '/$name/python'}));
    }
    await env.load();
    expect(env.version, isEmpty);
    expect(env.error, contains('不同'));
  });
  test(
    'migrate explicit path, persist, reject invalid replacement and detect missing Python',
    () async {
      final py = (await TranslationPython.command('python3')).first;
      final old = File('${dir.path}/packaging.json');
      await old.writeAsString(jsonEncode({'python': py}));
      await env.load();
      expect(env.version, matches(RegExp(r'^\d+\.\d+\.\d+$')));
      await old.delete();
      final next = PythonEnvironment(dir);
      await next.load();
      expect(next.path, py);
      await expectLater(next.save('/missing/python'), throwsStateError);
      expect(next.path, py);
      await File(
        '${dir.path}/python.json',
      ).writeAsString('{"python":"/missing/python"}');
      await next.load();
      expect(next.version, isEmpty);
      expect(next.error, isNotEmpty);
      await expectLater(next.command(), throwsStateError);
    },
  );
  test(
    'save pins the resolved interpreter and UTF-8 flags across restarts',
    () async {
      await env.save('python3');
      final restored = PythonEnvironment(dir);
      await restored.load();
      expect(await restored.command(), [env.path, '-X', 'utf8']);
      expect(restored.version, env.version);
      expect(File(env.path).existsSync(), isTrue);
    },
  );
  test('失效路径不启动子进程，保留重新选择入口', () async {
    final missing = File.fromUri(dir.uri.resolve('missing-python'));
    await File.fromUri(
      dir.uri.resolve('python.json'),
    ).writeAsString(jsonEncode({'python': missing.path}));
    await env.load();
    expect(env.path, missing.path);
    expect(env.version, isEmpty);
    expect(env.error, contains('文件不存在'));
    expect(env.error, isNot(contains('ProcessException')));
    await expectLater(env.command(), throwsStateError);
    if (!Platform.isWindows) {
      await missing.writeAsString('not executable');
      await env.refresh();
      expect(env.error, contains('没有执行权限'));
    }
  });

  testWidgets('title shows configuration entry and opens picker dialog', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PythonEnvironmentButton(environment: env)),
      ),
    );
    await tester.tap(find.text('配置 Python 环境'));
    await tester.pumpAndSettle();
    expect(find.text('自动查找'), findsOneWidget);
    expect(find.text('验证并保存'), findsOneWidget);
  });
}
