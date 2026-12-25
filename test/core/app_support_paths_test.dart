import 'dart:io';

import 'package:flutter_app_console/core/app_support_paths.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('WebView2 用户目录落在应用数据下且独立于 received_logs', () {
    final path = AppSupportPaths.webViewUserData.path;
    expect(path, contains('FlutterAppConsole'));
    expect(path, contains('webview2'));
    expect(path.contains('received_logs'), isFalse);
    if (Platform.isWindows) {
      final local = Platform.environment['LOCALAPPDATA'];
      if (local != null && local.isNotEmpty) {
        expect(path.startsWith(local), isTrue);
      }
    }
  });
}
