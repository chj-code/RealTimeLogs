import 'dart:io';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/app_features.dart';
import 'package:flutter_app_console/home/relay_home_page.dart';
import 'package:flutter_app_console/translation/translation_collaborator_window.dart';
import 'package:flutter/material.dart';

class _LocalHttpOverrides extends HttpOverrides {}

class _TestWebPlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _TestWebWidget(params);
}

class _TestWebWidget extends PlatformInAppWebViewWidget {
  _TestWebWidget(super.params) : super.implementation();
  @override
  Widget build(BuildContext context) => const SizedBox();
  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();
  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const windowChannel = MethodChannel('window_manager');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          if (call.method == 'isMaximized') return false;
          throw UnsupportedError('Unexpected window call: ${call.method}');
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, null);
    TranslationCollaboratorWindow.session = null;
  });
  test('window initialization has a native channel substitute', () async {
    expect(await windowManager.isMaximized(), false);
  });
  test(
    'unmounted translations return 404; mounted handler still works',
    () async {
      final server = RelayServer(loadViewer: () async => 'viewer');
      addTearDown(server.dispose);
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      final client = HttpOverrides.runWithHttpOverrides(
        () => HttpClient(),
        _LocalHttpOverrides(),
      );
      addTearDown(() => client.close(force: true));
      final uri = Uri.parse('http://127.0.0.1:${server.port}/translations');
      final missing = await (await client.getUrl(uri)).close();
      expect(missing.statusCode, HttpStatus.notFound);
      expect(
        await utf8.decoder.bind(missing).join(),
        'translation unavailable',
      );
      server.onTranslationRequest = (request) async {
        request.response.write('collaboration handler');
        await request.response.close();
      };
      final available = await (await client.getUrl(uri)).close();
      expect(available.statusCode, HttpStatus.ok);
      expect(
        await utf8.decoder.bind(available).join(),
        'collaboration handler',
      );
    },
  );
  test('platform and build flag determine tools access', () {
    expect(
      AppFeatures.workspaceTools,
      !Platform.isWindows && !AppFeatures.logsOnlyBuild,
    );
    expect(AppFeatures.logsOnly, !AppFeatures.workspaceTools);
    // Windows 即使传入协作参数也不能进入协作模式。
    TranslationCollaboratorWindow.configure(['--collaborator=123']);
    expect(TranslationCollaboratorWindow.enabled, AppFeatures.workspaceTools);
    TranslationCollaboratorWindow.session = null;
  });
  testWidgets('log-only shell has no tools pages or navigation', (
    tester,
  ) async {
    // Windows 运行时始终日志专用；其它平台仅在 LOGS_ONLY 构建下覆盖此用例。
    if (!AppFeatures.logsOnly) return;
    InAppWebViewPlatform.instance = _TestWebPlatform();
    await tester.pumpWidget(
      MaterialApp(
        home: RelayHomePage(
          light: true,
          accent: const Color(0xFF2F7CF6),
          onThemeChanged: (_) {},
          onAccentChanged: (_) {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text('翻译维护'), findsNothing);
    expect(find.text('打包上传'), findsNothing);
    expect(find.text('翻译协作'), findsNothing);
    expect(find.textContaining('日志工作台'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => [
          'TranslationPage',
          'TranslationMaintenancePage',
          'PackagingPage',
        ].contains(w.runtimeType.toString()),
      ),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
