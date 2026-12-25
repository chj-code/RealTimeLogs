import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_app_console/tools/tools_page.dart';
import 'package:flutter_app_console/tools/tools_service.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_app_console/webview/app_web_view.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

class _Platform extends InAppWebViewPlatform {
  late PlatformInAppWebViewWidgetCreationParams callbacks;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    callbacks = params;
    return _View(params);
  }
}

class _View extends PlatformInAppWebViewWidget {
  _View(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox();
  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();
  @override
  void dispose() {}
}

class _Native extends Fake implements PlatformInAppWebViewController {
  String? snapshot;
  Completer<void>? firstPublish;
  final scripts = <String>[];
  final handlers = <String, JavaScriptHandlerCallback>{};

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
    if (source.contains('window.translationHost')) await firstPublish?.future;
    if (source.contains('__facPendingTools')) return snapshot;
  }
}

class _DelayedStore extends ToolsStore {
  final loaded = Completer<Map<String, dynamic>>();
  final saved = <String, dynamic>{};
  @override
  Future<Map<String, dynamic>> read() => loaded.future;
  @override
  Future<void> update(Map<String, dynamic> patch) async {
    saved.addAll(patch);
  }
}

void main() {
  late _Platform platform;
  late String document;
  setUp(() {
    document = '<html></html>';
    rootBundle.evict('test.html');
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
          'flutter/assets',
          (_) async => ByteData.sublistView(utf8.encode(document)),
        );
  });

  Widget app({required bool dark, int revision = 1, bool hidden = false}) =>
      MaterialApp(
        home: Offstage(
          offstage: hidden,
          child: AppWebView(
            assetPath: 'test.html',
            state: {
              'revision': revision,
              'dark': dark,
              'accent': dark ? '#addbff' : '#174acf',
            },
            onAction: (_) async => {},
          ),
        ),
      );

  for (final asset in [
    'assets/tools/index.html',
    'assets/device_log/index.html',
    'assets/packaging/index.html',
    'assets/translation/maintenance.html',
  ]) {
    testWidgets('$asset 首次解析时即匹配深色样式并保留页面属性', (tester) async {
      // 只需要真实的根标签和首段主题样式，避免大资源在测试中触发 isolate 解码。
      document = File(asset).readAsStringSync().substring(0, 4096);
      await tester.pumpWidget(app(dark: true));
      await tester.pumpAndSettle();
      final html = platform.callbacks.initialData!.data;
      final root = RegExp(r'<html[^>]*>').firstMatch(html)!.group(0)!;
      expect(root, contains('lang="zh-CN"'));
      expect(root, contains('data-theme="dark"'));
      expect(html, contains(':root[data-theme=dark]'));
      expect(platform.callbacks.initialSettings!.transparentBackground, isTrue);
    });
  }

  testWidgets('加载中切换主题，首份状态同步完成前只展示当前主题底色', (tester) async {
    await tester.pumpWidget(app(dark: false));
    await tester.pumpAndSettle();
    final callbacks = platform.callbacks;
    expect(callbacks.initialData!.data, contains('data-theme="light"'));
    final native = _Native()..firstPublish = Completer<void>();
    final controller = callbacks.controllerFromPlatform!(native);
    callbacks.onWebViewCreated!(controller);
    final view = find.byType(InAppWebView);
    final element = tester.element(view);
    double opacity() =>
        element.findAncestorWidgetOfExactType<Opacity>()!.opacity;
    Color background() =>
        element.findAncestorWidgetOfExactType<ColoredBox>()!.color;
    expect(background(), ShellTheme.lightBg);
    expect(opacity(), 0);
    await tester.pumpWidget(app(dark: true));
    callbacks.onLoadStop!(controller, WebUri('about:blank'));
    await tester.pump();
    expect(background(), ShellTheme.darkBg);
    expect(opacity(), 0);
    native.firstPublish!.complete();
    await tester.pumpAndSettle();
    expect(tester.element(view), same(element));
    expect(opacity(), 1);
    await tester.pumpWidget(app(dark: false));
    expect(opacity(), 1);
    expect(background(), ShellTheme.lightBg);
  });

  testWidgets('工具恢复不覆盖用户刚点击的页，离开窗口前同步最后输入', (tester) async {
    final store = _DelayedStore();
    final key = GlobalKey<ToolsPageState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ToolsPage(
            key: key,
            active: true,
            store: store,
            notes: (active) => Text(active ? '记事本活跃' : '隐藏'),
          ),
        ),
      ),
    );
    expect(find.text('记事本活跃'), findsOneWidget);
    await tester.tap(find.text('JSON'));
    await tester.pump();
    store.loaded.complete({
      'tool': 'diff',
      'recent': ['diff', 'time'],
    });
    await tester.pumpAndSettle();
    final callbacks = platform.callbacks;
    final native = _Native()..snapshot = '{"fields":{"jsonIn":"last"}}';
    final controller = callbacks.controllerFromPlatform!(native);
    callbacks.onWebViewCreated!(controller);
    callbacks.onLoadStop!(controller, WebUri('about:blank'));
    await tester.pump();
    expect(native.scripts.first, contains(r'\"tool\":\"json\"'));
    expect(await key.currentState!.flush(), isTrue);
    expect(store.saved, {
      'tool': 'json',
      'recent': ['json', 'diff', 'time'],
      'web': {
        'fields': {'jsonIn': 'last'},
      },
    });
    native.snapshot = '{"fields":{},"skipped":["jsonIn"]}';
    final cancelled = key.currentState!.flush();
    await tester.pumpAndSettle();
    expect(find.text('有超限草稿尚未保存'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await cancelled, isFalse);
    final discard = key.currentState!.flush();
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃超限修改'));
    await tester.pumpAndSettle();
    expect(await discard, isTrue);
    native.snapshot = '';
    await tester.tap(find.text('记事本'));
    await tester.pump();
    expect(find.text('记事本活跃'), findsOneWidget);
    expect(native.scripts.join(), contains(r'\"active\":false'));
  });

  testWidgets('加载和创建回调使用不同包装对象时，前后台都同步主题', (tester) async {
    await tester.pumpWidget(app(dark: false));
    await tester.pump();
    final callbacks = platform.callbacks;
    final native = _Native();
    // macOS 和 Windows 插件为创建回调和后续事件分别构造控制器。
    final created = callbacks.controllerFromPlatform!(native);
    final loaded = callbacks.controllerFromPlatform!(native);
    expect(identical(created, loaded), isFalse);
    callbacks.onWebViewCreated!(created);
    expect(native.handlers, contains('facToast'));
    await tester.pumpWidget(app(dark: true));
    expect(native.scripts, isEmpty);
    callbacks.onLoadStop!(loaded, WebUri('about:blank'));
    await tester.pump();
    expect(native.scripts, isNotEmpty, reason: '加载完成后未向页面发送首帧状态');
    expect(native.scripts.first, contains('window.translationHost'));
    expect(native.scripts.first, contains(r'\"dark\":true'));
    expect(native.scripts.last, contains('#addbff'));
    native.scripts.clear();
    await tester.pumpWidget(app(dark: false, hidden: true));
    expect(native.scripts.first, contains("__facSetTheme('light')"));
    expect(native.scripts.last, contains('#174acf'));
    await tester.pumpWidget(app(dark: false));
    await tester.pumpWidget(app(dark: true));
    expect(native.scripts, contains(contains("__facSetTheme('dark')")));
    expect(native.scripts.join(), isNot(contains('translationHost')));
    await tester.pumpWidget(app(dark: false, revision: 2));
    expect(native.scripts.last, contains(r'\"dark\":false'));
  });

  testWidgets('重新加载后只接受当前页面的主题和错误回调', (tester) async {
    await tester.pumpWidget(app(dark: true));
    await tester.pump();
    final old = platform.callbacks;
    final previous = _Native();
    old.onWebViewCreated!(old.controllerFromPlatform!(previous));
    void failLoad() => old.onReceivedError!(
      old.controllerFromPlatform!(previous),
      WebResourceRequest(url: WebUri('about:blank'), isForMainFrame: true),
      WebResourceError(
        type: WebResourceErrorType.UNKNOWN,
        description: 'offline',
      ),
    );
    failLoad();
    await tester.pump();
    await tester.tap(find.text('重新加载'));
    await tester.pump();
    await tester.pump();
    final current = platform.callbacks;
    expect(current.initialData!.data, contains('data-theme="dark"'));
    final native = _Native();
    current.onWebViewCreated!(current.controllerFromPlatform!(native));
    old.onLoadStop!(old.controllerFromPlatform!(previous), null);
    failLoad();
    await tester.pumpWidget(app(dark: false));
    expect(find.text('重新加载'), findsNothing);
    expect(native.scripts, isEmpty);
    current.onLoadStop!(current.controllerFromPlatform!(native), null);
    await tester.pump();
    expect(native.scripts.first, contains(r'\"dark\":false'));
  });
}
