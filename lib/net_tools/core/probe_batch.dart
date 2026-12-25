import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import 'probe_attempt.dart';

/// 串行执行同一目标的多轮检测，下一轮从上一轮结束后计时。
class ProbeBatch {
  ProbeBatch(String defaultTimeout, {String? timeoutKey})
    : timeout = NetNumber.time(
        '超时',
        defaultTimeout,
        min: 1,
        max: 120000,
        timeoutKey: timeoutKey,
      );
  final count = NetNumber('次数', '1', 1, 1000, const [
    '1',
    '3',
    '5',
    '10',
    '30',
    '60',
    '100',
  ]);
  final interval = NetNumber.time('间隔', '1', min: 250, max: 3600000);
  final NetNumber timeout;
  int _generation = 0;
  late DateTime startedAt;
  final _clock = Stopwatch();
  double get elapsedMs => _clock.elapsedMicroseconds / 1000;
  int _total = 0;
  int _finished = 0;
  int _errors = 0;
  int _warnings = 0;
  final _lines = <({String text, NetState state})>[];

  // 仅着色检测记录和末轮状态行。响应头、正文、DNS 记录保留原文。
  LogLineState get logState {
    // 一次检测可能有多行错误信息，按原文中的换行逐行对应，避免后续结果错位。
    final states = <NetState>[
      if (_total > 1)
        for (final entry in _lines) ...[
          entry.state,
          for (final _ in '\n'.allMatches(entry.text)) entry.state,
        ],
    ];
    return (index, line) {
      if (states.isNotEmpty) {
        if (index == 0) return NetLog.line(0, line);
        if (index <= states.length) return states[index - 1];
        index -= states.length + 2;
      }
      if (index == 0 || (index == 1 && line.startsWith('状态 '))) {
        return NetLog.line(index, line);
      }
      return null;
    };
  }

  ProbeAttempt? _attempt;
  VoidCallback? _onInterrupted;
  bool get checking => _attempt != null;
  final _pause = ProbePause();
  bool busy = false;
  NetStatus? status;

  List<Widget> get controls => [
    count.field(enabled: !busy, width: 100),
    interval.field(enabled: !busy),
    timeout.field(enabled: !busy),
  ];

  String get summary =>
      '$_finished/$_total · 正常 ${_finished - _errors - _warnings} · 提醒 $_warnings · 失败 $_errors';
  String get history => _total <= 1 || _lines.isEmpty
      ? ''
      : '$summary · 最近 ${_lines.length} 次\n${_lines.map((e) => e.text).join("\n")}\n\n';
  void clear() {
    _lines.clear();
    _finished = _errors = _warnings = 0;
    status = null;
  }

  void stop() {
    if (!busy) return;
    busy = false;
    _generation++;
    _pause.cancel();
    _clock.stop();
    _onInterrupted?.call();
    _onInterrupted = null;
    _attempt?.cancel();
    _attempt = null;
    status = NetStatus.warn('已停止 · $summary');
  }

  void dispose() {
    _onInterrupted = null;
    stop();
    count.dispose();
    interval.dispose();
    timeout.dispose();
  }

  Future<void> start(
    BuildContext context, {
    required VoidCallback refresh,
    required Future<NetStatus> Function(ProbeAttempt, Duration) check,
    required void Function(String) onError,
    required VoidCallback reset,
    void Function(int round, int total, NetStatus result)? onResult,
  }) async {
    if (busy) return;
    final times = count.read(context);
    if (times == null) return;
    final pause = times == 1 ? 0 : interval.read(context);
    if (pause == null) return;
    final limit = timeout.read(context);
    if (limit == null) return;
    final duration = Duration(milliseconds: limit);
    final id = ++_generation;
    clear();
    _total = times;
    busy = true;
    for (var i = 1; i <= times; i++) {
      reset();
      startedAt = DateTime.now();
      _clock
        ..reset()
        ..start();
      final attempt = ProbeAttempt();
      _onInterrupted = () =>
          onResult?.call(i, times, const NetStatus.warn('手动停止 · 本轮未完成'));
      _attempt = attempt;
      status = NetStatus.running('正在检测 $i/$times · 失败 $_errors');
      refresh();
      final stamp = startedAt.toIso8601String().substring(11, 23);
      NetStatus result;
      try {
        result = await attempt.run(duration, () => check(attempt, duration));
      } catch (e) {
        if (id != _generation) return;
        final message = errorText(e);
        onError(message);
        result = NetStatus.error(message);
      }
      if (id != _generation) return;
      _attempt = null;
      _onInterrupted = null;
      _clock.stop();
      onResult?.call(i, times, result);
      _finished++;
      final state = NetLog.status(result);
      if (state == NetState.error || state == NetState.timeout) _errors++;
      if (state == NetState.warn) _warnings++;
      _lines.insert(0, (text: '#$i  $stamp  ${result.text}', state: state));
      if (_lines.length > 100) _lines.removeLast();
      if (i == times) {
        busy = false;
        status = times == 1
            ? result
            : NetStatus(
                _errors == times
                    ? NetState.error
                    : _errors + _warnings > 0
                    ? NetState.warn
                    : NetState.ok,
                '已完成 · $summary',
              );
        refresh();
        return;
      }
      status = NetStatus.running('等待下轮 · $summary');
      refresh();
      await _pause.wait(Duration(milliseconds: pause));
      if (id != _generation) return;
    }
  }
}
