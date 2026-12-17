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
import 'package:flutter_app_console/translation_maintenance/dart_translation_collaboration.dart';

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
          if (call.method == 'setPreventClose') return null;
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
      final uri = Uri.parse(
        'http://127.0.0.1:${server.port}/dart-translations',
      );
      final missing = await (await client.getUrl(uri)).close();
      expect(missing.statusCode, HttpStatus.notFound);
      expect(
        await utf8.decoder.bind(missing).join(),
        'translation unavailable',
      );
      server.onDartTranslationRequest = (request) async {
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
      !Platform.isWindows &&
          !AppFeatures.logsOnlyBuild &&
          !AppFeatures.workspaceDisabled,
    );
    expect(AppFeatures.logsOnly, AppFeatures.logsOnlyBuild);
    expect(AppFeatures.collaboration, !AppFeatures.logsOnlyBuild);
    // 设备日志是硬件功能，Windows 发布包传入 WORKSPACE_TOOLS_DISABLED 后仍须可用；
    // 它只随 LOGS_ONLY 关闭，不受工作区工具标志影响。
    expect(AppFeatures.deviceLog, !AppFeatures.logsOnlyBuild);
    // Windows 即使传入协作参数也不能进入协作模式。
    TranslationCollaboratorWindow.configure(['--collaborator=123']);
    expect(TranslationCollaboratorWindow.enabled, AppFeatures.workspaceTools);
    TranslationCollaboratorWindow.session = null;
  });
  testWidgets('log-only shell has no tools pages or navigation', (
    tester,
  ) async {
    // 显式 LOGS_ONLY 仍支持纯日志发行；Windows 默认另开放协作。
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
    expect(find.textContaining('App端日志'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) => [
          'DartTranslationCollaborationPage',
          'TranslationMaintenancePage',
          'PackagingPage',
        ].contains(w.runtimeType.toString()),
      ),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
  testWidgets(
    'restricted workspace exposes collaboration but no project tools',
    (tester) async {
      if (AppFeatures.workspaceTools || !AppFeatures.collaboration) return;
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('fac-shell'),
      ))!;
      late DartTranslationCollaboration session;
      await tester.runAsync(() async {
        session = DartTranslationCollaboration(
          File('${dir.path}/session.json'),
        );
        await session.restore();
      });
      InAppWebViewPlatform.instance = _TestWebPlatform();
      await tester.pumpWidget(
        MaterialApp(
          home: RelayHomePage(
            light: true,
            accent: const Color(0xFF2F7CF6),
            onThemeChanged: (_) {},
            onAccentChanged: (_) {},
            collaboration: session,
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      expect(find.text('翻译维护'), findsNothing);
      expect(find.text('打包上传'), findsNothing);
      expect(find.text('翻译协作'), findsOneWidget);
      expect(find.text('硬件设备串口'), findsOneWidget);
      await tester.tap(find.text('硬件设备串口'));
      await tester.pump();
      expect(find.text('● 硬件设备串口'), findsOneWidget);
      final invitation = session.onInvite!({
        'name': 'Tester',
        'address': '127.0.0.1',
        'projectName': 'Demo',
        'branch': 'main',
        'editable': true,
      });
      await tester.pump();
      expect(find.text('翻译协作邀请'), findsOneWidget);
      await tester.tap(find.text('接受'));
      await tester.pump();
      expect(await invitation, isTrue);
      expect(find.text('● 硬件设备串口'), findsNothing);
      expect(find.text('● 翻译协作'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == 'DartTranslationCollaborationPage',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await dir.delete(recursive: true);
      });
    },
  );
}
