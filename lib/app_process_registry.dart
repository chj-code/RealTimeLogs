import 'dart:async';
import 'dart:io';

import 'console_log/console_log.dart';

/// 全局长驻子进程登记表。
///
/// App 退出（窗口关闭 / 引擎销毁）时，Flutter 自身的 dispose 链可能来不及
/// 完成异步清理，导致 Process.start 拉起的 Python / 工具子进程残留，占用串口。
/// 所有长期运行的子进程在启动后调用 [register]，退出时调用 [unregister]；
/// 关闭窗口前统一调用 [killAllSync] 通知退出，避免遗留子进程。
///
/// 这是应用层兜底；脚本侧还带父进程守护（--managed），双重保障。
class AppProcessRegistry {
  AppProcessRegistry._();

  static final AppProcessRegistry instance = AppProcessRegistry._();

  final Map<int, _Entry> _entries = {};
  bool _shuttingDown = false;

  /// App 是否正处于退出清理阶段。服务此后不应再拉起新进程，也不应因
  /// 进程被 kill 触发的错误回调去 setState（引擎可能已销毁）。
  bool get shuttingDown => _shuttingDown;

  void register(Process process, String tag) {
    if (_shuttingDown) {
      // 退出阶段不接受新进程，立即杀掉，防止竞态残留。
      _kill(process, tag);
      return;
    }
    _entries[process.pid] = _Entry(process, tag);
  }

  void unregister(int pid) => _entries.remove(pid);

  /// 同步通知所有登记进程退出，不等待退出码。用于窗口关闭等必须立即返回的场景。
  ///
  /// Process.kill() 本身是同步的（发信号），因此这里刻意不使用 await；即便
  /// 引擎马上退出，信号也已发出。真正的回收由脚本父进程守护 + 内核完成。
  void killAllSync() {
    _shuttingDown = true;
    if (_entries.isEmpty) return;
    final snapshot = List<_Entry>.from(_entries.values);
    _entries.clear();
    for (final entry in snapshot) {
      _kill(entry.process, entry.tag);
    }
  }

  void _kill(Process process, String tag) {
    try {
      if (tag == 'flash') {
        // 让桥接器清理 esptool 子进程。直接杀桥接器会留下仍在写入的工具。
        unawaited(
          process.stdin.close().catchError((Object error) {
            ConsoleLog.w('process-registry', '通知烧录工具停止失败', data: error);
          }),
        );
        return;
      }
      if (!process.kill()) {
        ConsoleLog.w(
          'process-registry',
          '进程可能已退出',
          data: '$tag#${process.pid}',
        );
      }
    } catch (error) {
      ConsoleLog.w('process-registry', '强杀失败', data: '$tag: $error');
    }
  }
}

class _Entry {
  const _Entry(this.process, this.tag);

  final Process process;
  final String tag;
}
