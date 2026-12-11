import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../app_support_paths.dart';
import '../console_log/console_log.dart';

/// Windows WebView2 环境：自定义用户数据目录并限制磁盘缓存。
///
/// 默认 UDF 在 exe 旁（`FlutterAppConsole.exe.WebView2`），拖动窗口时
/// 合成/缓存写盘会在 C 盘空间紧张时把机器拖到转圈。统一落到本机
/// LOCALAPPDATA，并把 disk cache 压到 32MB。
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
      final version = await WebViewEnvironment.getAvailableVersion();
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
      );
      ConsoleLog.i('webview', 'WebView2 环境已就绪', data: folder.path);
    } catch (error) {
      initializationError = 'WebView2 初始化失败，请安装或修复运行库后重新检测。\n$error';
      ConsoleLog.e('webview', 'WebView2 环境初始化失败', data: error);
    }
  }
}
