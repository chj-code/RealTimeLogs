import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:window_manager/window_manager.dart';

import '../core/logging/console_log.dart';
import '../webview/app_web_view_environment.dart';

/// 「接口调试」独立窗口：加载分析器服务的 `/replay`，每个请求一个标签。
///
/// 日志页点「重写请求」送来的草稿先排队，页面就绪（`facWbReady`）后再送进去。
class ReplayWindow {
  ReplayWindow({
    required this.onOpenSettings,
    required this.latestToken,
    required this.theme,
  });

  static const _windowChannel = MethodChannel('flutter_app_console/window');

  /// 在主窗口打开「接口重放签名」设置。
  final Future<void> Function() onOpenSettings;

  /// 到日志页查同一来源 / 同一设备最新的 Authorization。
  final Future<Object?> Function(Object? query) latestToken;

  /// 当前主题：`light`、强调色 HEX（已按深浅色调整）。
  final ({bool light, String accentHex}) Function() theme;

  _ReplayBrowser? _browser;
  Future<void>? _opening;
  int? _port;
  bool _ready = false;
  bool _closing = false;
  final List<Object?> _pending = [];

  bool get isOpen => _browser != null;

  Future<void> open({required int port, Object? draft}) async {
    if (draft != null) _pending.add(draft);

    final inflight = _opening;
    if (inflight != null) {
      await inflight;
      final after = _browser;
      if (after != null && _port == port) {
        if (_ready) await _flush();
        await _bringToFront(after);
        return;
      }
    }

    final current = _browser;
    if (current != null && _port == port && current.isOpened()) {
      if (_ready) await _flush();
      await _bringToFront(current);
      return;
    }

    final task = _createAndOpen(port);
    _opening = task;
    try {
      await task;
    } finally {
      if (identical(_opening, task)) {
        _opening = null;
      }
    }
  }

  Future<void> _createAndOpen(int port) async {
    if (_browser != null) await close();
    _closing = false;
    final frame = await _initialFrame();
    if (_closing) return;

    _port = port;
    _ready = false;
    final browser = _ReplayBrowser(this);
    _browser = browser;
    try {
      // 注意：flutter_inappwebview_macos 1.1.2 在 InAppBrowserWebViewController.loadView()
      // 中先调用 prepareWebView() 再初始化 progressBar (NSProgressIndicator!)，
      // 若传 hideProgressBar: true 会对 nil 隐式解包直接触发原生崩溃，故必须保持默认 false。
      await browser.openUrlRequest(
        urlRequest: URLRequest(url: WebUri('http://127.0.0.1:$port/replay')),
        settings: InAppBrowserClassSettings(
          browserSettings: InAppBrowserSettings(
            hideToolbarTop: true,
            hideUrlBar: true,
            hideDefaultMenuItems: true,
            toolbarTopFixedTitle: '接口调试',
            windowFrame: frame,
          ),
          webViewSettings: InAppWebViewSettings(
            isInspectable: kDebugMode,
            cacheEnabled: false,
            disallowOverScroll: true,
            transparentBackground: true,
          ),
        ),
      );
      await _syncMacWindowChrome();
      if (_closing) {
        await close();
        return;
      }
      ConsoleLog.i('replay', '打开接口调试窗口');
    } catch (error) {
      if (identical(_browser, browser)) {
        _browser = null;
        _port = null;
      }
      ConsoleLog.e('replay', '打开接口调试窗口失败', data: error);
      rethrow;
    }
  }

  Future<void> close() async {
    _closing = true;
    final browser = _browser;
    _browser = null;
    _port = null;
    _ready = false;
    if (browser == null) return;
    try {
      if (browser.isOpened()) await browser.close();
    } catch (_) {}
  }

  /// 设置保存后让窗口重新读取环境与密钥。
  Future<void> reloadConfig() => _eval(
    'window.__facReloadReplayConfig&&window.__facReloadReplayConfig()',
  );

  Future<void> pushTheme() async {
    await _syncMacWindowChrome();
    final t = theme();
    await _eval(
      "window.__facSetTheme&&window.__facSetTheme('${t.light ? 'light' : 'dark'}');"
      "window.__facSetAccent&&window.__facSetAccent('${t.accentHex}')",
    );
  }

  Future<void> _syncMacWindowChrome() async {
    if (!Platform.isMacOS) return;
    final mode = theme().light ? 'light' : 'dark';
    try {
      await _windowChannel.invokeMethod<void>('styleReplayWindow', mode);
    } catch (_) {}
  }

  Future<void> _eval(String source) async {
    final web = _browser?.webViewController;
    if (web == null || !_ready) return;
    try {
      await web.evaluateJavascript(source: source);
    } catch (_) {}
  }

  Future<void> _onReady() async {
    _ready = true;
    await pushTheme();
    await _flush();
  }

  Future<void> _flush() async {
    final web = _browser?.webViewController;
    if (web == null) return;
    while (_pending.isNotEmpty) {
      final draft = _pending.removeAt(0);
      try {
        await web.evaluateJavascript(
          source: 'window.__facWbAdd&&window.__facWbAdd(${jsonEncode(draft)})',
        );
      } catch (error) {
        ConsoleLog.w('replay', '送入接口调试窗口失败', data: error);
      }
    }
  }

  Future<void> _bringToFront(_ReplayBrowser browser) async {
    if (!browser.isOpened()) return;
    if (Platform.isMacOS) {
      // flutter_inappwebview_macos 的 show() 会无条件调用 mainWindow.addChildWindow(self)，
      // 不仅会把独立窗口绑成主窗口附属子窗口，当 mainWindow 恰为自身时还会抛 NSException 崩溃。
      final mode = theme().light ? 'light' : 'dark';
      try {
        final focused = await _windowChannel.invokeMethod<bool>(
          'focusReplayWindow',
          mode,
        );
        if (focused == true) return;
      } catch (_) {}
      await _eval('window.focus&&window.focus()');
      return;
    }
    try {
      if (Platform.isWindows) await browser.hide();
      await browser.show();
    } catch (_) {}
  }

  void _onExit(_ReplayBrowser browser) {
    if (!identical(_browser, browser)) return;
    _browser = null;
    _port = null;
    _ready = false;
    _pending.clear();
  }

  /// macOS 不给尺寸时窗口很小：按主窗口位置略微错开，尺寸不超过主窗口。
  /// macOS 窗口坐标以主屏左下角为原点；若落在副屏负坐标区域则交给系统默认定位，
  /// 避免触发 InAppWebViewRect(x >= 0 && y >= 0) 断言。
  static Future<InAppWebViewRect?> _initialFrame() async {
    if (!Platform.isMacOS) return null;
    try {
      final main = await windowManager.getBounds();
      final displays = PlatformDispatcher.instance.displays;
      if (displays.isEmpty) return null;
      final d = displays.first;
      final screenH = d.size.height / d.devicePixelRatio;
      final width = main.width.clamp(900.0, 1360.0);
      final height = main.height.clamp(600.0, 900.0);
      final x = main.left + 28;
      final y = screenH - (main.top + 28) - height;
      if (x < 0 || y < 0 || width <= 0 || height <= 0) {
        return null;
      }
      return InAppWebViewRect(x: x, y: y, width: width, height: height);
    } catch (_) {
      return null;
    }
  }
}

class _ReplayBrowser extends InAppBrowser {
  _ReplayBrowser(this.owner)
    : super(
        webViewEnvironment: AppWebViewEnvironment.instance,
        initialUserScripts: UnmodifiableListView<UserScript>([
          UserScript(
            source: 'window.__facHost = true;',
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          ),
        ]),
      );

  final ReplayWindow owner;

  @override
  void onBrowserCreated() {
    final web = webViewController;
    if (web == null) return;
    web.addJavaScriptHandler(
      handlerName: 'facWbReady',
      callback: (_) async {
        await owner._onReady();
        return true;
      },
    );
    web.addJavaScriptHandler(
      handlerName: 'facOpenReplaySettings',
      callback: (_) async {
        await owner.onOpenSettings();
        return true;
      },
    );
    web.addJavaScriptHandler(
      handlerName: 'facReplayLatestToken',
      callback: (args) => owner.latestToken(args.isEmpty ? null : args.first),
    );
  }

  @override
  void onMainWindowWillClose() {
    unawaited(owner.close());
  }

  @override
  void onExit() => owner._onExit(this);
}
