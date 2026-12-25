import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../core/app_features.dart';
import '../core/app_support_paths.dart';

enum ConsolePanel {
  logs('App端日志'),
  device('硬件设备'),
  protocols('协议调试'),
  maintenance('翻译维护'),
  packaging('打包上传'),
  network('网络工具'),
  translation('翻译协作'),
  notes('工具');

  const ConsolePanel(this.label);
  final String label;

  bool get enabled => switch (this) {
    logs => true,
    notes => !AppFeatures.logsOnly,
    device => AppFeatures.deviceLog,
    network || protocols => AppFeatures.netTools,
    packaging || maintenance => AppFeatures.workspaceTools,
    translation => AppFeatures.collaboration,
  };

  static ConsolePanel? fromArguments(List<String> arguments) {
    for (final panel in values) {
      if (panel.enabled &&
          arguments.contains('--console-panel=${panel.name}')) {
        return panel;
      }
    }
    return null;
  }
}

/// 每种功能在本机数据目录中持有一把系统文件锁。进程退出或崩溃时系统释放锁。
/// 唤醒请求只传递聚焦信号，不开放额外网络端口。
class PanelWindows {
  PanelWindows(this.directory);
  final Directory directory;
  static final shared = PanelWindows(
    AppSupportPaths.directory('panel_windows'),
  );
  ConsolePanel? current;
  RandomAccessFile? _lease;
  StreamSubscription<FileSystemEvent>? _watch;
  final _starting = <ConsolePanel>{};

  File _file(ConsolePanel panel, String suffix) =>
      File.fromUri(directory.uri.resolve('${panel.name}.$suffix'));

  RandomAccessFile? _claim(ConsolePanel panel) {
    directory.createSync(recursive: true);
    final handle = _file(panel, 'lock').openSync(mode: FileMode.append);
    try {
      handle.lockSync(FileLock.exclusive, 0, 1);
      return handle;
    } on FileSystemException catch (e) {
      handle.closeSync();
      // EAGAIN / EACCES (POSIX)，ERROR_LOCK_VIOLATION (Windows)。
      if (!const {11, 13, 35, 33}.contains(e.osError?.errorCode)) rethrow;
      return null;
    }
  }

  void _notify(ConsolePanel panel) {
    _file(
      panel,
      'focus',
    ).writeAsStringSync(DateTime.now().microsecondsSinceEpoch.toString());
  }

  bool configure(List<String> args) {
    final role = ConsolePanel.fromArguments(args);
    if (role == null) return true;
    _lease = _claim(role);
    if (_lease == null) {
      _notify(role);
      return false;
    }
    current = role;
    return true;
  }

  void listenForFocus() {
    final role = current;
    if (role == null || _watch != null) return;
    final signal = '${Platform.pathSeparator}${role.name}.focus';
    _watch = directory
        .watch()
        .where((event) => event.path.endsWith(signal))
        .listen((_) async {
          try {
            if (await windowManager.isMinimized()) {
              await windowManager.restore();
            }
            await windowManager.show();
            await windowManager.focus();
          } on Exception {
            // 关闭窗口时可能仍有一条待处理的文件事件。
          }
        });
    // 窗口管理器已初始化并能接收聚焦请求，才通知启动方。
    _file(role, 'ready').writeAsStringSync('$pid');
  }

  // macOS 上从前台主窗口主动交接焦点。仅在后台窗口调用 focus
  // 可能被系统忽略；文件信号仍负责还原最小化窗口。
  Future<void> _activate(File ready) async {
    if (!Platform.isMacOS) return;
    try {
      final owner = int.tryParse(await ready.readAsString());
      if (owner == null || owner <= 0) return;
      await const MethodChannel(
        'flutter_app_console/window',
      ).invokeMethod<bool>('activatePanel', owner);
    } on Exception {
      // 窗口刚刚关闭，或旧版本不支持原生交接。
    }
  }

  /// 只有独立窗口已就绪时才允许主窗口收起原分屏。
  Future<bool> open(ConsolePanel panel) async {
    if (panel == current || !panel.enabled || !_starting.add(panel)) {
      return false;
    }
    try {
      final ready = _file(panel, 'ready');
      final lock = _claim(panel);
      if (lock == null) {
        await _waitReady(ready);
        await _activate(ready);
        _notify(panel);
        return true;
      }
      // 复用已退出进程的 PID 时，旧的就绪文件不能代表本次启动成功。
      try {
        if (ready.existsSync()) ready.deleteSync();
      } finally {
        lock.closeSync();
      }
      final environment = {
        for (final entry in Platform.environment.entries)
          if (!entry.key.toUpperCase().startsWith('FLUTTER_ENGINE_SWITCH') &&
              entry.key != 'BIQU_TRANSLATION_COLLABORATOR')
            entry.key: entry.value,
      };
      await Process.start(
        Platform.resolvedExecutable,
        ['--console-panel=${panel.name}'],
        environment: environment,
        includeParentEnvironment: false,
        mode: ProcessStartMode.detached,
      );
      await _waitReady(ready);
      await _activate(ready);
      return true;
    } finally {
      _starting.remove(panel);
    }
  }

  Future<void> _waitReady(File ready) async {
    // 多个主窗口同时点击时，实际取得锁的可能是另一主窗口启动的进程。
    for (var i = 0; i < 80; i++) {
      if (ready.existsSync() && ready.lengthSync() > 0) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('窗口启动超时');
  }
}
