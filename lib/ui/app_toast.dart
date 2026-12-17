import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 放在 Navigator 外层，让页面和弹窗共享同一条提示，且不影响布局和点击。
class AppToast extends StatefulWidget {
  const AppToast._({required this.child});

  final Widget child;

  static Widget builder(BuildContext context, Widget? child) =>
      AppToast._(child: child!);

  static void show(BuildContext context, String message) {
    if (!context.mounted) return;
    context.findAncestorStateOfType<_AppToastState>()?.show(message.trim());
  }

  static void bindWebView(BuildContext context, InAppWebViewController web) {
    web.addJavaScriptHandler(
      handlerName: 'facToast',
      callback: (args) {
        if (!context.mounted || args.isEmpty || args.first is! String) {
          return false;
        }
        show(context, args.first as String);
        return true;
      },
    );
  }

  @override
  State<AppToast> createState() => _AppToastState();
}

class _AppToastState extends State<AppToast> {
  Timer? _timer;
  String? _message;

  void show(String message) {
    if (message.isEmpty) return;
    _timer?.cancel();
    setState(() => _message = message);
    final long = message.length > 45 || message.contains('\n');
    _timer = Timer(Duration(seconds: long ? 5 : 3), () {
      setState(() => _message = null);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_message case final message?)
          IgnorePointer(
            child: Center(
              child: Semantics(
                liveRegion: true,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 420),
                  margin: const EdgeInsets.all(16),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.inverseSurface.withValues(alpha: 0.92),
                    borderRadius: BorderRadius.circular(10),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22),
                        blurRadius: 18,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Text(
                    message,
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      inherit: false,
                      color: scheme.onInverseSurface,
                      fontSize: 13.5,
                      height: 1.35,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
