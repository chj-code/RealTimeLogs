import 'dart:async';

/// 一轮检测独立持有网络资源。取消或到期后，迟到的连接也要立即释放。
class ProbeAttempt {
  void Function()? _release;
  final _cancel = Completer<void>();
  bool get active => !_cancel.isCompleted;

  void attach(void Function() release) {
    if (!active) {
      release();
      throw StateError('检测已停止');
    }
    _release = release;
  }

  void cancel() {
    if (!active) return;
    _cancel.complete();
    _release?.call();
    _release = null;
  }

  Future<T> run<T>(Duration timeout, Future<T> Function() action) async {
    try {
      return await Future.any<T>([
        Future.sync(action),
        _cancel.future.then<T>((_) => throw StateError('检测已停止')),
      ]).timeout(
        timeout,
        onTimeout: () =>
            throw TimeoutException('检测超时（${timeout.inMilliseconds} ms）'),
      );
    } finally {
      cancel();
    }
  }
}

/// 间隔可被立即取消，防止长间隔的计时器在页面关闭后继续持有状态。
class ProbePause {
  Timer? _timer;
  Completer<void>? _pending;

  Future<void> wait(Duration duration) {
    cancel();
    final done = Completer<void>();
    _pending = done;
    _timer = Timer(duration, cancel);
    return done.future;
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _pending?.complete();
    _pending = null;
  }
}
