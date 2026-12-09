import 'dart:io';

/// 桌面端本机数据根目录（主题、偏好、控制台日志等）。
///
/// macOS：`~/Library/Application Support/FlutterAppConsole`
/// Windows：`%APPDATA%\FlutterAppConsole`
class AppSupportPaths {
  AppSupportPaths._();

  static const folderName = 'FlutterAppConsole';

  static String get root {
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'] ?? '';
      return '$home/Library/Application Support/$folderName';
    }
    final base =
        Platform.environment['APPDATA'] ??
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    return '$base${Platform.pathSeparator}$folderName';
  }

  static File file(String relativePath) =>
      File('$root${Platform.pathSeparator}$relativePath');

  static Directory directory(String relativePath) =>
      Directory('$root${Platform.pathSeparator}$relativePath');
}
