import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'console_log/console_log.dart';
import 'translation/translation_collaborator_window.dart';
import 'ui/shell_theme.dart';
import 'webview/app_web_view_environment.dart';

Future<void> main(List<String> arguments) async {
  TranslationCollaboratorWindow.configure(arguments);
  WidgetsFlutterBinding.ensureInitialized();
  await ConsoleLog.start();
  // macOS Debug/Release 均为非沙箱应用。文件选择插件默认仍检查
  // user-selected 沙箱权限，需要在首次选择/保存文件前明确跳过此检查。
  if (Platform.isMacOS) {
    await FilePicker.skipEntitlementsChecks();
  }
  // Windows：先固定 WebView2 用户目录与缓存上限，再创建窗口，避免拖动时猛写盘。
  await AppWebViewEnvironment.ensureInitialized();
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      titleBarStyle: TitleBarStyle.hidden,
      windowButtonVisibility: true,
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }
  runApp(FlutterAppConsoleApp(light: ThemeStore.loadLight()));
}
