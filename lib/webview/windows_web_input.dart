import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Windows 插件在按下鼠标后还会延迟请求一次焦点。让外层节点在点击时
/// 同步接管键盘，避免插件稍后把焦点从其他输入框抢回来。
class WindowsWebInput extends StatefulWidget {
  const WindowsWebInput({
    super.key,
    required this.controller,
    required this.child,
  });

  final InAppWebViewController? Function() controller;
  final Widget child;

  @override
  State<WindowsWebInput> createState() => _WindowsWebInputState();
}

class _WindowsWebInputState extends State<WindowsWebInput> {
  final _focus = FocusNode(skipTraversal: true);
  int _revision = 0;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (!node.hasPrimaryFocus || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed || keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final action = switch ((
      keyboard.isControlPressed,
      keyboard.isShiftPressed,
      event.logicalKey,
    )) {
      (true, false, LogicalKeyboardKey.keyC || LogicalKeyboardKey.insert) =>
        'copy',
      (true, false, LogicalKeyboardKey.keyX) ||
      (false, true, LogicalKeyboardKey.delete) => 'cut',
      (true, false, LogicalKeyboardKey.keyV) ||
      (false, true, LogicalKeyboardKey.insert) => 'paste',
      (true, false, LogicalKeyboardKey.keyA) => 'selectAll',
      _ => null,
    };
    if (action == null) return KeyEventResult.ignored;
    if (event is KeyDownEvent) unawaited(_edit(action));
    return KeyEventResult.handled;
  }

  Future<void> _edit(String action) async {
    final web = widget.controller();
    if (web == null) return;
    final revision = _revision;
    try {
      String argument = '';
      if (action == 'paste') {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (!mounted ||
            !_focus.hasPrimaryFocus ||
            _revision != revision ||
            widget.controller()?.platform != web.platform ||
            data?.text?.isNotEmpty != true) {
          return;
        }
        argument = ',${jsonEncode(data!.text)}';
      }
      final result = await web.evaluateJavascript(
        source: "window.__facEdit&&window.__facEdit('$action'$argument)",
      );
      if ((action == 'copy' || action == 'cut') &&
          result is String &&
          result.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: result));
      }
    } on Exception {
      // 页面关闭或系统剪贴板正被其他进程占用。
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    skipTraversal: true,
    descendantsAreFocusable: false,
    onFocusChange: (_) => _revision++,
    onKeyEvent: _handleKey,
    child: Listener(
      onPointerDown: (_) {
        _revision++;
        _focus.requestFocus();
      },
      child: widget.child,
    ),
  );
}
