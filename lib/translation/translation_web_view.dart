import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../ui/app_toast.dart';
import '../webview/app_web_view_environment.dart';

/// 与日志分析器使用同一 WebView 插件及结构化桥接；不向网页开放任意文件或命令。
class TranslationWebView extends StatefulWidget {
  const TranslationWebView({
    super.key,
    required this.state,
    required this.onAction,
    required this.assetPath,
  });
  final String assetPath;
  final Map<String, dynamic> state;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) onAction;
  @override
  State<TranslationWebView> createState() => _TranslationWebViewState();
}

class _TranslationWebViewState extends State<TranslationWebView> {
  InAppWebViewController? web;
  String? html, error;
  bool ready = false;
  Object? _publishedRevision;
  Offset? _wheelPos;
  Offset _wheelDelta = Offset.zero;
  Timer? _wheelTimer;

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
      if (mounted) setState(() => html = text);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  @override
  void didUpdateWidget(covariant TranslationWebView oldWidget) {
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
    final theme = widget.state['dark'] == true ? 'dark' : 'light';
    try {
      await web!.evaluateJavascript(
        source: "window.__facSetTheme&&window.__facSetTheme('$theme')",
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

  Future<void> edit(String action) async {
    if (web == null) return;
    if (action == 'paste') {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      await web!.evaluateJavascript(
        source: 'window.__facEdit("paste",${jsonEncode(clip?.text ?? '')})',
      );
    } else {
      final value = await web!.evaluateJavascript(
        source: 'window.__facEdit(${jsonEncode(action)})',
      );
      if ((action == 'copy' || action == 'cut') && value is String) {
        await Clipboard.setData(ClipboardData(text: value));
      }
    }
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
    if (html == null) return const Center(child: CircularProgressIndicator());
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
        AppToast.bindWebView(context, controller);
        controller.addJavaScriptHandler(
          handlerName: 'translation',
          callback: (args) async {
            if (!mounted || args.isEmpty || args.first is! Map) {
              return {'error': '无效请求'};
            }
            try {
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
        if (_isCurrent(controller)) await _pushAccent();
      },
      onReceivedError: (controller, request, failure) {
        if (request.isForMainFrame == true && _isCurrent(controller)) {
          setState(() => error = '页面加载失败：${failure.description}');
        }
      },
    );
    // 跟日志分析器一致：Windows 的滚轮与编辑快捷键提供宿主回退，macOS 使用原生处理。
    if (defaultTargetPlatform == TargetPlatform.windows) {
      view = Focus(
        skipTraversal: true,
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent ||
              !HardwareKeyboard.instance.isControlPressed ||
              HardwareKeyboard.instance.isAltPressed) {
            return KeyEventResult.ignored;
          }
          final action = {
            LogicalKeyboardKey.keyC: 'copy',
            LogicalKeyboardKey.keyX: 'cut',
            LogicalKeyboardKey.keyV: 'paste',
            LogicalKeyboardKey.keyA: 'selectAll',
          }[event.logicalKey];
          if (action == null) return KeyEventResult.ignored;
          unawaited(edit(action).catchError((Object _) {}));
          return KeyEventResult.handled;
        },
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
    return view;
  }
}
