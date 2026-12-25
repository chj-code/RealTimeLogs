import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../core/app_identity.dart';

/// Native Flutter fallback: never construct HTML pages until WebView2 is ready.
class WebViewRuntimeGate extends StatefulWidget {
  const WebViewRuntimeGate({
    super.key,
    required this.initialError,
    required this.retry,
    required this.builder,
    this.install,
  });

  static const downloadUrl =
      'https://developer.microsoft.com/microsoft-edge/webview2/#download-section';
  final String? initialError;
  final Future<String?> Function() retry;
  final Future<void> Function()? install;
  final WidgetBuilder builder;

  @override
  State<WebViewRuntimeGate> createState() => _WebViewRuntimeGateState();
}

class _WebViewRuntimeGateState extends State<WebViewRuntimeGate> {
  late String? _error = widget.initialError;
  bool _busy = false;
  String? _actionError;

  Future<void> _act({required bool retry}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      if (retry) {
        final error = await widget.retry();
        if (mounted) setState(() => _error = error);
      } else if (widget.install != null) {
        await widget.install!();
      } else {
        final result = await Process.run('rundll32.exe', [
          'url.dll,FileProtocolHandler',
          WebViewRuntimeGate.downloadUrl,
        ]);
        if (result.exitCode != 0) {
          throw StateError('无法打开浏览器，请复制下载地址手动打开。');
        }
      }
    } catch (error) {
      if (mounted) setState(() => _actionError = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error == null) return widget.builder(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('$appDisplayName · 运行环境'),
        actions: [
          if (Platform.isWindows)
            IconButton(
              onPressed: () => windowManager.close(),
              tooltip: '关闭',
              icon: const Icon(Icons.close),
            ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.web_asset_off, size: 48),
                const SizedBox(height: 20),
                Text(
                  '需要 Microsoft Edge WebView2',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 12),
                Text(
                  Platform.isWindows
                      ? '日志、串口和翻译页面需要 WebView2。请运行便携版目录中的 INSTALL_RUNTIME.cmd，或从微软官网安装 Evergreen Runtime。轻量版缺少运行库时需要联网，无法联网时请使用离线安装包。安装后点击「重新检测」。'
                      : '日志和翻译界面需要此运行库。请在微软官网安装 Evergreen Runtime，完成后点击重新检测。离线电脑可使用官网的独立安装程序。',
                ),
                const SizedBox(height: 12),
                SelectableText(_error!),
                if (_actionError != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _actionError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton(
                      onPressed: _busy ? null : () => _act(retry: false),
                      child: const Text('打开官方下载页'),
                    ),
                    OutlinedButton(
                      onPressed: _busy ? null : () => _act(retry: true),
                      child: Text(_busy ? '处理中…' : '安装完成，重新检测'),
                    ),
                    TextButton(
                      onPressed: () => Clipboard.setData(
                        const ClipboardData(
                          text: WebViewRuntimeGate.downloadUrl,
                        ),
                      ),
                      child: const Text('复制下载地址'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
