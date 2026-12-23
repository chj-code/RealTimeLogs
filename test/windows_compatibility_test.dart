import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation/translation_python.dart';
import 'package:flutter_app_console/webview/web_view_runtime_gate.dart';

void main() {
  test('Python output stays UTF-8 even with a legacy host encoding', () async {
    final command = await TranslationPython.command('python3');
    final result = await Process.run(
      command.first,
      [...command.skip(1), '-c', 'print("中文😀")'],
      environment: {
        'PYTHONIOENCODING': 'gbk',
        ...TranslationPython.environment,
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect('${result.stdout}'.trim(), '中文😀');
  });

  testWidgets('missing runtime gates page, install and retry recover', (
    tester,
  ) async {
    var built = 0;
    var installs = 0;
    String? error = '未检测到 WebView2 Runtime';
    await tester.pumpWidget(
      MaterialApp(
        home: WebViewRuntimeGate(
          initialError: error,
          retry: () async => error,
          install: () async {
            installs++;
          },
          builder: (_) {
            built++;
            return const Text('业务页面');
          },
        ),
      ),
    );
    expect(built, 0);
    expect(find.text('调试工具 · 运行环境'), findsOneWidget);
    await tester.tap(find.text('打开官方下载页'));
    await tester.pumpAndSettle();
    expect(installs, 1);
    await tester.tap(find.text('安装完成，重新检测'));
    await tester.pumpAndSettle();
    expect(built, 0);
    error = null;
    await tester.tap(find.text('安装完成，重新检测'));
    await tester.pumpAndSettle();
    expect(find.text('业务页面'), findsOneWidget);
  });

  testWidgets('installer launch failure stays visible and allows retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: WebViewRuntimeGate(
          initialError: '初始化失败',
          retry: () async => '初始化失败',
          install: () async => throw StateError('无法打开浏览器'),
          builder: (_) => const Text('业务页面'),
        ),
      ),
    );
    await tester.tap(find.text('打开官方下载页'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法打开浏览器'), findsOneWidget);
    expect(find.text('业务页面'), findsNothing);
  });
}
