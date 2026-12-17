import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_app_console/translation/translation_web_view.dart';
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
  }
}

void main() {
  late _Platform platform;
  setUp(() {
    rootBundle.evict('test.html');
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
          'flutter/assets',
          (_) async => ByteData.sublistView(
            Uint8List.fromList(utf8.encode('<html></html>')),
          ),
        );
  });

  Widget app({required bool dark, int revision = 1, bool hidden = false}) =>
      MaterialApp(
        home: Offstage(
          offstage: hidden,
          child: TranslationWebView(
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
