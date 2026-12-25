import 'dart:collection';
import 'dart:io';

import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/latency_stats.dart';
import '../core/net_system.dart';
import 'probe_log.dart';

/// 监测表保留短摘要，逐行详情和导出保留采样时的网络状态，不从最新一轮回填。
class MonitorLog extends ProbeLog {
  MonitorLog({this.multi = false})
    : super([
        (multi ? '轮次' : '序号', 72),
        ('状态', 106),
        if (multi) ('节点', 132),
        ('开始时间', 183),
        ('域名', 154),
        ('目标 IP', 166),
        ('往返耗时', 108),
        ('较上次', 103),
        ('连续未响应', 112),
        ('累计未响应', 145),
        ('DNS', 102),
        ('命令耗时', 108),
        ('执行耗时', 110),
        ('TTL', 62),
        ('超时', 96),
        ('间隔', 96),
        ('包大小', 84),
        ('结束时间', 183),
        ('原始回复', 400),
      ], limit: multi ? 2000 : 500);

  final bool multi;
  final _history = ListQueue<Observation>();
  int _cost = 0;
  int _segment = 0;
  bool _firstAfterGap = false;
  void gap() {
    _segment++;
    _lastAddress.clear();
    _firstAfterGap = true;
  }

  int _size(Observation r) =>
      140 +
      r.detail.length +
      r.facts.values.fold<int>(0, (n, v) => n + v.length);
  List<Observation> snapshots() => _history.toList();
  @override
  void prepend(Iterable<ProbeRow> results) {
    final rows = results.toList();
    for (final row in observations(subset: rows)) {
      final sample = _segment == 0 ? row : row.inSegment('$_segment');
      _history.add(sample);
      _cost += _size(sample);
      while (_history.length > 20000 ||
          (_history.length > 1 && _cost > 5200000)) {
        _cost -= _size(_history.removeFirst());
      }
    }
    _firstAfterGap = false;
    super.prepend(rows);
  }

  final _lastAddress = <String, String>{};

  @override
  String get detailColumn => '采样详情';

  ProbeRow reading({
    required int sequence,
    required DateTime start,
    required String host,
    required PingResult result,
    required double elapsedMs,
    required int timeout,
    required int interval,
    required LatencyStats stats,
    required int misses,
    required int threshold,
    required String diagnosis,
    String? event,
    String? comparison,
    String label = '目标',
  }) {
    final ip = result.targetIp;
    final dnsFailed = result.resolutionFailed;
    final commandFailed = result.commandFailed;
    final domain = InternetAddress.tryParse(host) == null;
    final previous = _lastAddress[host];
    final changed = domain && ip != null && previous != null && previous != ip;
    if (domain && ip != null) _lastAddress[host] = ip;
    final slow = result.ok && result.ms! > TimingKind.rtt.good;
    final state = result.ok
        ? (slow ? NetState.warn : NetState.ok)
        : NetLog.failure(result.line);
    final status = dnsFailed
        ? '解析失败'
        : commandFailed
        ? '采样失败'
        : slow
        ? '延迟偏高'
        : result.ok
        ? '成功'
        : state == NetState.timeout
        ? '超时'
        : '未响应';
    final last = stats.samples.length < 2
        ? null
        : stats.samples[stats.samples.length - 2];
    final delta = _firstAfterGap || changed || last == null || result.ms == null
        ? null
        : result.ms! - last;
    final lost = stats.sent == 0
        ? '未发起 Ping'
        : '${stats.lost}/${stats.sent}（${stats.lossPercent.toStringAsFixed(1)}%）';
    final end = start.add(Duration(microseconds: (elapsedMs * 1000).round()));
    final details = [
      '本轮判断  $diagnosis',
      if (event != null) '状态变化  $event',
      if (changed) '地址变化  $previous → $ip，本次不跨地址比较延迟',
      if (misses > 0) '中断判定  连续未响应 $misses 次，阈值 $threshold 次',
      '采样目标  $label · $host',
      if (ip != null) '实际地址  $ip · ${ip.contains(':') ? "IPv6" : "IPv4"}',
      '系统解析  ${domain ? logMs(result.resolutionMs) : "直接使用 IP，未发起解析"}',
      if (dnsFailed)
        '采样阶段  解析未完成，未执行 Ping'
      else if (commandFailed)
        '采样阶段  系统 Ping 命令执行失败'
      else
        '采样阶段  命令耗时包含进程启动和等待回复，往返耗时取自系统回包。',
      '执行耗时  ${logMs(elapsedMs)}，从采样开始到本次操作结束，未执行的阶段留空。',
      '累计未响应  $lost',
      '统计口径  ${stats.errors}，仅实际 Ping 计入丢包',
      '往返分布  最短 ${logMs(stats.min)} · 平均 ${logMs(stats.avg)} · 最长 ${logMs(stats.max)} · 抖动 ${logMs(stats.jitter)}',
      ?comparison,
      if (result.exitCode case final code?)
        '退出状态  ${code == -1 ? "命令超时或终止" : code}',
      if (result.output?.isNotEmpty == true) '命令输出  ${result.output}',
    ].join('\n');
    return ProbeRow(
      state,
      [
        '#$sequence',
        status,
        if (multi) label,
        probeStamp(start),
        domain ? host : '—',
        ip ?? '—',
        TimingValue(TimingKind.rtt, result.ms),
        delta == null ? '—' : '${delta > 0 ? "+" : ""}${logMs(delta)}',
        '$misses 次',
        lost,
        if (result.resolutionMs != null)
          TimingValue(
            TimingKind.dns,
            result.resolutionMs,
            measuredOnFailure: true,
          )
        else
          '—',
        if (result.commandMs != null)
          TimingValue(
            TimingKind.execution,
            result.commandMs,
            measuredOnFailure: true,
          )
        else
          '—',
        TimingValue(TimingKind.execution, elapsedMs, measuredOnFailure: true),
        result.ttl?.toString() ?? '—',
        '$timeout ms',
        '$interval ms',
        '默认',
        probeStamp(end),
        result.line,
      ],
      series: multi ? '$label · ${ip ?? host}' : host,
      facts: {
        '监测对象': multi ? '$label · $host' : host,
        '判断依据': diagnosis,
        '阈值': '$threshold',
        if (domain) 'DNS': dnsFailed ? '失败' : '成功',
        if (!dnsFailed && !commandFailed) 'Ping': result.ok ? '成功' : '失败',
        if (!dnsFailed) '命令': commandFailed ? '失败' : '成功',
        '事件': ?event,
        if (!result.ok)
          '异常阶段': dnsFailed
              ? 'DNS'
              : commandFailed
              ? '本机命令'
              : 'ICMP',
      },
      detail: details,
    );
  }
}
