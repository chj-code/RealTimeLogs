import 'dart:async' show Completer;
import 'dart:io';
import 'dart:convert';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/relay/ui/lan_address_button.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/core/app_features.dart';
import 'package:flutter_app_console/home/panel_window.dart';
import 'package:flutter_app_console/home/relay_home_page.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/translation/translation_collaborator_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_collaboration.dart';

class _LocalHttpOverrides extends HttpOverrides {}

class _LogController extends Fake implements PlatformInAppWebViewController {
  final handlers = <String, JavaScriptHandlerCallback>{};
  final scripts = <String>[];

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required JavaScriptHandlerCallback callback,
  }) {
    handlers[handlerName] = callback;
  }

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    scripts.add(source);
  }
}

class _TestWebPlatform extends InAppWebViewPlatform {
  late PlatformInAppWebViewWidgetCreationParams logPage;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    if (params.initialUrlRequest?.url?.host == '127.0.0.1') logPage = params;
    return _TestWebWidget(params);
  }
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
    expect(find.text('● App端日志'), findsOneWidget);
    expect(find.text('App端日志'), findsOneWidget);
    expect(find.byTooltip('分屏布局'), findsNothing);
    expect(find.text('工具'), findsNothing);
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
  testWidgets('右键指定分屏、标题菜单定位与多功能独立开窗', (tester) async {
    if (AppFeatures.logsOnly) return;
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('fac-tab-menu'),
    ))!;
    final session = (await tester.runAsync(() async {
      final session = DartTranslationCollaboration(
        File('${dir.path}/session.json'),
      );
      await session.restore();
      return session;
    }))!;
    final launches = <ConsolePanel, Completer<bool>>{};
    final requested = <ConsolePanel>[];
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
            return (launches[panel] = Completer<bool>()).future;
          },
        ),
      ),
    );
    await tester.pump();
    final divider = find.byKey(const ValueKey('workspace-divider'));
    Finder item(String label) => find.widgetWithText(MenuItemButton, label);
    Future<void> rightClick(String label) async {
      await tester.tap(
        find.widgetWithText(TextButton, label).first,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      expect(item('独立窗口打开'), findsOneWidget);
    }

    Future<void> choose(String label) async {
      await tester.tap(item(label));
      // MenuItemButton 在菜单关闭的帧结束后才执行回调。
      await tester.pump();
      await tester.pump();
    }

    // 使用桌面鼠标测试真实的标题行边缘，而非只点击文字的中心点。
    Future<void> clickTab(String label, double dy) async {
      final button = find.widgetWithText(TextButton, label).first;
      await tester.ensureVisible(button);
      await tester.pump();
      final center = tester.getCenter(button);
      await tester.tapAt(center + Offset(0, dy), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(find.text('● $label'), findsOneWidget, reason: '$label 点击位置 $dy');
    }

    for (final width in [1600.0, 920.0]) {
      await tester.binding.setSurfaceSize(Size(width, 820));
      await tester.pump();
      await clickTab('网络工具', -13);
      await clickTab('协议调试', 13);
      await clickTab('硬件设备', 0);
      await clickTab('App端日志', -12);
      expect(divider, findsNothing);
    }
    await tester.binding.setSurfaceSize(null);
    await tester.pump();
    await rightClick('协议调试');
    await clickTab('协议调试', 0);
    await tester.pump(const Duration(milliseconds: 300));
    expect(item('独立窗口打开'), findsNothing);
    await clickTab('App端日志', 0);
    await rightClick('协议调试');
    expect(find.text('● App端日志'), findsOneWidget);
    await choose('左右分屏');
    final logs = find.byTooltip('独立打开App端日志');
    final protocols = find.byTooltip('独立打开协议调试');
    expect(tester.getCenter(logs).dx, lessThan(tester.getCenter(protocols).dx));
    await tester.drag(divider, const Offset(64, 0));
    await tester.pump();
    final right = find.byTooltip('切换此面板').last;
    final anchor = tester.getBottomLeft(right);
    await tester.tap(right);
    await tester.pump();
    final firstItem = tester.getTopLeft(item('App端日志'));
    expect(firstItem.dx, closeTo(anchor.dx, 8));
    expect(firstItem.dy - anchor.dy, inInclusiveRange(0, 16));
    expect(tester.widget<MenuItemButton>(item('App端日志')).onPressed, isNull);
    expect(tester.widget<MenuItemButton>(item('协议调试')).onPressed, isNull);
    expect(
      item('打包上传'),
      AppFeatures.workspaceTools ? findsOneWidget : findsNothing,
    );
    await choose('硬件设备');
    expect(logs, findsOneWidget);
    expect(protocols, findsNothing);
    expect(find.text('● 硬件设备'), findsOneWidget);

    // 从未激活的一侧切换功能，保留另一侧。
    await tester.tap(find.byTooltip('切换此面板').first);
    await tester.pump();
    await choose('协议调试');
    expect(logs, findsNothing);
    expect(protocols, findsOneWidget);
    expect(find.text('● 协议调试'), findsOneWidget);
    await rightClick('硬件设备');
    for (final label in ['左右分屏', '上下分屏']) {
      expect(tester.widget<MenuItemButton>(item(label)).onPressed, isNull);
    }
    await choose('独立窗口打开');
    await tester.tap(find.byTooltip('独立打开硬件设备'));
    await tester.pump();
    await rightClick('网络工具');
    await choose('独立窗口打开');
    expect(requested, [ConsolePanel.device, ConsolePanel.network]);
    expect(divider, findsOneWidget);
    launches[ConsolePanel.network]!.complete(true);
    await tester.pump();
    expect(divider, findsOneWidget);
    launches[ConsolePanel.device]!.complete(true);
    await tester.pump();
    expect(divider, findsNothing);
    expect(find.text('● 协议调试'), findsOneWidget);

    await rightClick('硬件设备');
    await choose('上下分屏');
    final device = find.byTooltip('独立打开硬件设备');
    expect(
      tester.getCenter(protocols).dy,
      lessThan(tester.getCenter(device).dy),
    );
    await tester.tap(device);
    await tester.pump();
    for (final label in ['App端日志', '硬件设备']) {
      await tester.tap(find.widgetWithText(TextButton, label).first);
      await tester.pump();
    }
    launches[ConsolePanel.device]!.complete(true);
    await tester.pump();
    expect(divider, findsOneWidget);
    expect(device, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await dir.delete(recursive: true);
    });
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
    final platform = _TestWebPlatform();
    InAppWebViewPlatform.instance = platform;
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
    expect(find.text('调试工具'), findsNothing);
    expect(find.text('FlutterAppConsole'), findsNothing);
    expect(find.text('Flutter 应用开发控制台'), findsNothing);
    final title = find.text('App端日志');
    expect(
      tester.getCenter(title).dy,
      closeTo(tester.getCenter(find.byTooltip('折叠侧栏')).dy, 1),
    );
    final refresh = find.byTooltip('刷新电脑 IP');
    expect(refresh, findsOneWidget);
    expect(tester.getCenter(title).dy, lessThan(tester.getCenter(refresh).dy));
    final sidebarAddress = find.byType(LanAddressButton);
    expect(sidebarAddress, findsOneWidget);
    expect(
      tester.getCenter(refresh).dy,
      lessThan(tester.getCenter(find.text('端口：')).dy),
    );
    expect(
      tester.getCenter(sidebarAddress).dy,
      closeTo(tester.getCenter(refresh).dy, 1),
    );
    final port = find.byWidgetPredicate(
      (w) => w is TextField && w.controller?.text == '8787',
    );
    await tester.enterText(port, '9090');
    await tester.pump();
    expect(tester.widget<LanAddressButton>(sidebarAddress).port, 9090);
    final native = _LogController();
    final page = platform.logPage;
    page.onWebViewCreated!(page.controllerFromPlatform!(native));
    final updateModels = native.handlers['facLogModels']!;
    const model = 'Pixel 8';
    const longName = '测试设备 123456789012345678901234567890123456789';
    updateModels([
      [model, longName],
      [model],
    ]);
    await tester.pump();
    expect(find.text('设备型号'), findsOneWidget);
    expect(
      tester.getCenter(find.text('设备型号')).dy,
      greaterThan(tester.getCenter(find.text('端口：')).dy),
    );
    final chip = find.widgetWithText(FilterChip, model);
    expect(tester.widget<FilterChip>(chip).selected, isTrue);
    await tester.ensureVisible(chip);
    await tester.pump();
    await tester.tap(chip);
    await tester.pump();
    expect(native.scripts.last, contains('toggleLogModel("Pixel 8")'));
    updateModels([[], []]);
    await tester.pump();
    expect(find.text('设备型号'), findsNothing);
    final projectTabs = AppFeatures.workspaceTools
        ? findsOneWidget
        : findsNothing;
    expect(find.text('翻译维护'), projectTabs);
    expect(find.text('打包上传'), projectTabs);
    expect(find.text('翻译协作'), findsOneWidget);
    expect(find.text('硬件设备'), findsOneWidget);
    expect(find.text('工具'), findsOneWidget);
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
    expect(refresh, findsNothing);
    await tester.tap(find.text('日志服务已关闭'));
    await tester.pump();
    expect(find.text('端口 9090'), findsOneWidget);
    expect(find.text('刷新'), findsOneWidget);
    await tester.tap(find.text('日志服务已关闭'));
    await tester.pump();
    expect(find.text('端口 9090'), findsNothing);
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
    final http = find.text('HTTP 诊断').first;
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
