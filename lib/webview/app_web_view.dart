import 'dart:async';
import '../shared/note_actions.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../ui/app_toast.dart';
import '../ui/shell_theme.dart';
import 'app_web_view_environment.dart';
import 'windows_web_input.dart';

/// 与日志分析器使用同一 WebView 插件及结构化桥接；不向网页开放任意文件或命令。
class AppWebView extends StatefulWidget {
  const AppWebView({
    super.key,
    required this.state,
    required this.onAction,
    required this.assetPath,
    this.onControllerChanged,
  });
  final String assetPath;
  final ValueChanged<InAppWebViewController?>? onControllerChanged;
  final Map<String, dynamic> state;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) onAction;
  @override
  State<AppWebView> createState() => _AppWebViewState();
}

class _AppWebViewState extends State<AppWebView> {
  InAppWebViewController? web;
  String? html, error;
  bool ready = false;
  bool _visible = false;
  Object? _publishedRevision;
  Offset? _wheelPos;
  Offset _wheelDelta = Offset.zero;
  Timer? _wheelTimer;

  bool get _dark => widget.state['dark'] == true;
  String get _theme => _dark ? 'dark' : 'light';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _wheelTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final text = await rootBundle.loadString(widget.assetPath);
      if (!mounted) return;
      // 本地页面默认浅色。在浏览器解析样式表前设置主题，仅在加载资源时处理一次。
      final themed = text.replaceFirst(
        RegExp(r'<html(?=[\s>])', caseSensitive: false),
        '<html data-theme="$_theme"',
      );
      setState(() => html = themed);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  @override
  void didUpdateWidget(covariant AppWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 仅 revision 变化时推送整份状态，避免父级无关 rebuild 反复灌入 WebView。
    if (widget.state['revision'] != oldWidget.state['revision']) {
      unawaited(_publish());
      return;
    }
    // 顶部深浅色 / 主题色切换时 revision 不变，单独同步到所有 Web 页。
    if (widget.state['dark'] != oldWidget.state['dark']) {
      unawaited(_pushTheme());
    }
    if (widget.state['accent'] != oldWidget.state['accent']) {
      unawaited(_pushAccent());
    }
  }

  // macOS / Windows 插件会为创建和加载回调分别包装同一个平台控制器。
  bool _isCurrent(InAppWebViewController controller) =>
      mounted && identical(controller.platform, web?.platform);

  Future<void> _publish() async {
    final controller = web;
    if (!ready || controller == null) return;
    final revision = widget.state['revision'];
    if (revision != null && revision == _publishedRevision) return;
    _publishedRevision = revision;
    try {
      await controller.evaluateJavascript(
        source:
            'window.translationHost&&window.translationHost(JSON.parse(${jsonEncode(jsonEncode(widget.state))}))',
      );
    } catch (e) {
      if (_isCurrent(controller)) setState(() => error = '页面更新失败：$e');
    }
  }

  Future<void> _pushTheme() async {
    if (!ready || web == null) return;
    try {
      await web!.evaluateJavascript(
        source: "window.__facSetTheme&&window.__facSetTheme('$_theme')",
      );
    } catch (_) {}
  }

  Future<void> _pushAccent() async {
    if (!ready || web == null) return;
    final accent = widget.state['accent'];
    if (accent is! String || accent.isEmpty) return;
    try {
      await web!.evaluateJavascript(
        source:
            "window.__facSetAccent&&window.__facSetAccent(${jsonEncode(accent)})",
      );
    } catch (_) {}
  }

  void _queueWheel(Offset pos, Offset delta) {
    _wheelPos = pos;
    _wheelDelta += delta;
    _wheelTimer ??= Timer(const Duration(milliseconds: 16), _flushWheel);
  }

  void _flushWheel() {
    _wheelTimer = null;
    final controller = web;
    final pos = _wheelPos;
    final delta = _wheelDelta;
    _wheelDelta = Offset.zero;
    if (!ready || controller == null || pos == null) return;
    if (delta.dx == 0 && delta.dy == 0) return;
    unawaited(
      controller
          .evaluateJavascript(
            source:
                'window.__facWheel&&window.__facWheel(${pos.dx},${pos.dy},${delta.dx},${delta.dy})',
          )
          .catchError((Object _) => null),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (error != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SelectableText(error!),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text('重新加载'),
                onPressed: () {
                  _wheelTimer?.cancel();
                  setState(() {
                    ready = false;
                    _visible = false;
                    _publishedRevision = null;
                    web = null;
                    html = null;
                    error = null;
                  });
                  unawaited(_load());
                },
              ),
            ],
          ),
        ),
      );
    }
    final background = _dark ? ShellTheme.darkBg : ShellTheme.lightBg;
    if (html == null) {
      return ColoredBox(
        color: background,
        child: const Center(child: CircularProgressIndicator()),
      );
    }
    Widget view = InAppWebView(
      webViewEnvironment: AppWebViewEnvironment.instance,
      initialData: InAppWebViewInitialData(data: html!),
      initialSettings: InAppWebViewSettings(
        isInspectable: kDebugMode,
        transparentBackground: true,
        disallowOverScroll: true,
        alwaysBounceVertical: false,
        alwaysBounceHorizontal: false,
        cacheEnabled: false,
        useShouldOverrideUrlLoading: true,
      ),
      shouldOverrideUrlLoading: (_, action) async =>
          action.request.url.toString() == 'about:blank'
          ? NavigationActionPolicy.ALLOW
          : NavigationActionPolicy.CANCEL,
      onWebViewCreated: (controller) {
        ready = false;
        web = controller;
        widget.onControllerChanged?.call(controller);
        AppToast.bindWebView(context, controller);
        controller.addJavaScriptHandler(
          handlerName: 'translation',
          callback: (args) async {
            if (!mounted || args.isEmpty || args.first is! Map) {
              return {'error': '无效请求'};
            }
            try {
              final payload = args.first as Map;
              if (payload['action'] == 'saveNote') {
                await captureNote(
                  context,
                  '${payload['source'] ?? '工具'}',
                  '${payload['text'] ?? ''}',
                );
                return <String, dynamic>{};
              }
              return await widget.onAction(
                Map<String, dynamic>.from(args.first as Map),
              );
            } catch (e) {
              return {'error': '$e'};
            }
          },
        );
      },
      onLoadStop: (controller, _) async {
        if (!_isCurrent(controller)) return;
        ready = true;
        _publishedRevision = null;
        await _publish();
        if (!_isCurrent(controller) || error != null) return;
        if (!_visible) setState(() => _visible = true);
        await _pushAccent();
      },
      onReceivedError: (controller, request, failure) {
        if (request.isForMainFrame == true && _isCurrent(controller)) {
          widget.onControllerChanged?.call(null);
          setState(() => error = '页面加载失败：${failure.description}');
        }
      },
    );
    // 跟日志分析器一致：Windows 的滚轮与编辑快捷键提供宿主回退，macOS 使用原生处理。
    if (defaultTargetPlatform == TargetPlatform.windows) {
      view = WindowsWebInput(
        controller: () => web,
        child: Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent && ready) {
              _queueWheel(event.localPosition, event.scrollDelta);
            }
          },
          child: view,
        ),
      );
    }
    // 原生视图创建时可能先提交空白帧。同步首份状态后再显示，保留同一个 WebView。
    return ColoredBox(
      color: background,
      child: IgnorePointer(
        ignoring: !_visible,
        child: Opacity(opacity: _visible ? 1 : 0, child: view),
      ),
    );
  }
}
