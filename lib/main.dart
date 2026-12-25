import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'core/app_features.dart';
import 'core/app_identity.dart';
import 'core/logging/console_log.dart';
import 'core/python_environment.dart';
import 'home/panel_window.dart';
import 'translation/translation_collaborator_window.dart';
import 'ui/shell_theme.dart';
import 'webview/app_web_view_environment.dart';

Future<void> main(List<String> arguments) async {
  if (AppFeatures.workspaceTools) {
    TranslationCollaboratorWindow.configure(arguments);
  }
  final windows = PanelWindows.shared;
  if (!TranslationCollaboratorWindow.enabled && !windows.configure(arguments)) {
    exit(0);
  }
  WidgetsFlutterBinding.ensureInitialized();
  await ConsoleLog.start();
  if (!AppFeatures.logsOnly) await PythonEnvironment.shared.load();
  // macOS Debug/Release 均为非沙箱应用。文件选择插件默认仍检查
  // user-selected 沙箱权限，需要在首次选择/保存文件前明确跳过此检查。
  if (Platform.isMacOS) {
    await FilePicker.skipEntitlementsChecks();
  }
  // Windows：创建窗口前配置 WebView2 用户目录与浏览器磁盘缓存参数。
  await AppWebViewEnvironment.ensureInitialized();
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: true,
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      if (windows.current case final panel?) {
        await windowManager.setTitle('${panel.label} · $appDisplayName');
      }
      await windowManager.show();
      windows.listenForFocus();
      await windowManager.focus();
    });
  }
  final theme = ThemeStore.load();
  runApp(FlutterAppConsoleApp(light: theme.light, accent: theme.accent));
}
