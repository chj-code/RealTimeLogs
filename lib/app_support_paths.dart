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

  /// WebView2 用户数据目录。Windows 用 LOCALAPPDATA（本机、非漫游），
  /// 避免默认写在 exe 旁，也减少低磁盘空间时的同步写盘压力。
  static Directory get webViewUserData {
    if (Platform.isWindows) {
      final base =
          Platform.environment['LOCALAPPDATA'] ??
          Platform.environment['APPDATA'] ??
          Platform.environment['USERPROFILE'] ??
          Directory.current.path;
      return Directory(
        '$base${Platform.pathSeparator}$folderName'
        '${Platform.pathSeparator}webview2',
      );
    }
    return directory('webview2');
  }
}
