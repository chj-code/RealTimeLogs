import 'dart:async' show Completer;
import 'dart:io';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/app_features.dart';
import 'package:flutter_app_console/net_tools/network_history.dart';
import 'package:flutter_app_console/home/relay_home_page.dart';
import 'package:flutter_app_console/home/panel_window.dart';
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
  test('独立窗口只接受当前发行版提供的功能', () {
    for (final panel in ConsolePanel.values) {
      expect(
        ConsolePanel.fromArguments(['--console-panel=${panel.name}']),
        panel.enabled ? panel : null,
      );
    }
    expect(ConsolePanel.fromArguments(['--console-panel=unknown']), isNull);
    expect(ConsolePanel.fromArguments([]), isNull);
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
  test('检测历史支持带空格和中文的路径，更新后可跨会话读取', () async {
    final dir = await Directory.systemTemp.createTemp('FAC 网络检测 ');
    addTearDown(() => dir.delete(recursive: true));
    final history = NetworkHistory(folder: dir);
    final run = HistoryRun();
    await history.save('Ping', '开始', run: run, finished: false);
    await history.save('Ping', '完成', run: run);
    expect(history.error, isNull);
    history.dispose();
    final restored = NetworkHistory(folder: dir);
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.entries.single.text, '完成');
    final json = HistoryExchange.encode(restored.entries, json: true);
    expect(HistoryExchange.decode(json).single.tool, 'Ping');
  });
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
    expect(AppFeatures.netTools, !AppFeatures.logsOnlyBuild);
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
    expect(find.text('网络工具'), findsNothing);
    expect(find.text('协议调试'), findsNothing);
    expect(find.textContaining('App端日志'), findsOneWidget);
    expect(find.byTooltip('分屏布局'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) => [
          'DartTranslationCollaborationPage',
          'TranslationMaintenancePage',
          'PackagingPage',
          'ProtocolToolsPage',
        ].contains(w.runtimeType.toString()),
      ),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
  testWidgets('分屏切换、拖动与状态保留遵守平台功能配置', (tester) async {
    if (!AppFeatures.collaboration) return;
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('fac-shell'),
    ))!;
    late DartTranslationCollaboration session;
    var launch = Completer<bool>();
    final requested = <ConsolePanel>[];
    await tester.runAsync(() async {
      session = DartTranslationCollaboration(File('${dir.path}/session.json'));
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
          openPanelWindow: (panel) {
            requested.add(panel);
            return launch.future;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    final projectTabs = AppFeatures.workspaceTools
        ? findsOneWidget
        : findsNothing;
    expect(find.text('翻译维护'), projectTabs);
    expect(find.text('打包上传'), projectTabs);
    expect(find.text('翻译协作'), findsOneWidget);
    expect(find.text('硬件设备'), findsOneWidget);
    expect(
      tester.getCenter(find.text('硬件设备')).dx,
      lessThan(tester.getCenter(find.text('协议调试')).dx),
    );
    expect(
      tester.getCenter(find.text('协议调试')).dx,
      lessThan(tester.getCenter(find.text('网络工具')).dx),
    );
    expect(find.byTooltip('独立窗口打开当前功能'), findsOneWidget);
    Future<void> layout(String choice) async {
      await tester.tap(find.byTooltip('分屏布局'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text(choice));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    final divider = find.byKey(const ValueKey('workspace-divider'));
    final logs = find.byTooltip('独立打开App端日志');
    final device = find.byTooltip('独立打开硬件设备');
    await layout('左右分屏');
    expect(find.byTooltip('关闭此分屏'), findsNWidgets(2));
    expect(tester.getCenter(logs).dx, lessThan(tester.getCenter(device).dx));
    final startButton = find.byTooltip('开启连接服务');
    expect(
      tester.getCenter(startButton).dy -
          tester.getCenter(find.byTooltip('展开侧栏')).dy,
      inInclusiveRange(1, 100),
    );
    expect(
      tester.getCenter(find.byTooltip('返回上一页')).dy -
          tester.getCenter(startButton).dy,
      greaterThan(100),
    );
    final startX = tester.getCenter(divider).dx;
    await tester.drag(divider, const Offset(75, 0));
    await tester.pump();
    expect(tester.getCenter(divider).dx, greaterThan(startX));
    await layout('上下分屏');
    expect(tester.getCenter(logs).dy, lessThan(tester.getCenter(device).dy));
    expect(find.byTooltip('展开侧栏'), findsOneWidget);
    await tester.tap(find.byTooltip('展开侧栏'));
    await tester.pump();
    expect(find.byTooltip('折叠侧栏'), findsOneWidget);
    final startY = tester.getCenter(divider).dy;
    await tester.drag(divider, const Offset(0, -75));
    await tester.pump();
    expect(tester.getCenter(divider).dy, lessThan(startY));
    await layout('交换位置');
    expect(tester.getCenter(device).dy, lessThan(tester.getCenter(logs).dy));
    await layout('退出分屏');
    expect(divider, findsNothing);
    expect(find.text('● App端日志'), findsOneWidget);

    await layout('左右分屏');
    await tester.tap(device);
    await tester.pump();
    expect(requested.last, ConsolePanel.device);
    expect(divider, findsOneWidget);
    launch.complete(false);
    await tester.pump();
    expect(divider, findsOneWidget);
    launch = Completer<bool>();
    await tester.tap(device);
    await tester.pump();
    launch.complete(true);
    await tester.pump();
    expect(divider, findsNothing);
    expect(find.text('● App端日志'), findsOneWidget);

    // 等待窗口的过程中重新分屏，旧回调不得收起新的分屏。
    launch = Completer<bool>();
    await layout('上下分屏');
    await tester.tap(logs);
    await tester.pump();
    await layout('退出分屏');
    await layout('左右分屏');
    launch.complete(true);
    await tester.pump();
    expect(divider, findsOneWidget);
    launch = Completer<bool>();
    await tester.tap(logs);
    await tester.pump();
    expect(requested.last, ConsolePanel.logs);
    launch.complete(true);
    await tester.pump();
    expect(divider, findsNothing);
    expect(find.text('● 硬件设备'), findsOneWidget);

    await tester.tap(find.text('网络工具'));
    await tester.pump();
    expect(find.text('● 网络工具'), findsOneWidget);
    final http = find.text('HTTP 跟踪').first;
    await tester.ensureVisible(http);
    await tester.pump();
    await tester.tap(http);
    await tester.pump();
    expect(find.text('等待响应首字节'), findsOneWidget);
    expect(find.text('链路详情'), findsOneWidget);
    expect(find.text('检测历史'), findsOneWidget);
    expect(find.text('MQTT'), findsNothing);
    await tester.tap(find.text('协议调试'));
    await tester.pump();
    expect(find.text('● 协议调试'), findsOneWidget);
    expect(find.text('主机'), findsOneWidget);
    await tester.tap(find.byTooltip('使用帮助'));
    await tester.pump();
    expect(find.text('切换协议'), findsOneWidget);
    Navigator.of(tester.element(find.text('切换协议'))).pop();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.tap(find.text('WebSocket'));
    await tester.pump();
    expect(find.text('ws:// 或 wss:// 地址'), findsOneWidget);
    await tester.tap(find.text('MQTT'));
    await tester.pump();
    await tester.tap(find.byTooltip('新建连接'));
    await tester.pump();
    expect(find.text('保存并连接'), findsOneWidget);
    await tester.tap(find.text('网络工具'));
    await tester.pump();
    expect(find.text('链路详情'), findsOneWidget);
    await tester.tap(find.text('协议调试'));
    await tester.pump();
    expect(find.text('保存并连接'), findsOneWidget);
    await layout('左右分屏');
    await tester.tap(find.text('网络工具').first);
    await tester.pump();
    expect(find.text('链路详情'), findsOneWidget);
    expect(find.text('保存并连接'), findsOneWidget);
    launch = Completer<bool>();
    await tester.tap(find.byTooltip('独立窗口打开当前功能'));
    await tester.pump();
    expect(requested.last, ConsolePanel.network);
    launch.complete(true);
    await tester.pump();
    expect(divider, findsNothing);
    expect(find.text('保存并连接'), findsOneWidget);
    await tester.tap(find.text('硬件设备'));
    await tester.pump();
    expect(find.text('● 硬件设备'), findsOneWidget);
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
    expect(find.text('● 硬件设备'), findsNothing);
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
  });
}
