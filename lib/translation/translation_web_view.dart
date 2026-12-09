import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 与日志分析器使用同一 WebView 插件及结构化桥接；不向网页开放任意文件或命令。
class TranslationWebView extends StatefulWidget {
  const TranslationWebView({
    super.key,
    required this.state,
    required this.onAction,
  });
  final Map<String, dynamic> state;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic>) onAction;
  @override
  State<TranslationWebView> createState() => _TranslationWebViewState();
}

class _TranslationWebViewState extends State<TranslationWebView> {
  InAppWebViewController? web;
  String? html, error;
  bool ready = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final text = await rootBundle.loadString('assets/translation/index.html');
      if (mounted) setState(() => html = text);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  @override
  void didUpdateWidget(covariant TranslationWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    unawaited(_publish());
  }

  Future<void> _publish() async {
    if (!ready || web == null) return;
    try {
      await web!.evaluateJavascript(
        source:
            'window.translationHost&&window.translationHost(JSON.parse(${jsonEncode(jsonEncode(widget.state))}))',
      );
    } catch (e) {
      if (mounted) setState(() => error = '更新翻译页面失败：$e');
    }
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
    if (error != null) return Center(child: Text(error!));
    if (html == null) return const Center(child: CircularProgressIndicator());
    Widget view = InAppWebView(
      initialData: InAppWebViewInitialData(data: html!),
      initialSettings: InAppWebViewSettings(
        isInspectable: kDebugMode,
        transparentBackground: true,
        disallowOverScroll: true,
        alwaysBounceVertical: false,
        alwaysBounceHorizontal: false,
        useShouldOverrideUrlLoading: true,
      ),
      shouldOverrideUrlLoading: (_, action) async =>
          action.request.url.toString() == 'about:blank'
          ? NavigationActionPolicy.ALLOW
          : NavigationActionPolicy.CANCEL,
      onWebViewCreated: (controller) {
        web = controller;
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
      onLoadStop: (_, _) async {
        ready = true;
        await _publish();
      },
      onReceivedError: (_, request, failure) {
        if (request.isForMainFrame == true && mounted) {
          setState(() => error = '翻译页面加载失败：${failure.description}');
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
              unawaited(
                web
                    ?.evaluateJavascript(
                      source:
                          'window.__facWheel(${event.localPosition.dx},${event.localPosition.dy},${event.scrollDelta.dx},${event.scrollDelta.dy})',
                    )
                    .catchError((Object _) => null),
              );
            }
          },
          child: view,
        ),
      );
    }
    return view;
  }
}
