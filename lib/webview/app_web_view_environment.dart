import 'dart:async';
import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../core/app_support_paths.dart';
import '../core/logging/console_log.dart';

/// Windows WebView2 环境：自定义用户数据目录并限制磁盘缓存。
///
/// 用户数据目录统一放在本机 LOCALAPPDATA，避免依赖安装目录写权限。
/// 32MB 参数仅控制浏览器磁盘缓存，不是整个用户数据目录的容量上限；
/// 对拖窗性能的影响需要 Windows 实机测量，不能据此判断原生闪退原因。
class AppWebViewEnvironment {
  AppWebViewEnvironment._();

  static WebViewEnvironment? instance;
  static String? initializationError;

  /// Chromium `--disk-cache-size`（字节）。本地 127.0.0.1 页面本就不依赖大缓存。
  static const diskCacheBytes = 32 * 1024 * 1024;

  static Future<void> ensureInitialized() async {
    if (!Platform.isWindows || instance != null) return;
    initializationError = null;
    try {
      final version = await WebViewEnvironment.getAvailableVersion().timeout(
        const Duration(seconds: 5),
      );
      if (version == null || version.trim().isEmpty) {
        initializationError = '未检测到 WebView2 Runtime，请安装后重新检测。';
        ConsoleLog.w('webview', '未检测到 WebView2 Runtime');
        return;
      }
      final folder = AppSupportPaths.webViewUserData;
      await folder.create(recursive: true);
      instance = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(
          userDataFolder: folder.path,
          additionalBrowserArguments: '--disk-cache-size=$diskCacheBytes',
        ),
      ).timeout(const Duration(seconds: 20));
      ConsoleLog.i('webview', 'WebView2 环境已就绪', data: folder.path);
    } on TimeoutException {
      // 启动时原生回调未返回，也要进入可重试的运行库检测页。
      initializationError = 'WebView2 初始化超时，请重新检测。如果仍然超时，请修复运行库。';
      ConsoleLog.e('webview', 'WebView2 初始化超时');
    } catch (error) {
      initializationError = 'WebView2 初始化失败，请安装或修复运行库后重新检测。\n$error';
      ConsoleLog.e('webview', 'WebView2 环境初始化失败', data: error);
    }
  }
}
