import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'console_log_store.dart';

/// 桌面控制台自检日志。与手机 App /ingest 日志隔离。
class ConsoleLog {
  ConsoleLog._();

  static final ConsoleLogStore store = ConsoleLogStore();
  static bool _started = false;

  static Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      await store.startSession();
    } on FileSystemException catch (error) {
      // 自检日志目录不可写或旧会话被占用时，仍要让主窗口和独立窗口启动。
      debugPrint('ConsoleLog 初始化失败：$error');
    }
    FlutterError.onError = (details) {
      e('flutter', details.exceptionAsString(), data: details.stack);
      FlutterError.presentError(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      e('zone', '$error', data: stack);
      return true;
    };
    i('app', '控制台启动', data: 'session=${store.sessionId}');
  }

  static void i(String module, String message, {Object? data}) =>
      _write('info', module, message, data);

  static void w(String module, String message, {Object? data}) =>
      _write('warning', module, message, data);

  static void e(String module, String message, {Object? data}) =>
      _write('error', module, message, data);

  static void _write(
    String level,
    String module,
    String message,
    Object? data,
  ) {
    // 写盘失败不能影响主流程。
    unawaited(
      store
          .append(level: level, module: module, message: message, data: data)
          .catchError((Object error) {
            debugPrint('ConsoleLog 写入失败：$error');
          }),
    );
    if (kDebugMode) {
      debugPrint('[console/$level/$module] $message');
    }
  }
}
