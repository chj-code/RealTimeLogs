import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import 'net_system.dart';
import 'diagnostic_report.dart';
import 'network_history.dart';
import 'net_ui.dart';
import 'probe_attempt.dart';
import 'probe_log.dart';

/// 延迟统计，供 Ping 与链路监测共用。
class LatencyStats {
  final samples = <double?>[];
  int sent = 0;
  int lost = 0;
  double? _previous;
  double? get last => samples.lastOrNull;
  double? min;
  double? max;
  double _sum = 0;
  double _jitterSum = 0;
  int _jitterCount = 0;

  static const capacity = 600;

  void add(double? ms) {
    sent++;
    samples.add(ms);
    if (samples.length > capacity) samples.removeAt(0);
    if (ms == null) {
      lost++;
      return;
    }
    if (_previous != null) {
      _jitterSum += (ms - _previous!).abs();
      _jitterCount++;
    }
    _previous = ms;
    min = min == null ? ms : (ms < min! ? ms : min);
    max = max == null ? ms : (ms > max! ? ms : max);
    _sum += ms;
  }

  int get received => sent - lost;
  double? get avg => received == 0 ? null : _sum / received;
  double? get jitter => _jitterCount == 0 ? null : _jitterSum / _jitterCount;
  double get lossPercent => sent == 0 ? 0 : lost * 100 / sent;
}

class PingTool extends StatefulWidget {
  const PingTool({super.key});

  @override
  State<PingTool> createState() => _PingToolState();
}

class _PingToolState extends State<PingTool> {
  final _host = TextEditingController();
  final _count = NetNumber('次数', '0', 1, 100000, const [
    '1',
    '4',
    '10',
    '30',
    '100',
  ], zeroLabel: '持续');
  final _size = NetNumber('数据大小 B', '', 1, 65500, const [
    '32',
    '56',
    '128',
    '512',
    '1024',
    '1400',
    '1472',
  ]);
  final _interval = NetNumber.time('间隔', '1', max: 3600000);
  final _timeout = NetNumber.time('超时', '1', min: 1);
  bool _finished = false;
  var _stats = LatencyStats();
  final _log = PingLog();
  final _pause = ProbePause();
  NetProcesses? _commands;
  late HistoryRun _run;
  int _generation = 0;
  bool _running = false;
  String _target = '';

  @override
  void dispose() {
    _generation++;
    _pause.cancel();
    _commands?.stop();
    _host.dispose();
    _count.dispose();
    _size.dispose();
    _interval.dispose();
    _timeout.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (_running) return;
    final host = requireInput(context, _host, '主机或 IP');
    if (host == null) return;
    final count = _count.read(context);
    if (count == null) return;
    final size = _size.text.trim().isEmpty ? null : _size.read(context);
    if (size == null && _size.text.trim().isNotEmpty) return;
    final interval = _interval.read(context);
    if (interval == null) return;
    final timeout = _timeout.read(context);
    if (timeout == null) return;
    _finished = false;
    _run = HistoryRun();
    final generation = ++_generation;
    _commands = NetProcesses();
    setState(() {
      _running = true;
      _target = host;
      _stats = LatencyStats();
      _log.rows.clear();
    });
    var seq = 0;
    while (mounted &&
        generation == _generation &&
        (count <= 0 || seq < count)) {
      final start = DateTime.now();
      final elapsed = Stopwatch()..start();
      final result = await NetSystem.pingOnce(
        host,
        timeout: Duration(milliseconds: timeout),
        size: size,
        processes: _commands,
      );
      if (!mounted || generation != _generation) return;
      seq++;
      setState(() {
        _stats.add(result.ms);
        _log.sample(
          seq,
          start,
          host,
          result,
          elapsed,
          timeout: timeout,
          interval: interval,
          size: size,
        );
      });
      _savePing(seq == count ? '已完成' : '采样中', finished: seq == count);
      if (seq == count) break;
      final wait = Duration(milliseconds: interval) - elapsed.elapsed;
      if (wait > Duration.zero) await _pause.wait(wait);
    }
    if (mounted && generation == _generation) {
      setState(() {
        _running = false;
        _finished = true;
      });
    }
  }

  void _savePing(String state, {required bool finished}) {
    final summary =
        '$_target · $state · 发送 ${_stats.sent} · 丢包 ${_stats.lost}（${_stats.lossPercent.toStringAsFixed(2)}%） · 平均 ${fmtMs(_stats.avg)} · 抖动 ${fmtMs(_stats.jitter)}';
    ReportScope.read(context)?.record(
      'Ping',
      finished ? '$summary\n${_log.tsv()}' : summary,
      run: _run,
      finished: finished,
      detail: '$summary\n最近 ${_log.rows.length} 次采样\n${_log.tsv()}',
    );
  }

  void _stop() {
    _generation++;
    _pause.cancel();
    _commands?.stop();
    setState(() => _running = false);
    _savePing('手动停止', finished: true);
  }

  void _clear() => setState(() {
    _stats = LatencyStats();
    _log.rows.clear();
    _target = '';
  });

  NetStatus get _status {
    final s = _stats;
    if (_running) {
      return NetStatus(
        s.lost > 0 && s.last == null ? NetState.warn : NetState.running,
        '正在 Ping $_target · 已完成 ${s.sent} 次'
        '${s.sent == 0
            ? ''
            : s.last == null
            ? ' · 最近一次丢包'
            : ' · ${fmtMs(s.last)}'}',
      );
    }
    final end = _finished ? '已完成' : '已停止';
    if (s.sent == 0) return const NetStatus.idle('未开始');
    if (s.received == 0) return NetStatus.error('$_target 全部丢包（${s.sent} 次）');
    if (s.lost > 0) {
      return NetStatus.warn(
        '$end · 丢包 ${s.lossPercent.toStringAsFixed(1)}% · 平均 ${fmtMs(s.avg)}',
      );
    }
    return NetStatus.ok('$end · ${s.sent} 次全部成功 · 平均 ${fmtMs(s.avg)}');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final s = _stats;
    return NetToolFrame(
      title: 'Ping',
      status: _status,
      description:
          '调用系统 ping 逐次发送 ICMP 回显请求。次数填 0 持续发送。数据大小为 ICMP 载荷字节数，留空用系统默认值。间隔支持 0.5 秒或 500ms。部分主机或防火墙会屏蔽 ICMP，丢包不一定代表服务不可用。',
      controls: [
        NetField(
          controller: _host,
          label: '主机或 IP',
          hint: '示例：223.5.5.5 或 www.example.com',
          width: 240,
          enabled: !_running,
          onSubmitted: (_) => _running ? null : _start(),
        ),
        _count.field(enabled: !_running, width: 100),
        _size.field(enabled: !_running, hint: '默认', width: 135),
        _interval.field(enabled: !_running),
        _timeout.field(enabled: !_running),
        _running
            ? NetButton(label: '停止', icon: Icons.stop, onPressed: _stop)
            : NetButton(label: '开始', icon: Icons.play_arrow, onPressed: _start),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _running || s.sent == 0 ? null : _clear,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              NetStat('已发送', '${s.sent}'),
              NetStat('已接收', '${s.received}'),
              NetStat(
                '丢包率',
                '${s.lossPercent.toStringAsFixed(1)}%',
                color: s.lost > 0 ? scheme.error : null,
              ),
              NetStat('最新', fmtMs(s.last)),
              NetStat('最小', fmtMs(s.min)),
              NetStat('平均', fmtMs(s.avg)),
              NetStat('最大', fmtMs(s.max)),
              NetStat('抖动', fmtMs(s.jitter)),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: NetSplit(
              initial: 0.4,
              minFirst: 90,
              first: NetPanel(
                child: LatencyChart(samples: s.samples, height: null),
              ),
              second: ProbeLogTable(
                _log,
                title: 'Ping 日志',
                onClear: _running || _log.rows.isEmpty
                    ? null
                    : () => setState(_log.rows.clear),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Hop {
  _Hop(this.hop, this.address, {this.unanswered = false});

  final int hop;
  final String? address;

  /// 路由追踪没有到达目标时追加的目标行。
  final bool unanswered;
  String? hostName;
  final stats = LatencyStats();
}

/// 仿 PingPlotter：先追踪路由，再对每一跳持续 ping，观察哪一跳开始丢包或变慢。
class TraceMonitorTool extends StatefulWidget {
  const TraceMonitorTool({super.key});

  @override
  State<TraceMonitorTool> createState() => _TraceMonitorToolState();
}

class _TraceMonitorToolState extends State<TraceMonitorTool> {
  final _host = TextEditingController();
  final _hops = <_Hop>[];
  final _interval = NetNumber.time('采样间隔', '2', min: 500, max: 3600000);
  final _samples = NetNumber('采样轮数', '0', 1, 10000, const [
    '1',
    '5',
    '10',
    '30',
    '60',
  ], zeroLabel: '持续');
  final _timeout = NetNumber.time('采样超时', '2', min: 1);
  int _round = 0;
  final _samplesLog = ProbeLog(const [
    ('轮次', 72),
    ('状态', 84),
    ('采样时间', 180),
    ('跳数', 65),
    ('地址', 180),
    ('往返耗时', 120),
    ('TTL', 62),
    ('系统回复', 440),
  ], limit: 2000);

  bool _monitor = true;
  bool _tracing = false;
  bool _sampling = false;
  String? _target;
  String? _error;
  int? _selected;
  final _pause = ProbePause();
  NetProcesses? _commands;
  late HistoryRun _run;
  int _generation = 0;
  DateTime? _startedAt;

  @override
  void dispose() {
    _generation++;
    _pause.cancel();
    _commands?.stop();
    _host.dispose();
    _samples.dispose();
    _interval.dispose();
    _timeout.dispose();
    super.dispose();
  }

  bool get _busy => _tracing || _sampling;

  Future<void> _start() async {
    if (_busy) return;
    final host = requireInput(context, _host, '主机或 IP');
    if (host == null) return;
    final rounds = _monitor ? _samples.read(context) : 0;
    if (rounds == null) return;
    final interval = _monitor ? _interval.read(context) : 0;
    if (interval == null) return;
    final timeout = _monitor ? _timeout.read(context) : 0;
    if (timeout == null) return;
    _run = HistoryRun();
    final generation = ++_generation;
    _commands = NetProcesses();
    setState(() {
      _round = 0;
      _samplesLog.rows.clear();
      _hops.clear();
      _tracing = true;
      _sampling = false;
      _error = null;
      _selected = null;
      _target = null;
      _startedAt = DateTime.now();
    });
    try {
      final addresses = await InternetAddress.lookup(host);
      final target = addresses
          .firstWhere(
            (a) => a.type == InternetAddressType.IPv4,
            orElse: () => addresses.first,
          )
          .address;
      if (!mounted || generation != _generation) return;
      setState(() => _target = target);
      await for (final hop in NetSystem.traceroute(
        target,
        processes: _commands,
      )) {
        if (!mounted || generation != _generation) return;
        final entry = _Hop(hop.hop, hop.address);
        for (final t in hop.times) {
          entry.stats.add(t);
        }
        if (hop.times.isEmpty) entry.stats.add(null);
        setState(() => _hops.add(entry));
        _resolveName(entry);
        if (hop.address == target) break;
      }
      if (!mounted || generation != _generation) return;
      while (_hops.isNotEmpty && _hops.last.address == null) {
        _hops.removeLast();
      }
      if (_hops.every((h) => h.address != target)) {
        final entry = _Hop(
          (_hops.isEmpty ? 0 : _hops.last.hop) + 1,
          target,
          unanswered: true,
        );
        _hops.add(entry);
        _resolveName(entry);
      }
    } catch (e) {
      if (mounted && generation == _generation) {
        setState(() {
          _error = errorText(e);
          _tracing = false;
        });
        ReportScope.read(
          context,
        )?.record('链路监测', '$host · 失败 · $_error', run: _run);
      }
      return;
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _tracing = false;
      _selected = _hops.length - 1;
      _sampling = _monitor;
    });
    ReportScope.read(
      context,
    )?.record('链路监测', _report(), run: _run, finished: !_sampling);
    if (_monitor) unawaited(_sampleLoop(generation, rounds, interval, timeout));
  }

  Future<void> _sampleLoop(
    int generation,
    int rounds,
    int interval,
    int timeout,
  ) async {
    while (mounted && generation == _generation) {
      final elapsed = Stopwatch()..start();
      final start = DateTime.now();
      final targets = _hops.where((h) => h.address != null).toList();
      final results = await Future.wait([
        for (final hop in targets)
          NetSystem.pingOnce(
            hop.address!,
            processes: _commands,
            timeout: Duration(milliseconds: timeout),
          ),
      ]);
      if (!mounted || generation != _generation) return;
      setState(() {
        _round++;
        if (_round == rounds) _sampling = false;
        _samplesLog.prepend([
          for (final (i, r) in results.indexed)
            ProbeRow(r.ok ? NetState.ok : NetLog.failure(r.line), [
              '$_round',
              r.ok ? '成功' : '丢包',
              probeStamp(start),
              '${targets[i].hop}',
              targets[i].address!,
              logMs(r.ms),
              r.ttl?.toString() ?? '—',
              r.line,
            ]),
        ]);
        for (var i = 0; i < targets.length; i++) {
          targets[i].stats.add(results[i].ms);
        }
      });
      ReportScope.read(context)?.record(
        '链路监测',
        _report(samples: !_sampling),
        run: _run,
        finished: !_sampling,
      );
      if (!_sampling) return;
      final wait = Duration(milliseconds: interval) - elapsed.elapsed;
      if (wait > Duration.zero) await _pause.wait(wait);
    }
  }

  Future<void> _resolveName(_Hop hop) async {
    final address = hop.address;
    if (address == null) return;
    try {
      final reversed = await InternetAddress(
        address,
      ).reverse().timeout(const Duration(seconds: 3));
      if (reversed.host != address && mounted) {
        setState(() => hop.hostName = reversed.host);
      }
    } catch (_) {}
  }

  void _stop() {
    _generation++;
    _pause.cancel();
    _commands?.stop();
    setState(() {
      _tracing = false;
      _sampling = false;
    });
    ReportScope.read(context)?.record("链路监测", "手动停止\n${_report()}", run: _run);
  }

  void _clear() => setState(() {
    _hops.clear();
    _samplesLog.rows.clear();
    _target = null;
    _selected = null;
    _error = null;
    _startedAt = null;
  });

  NetStatus get _status {
    if (_error != null) return NetStatus.error('失败：$_error');
    if (_tracing) {
      return NetStatus.running(
        '正在追踪路由 ${_target ?? ''} · 已发现 ${_hops.length} 跳',
      );
    }
    final reached = _hops.isNotEmpty && !_hops.last.unanswered;
    final last = _hops.isEmpty ? null : _hops.last.stats;
    if (_sampling) {
      final lossy = last != null && last.lossPercent > 0;
      return NetStatus(
        lossy ? NetState.warn : NetState.running,
        '监测中 · ${_hops.length} 跳 · 已采样 $_round 轮'
        '${lossy ? ' · 目标丢包 ${last.lossPercent.toStringAsFixed(1)}%' : ''}',
      );
    }
    if (_hops.isEmpty) return const NetStatus.idle('未开始');
    final end = _round == 0 ? '追踪结束' : '采样结束 · $_round 轮';
    return reached
        ? NetStatus.ok('$end · ${_hops.length} 跳到达目标')
        : NetStatus.warn('$end · 目标未响应路由追踪');
  }

  String _report({bool samples = true}) {
    final buffer = StringBuffer()
      ..writeln('链路监测：${_host.text.trim()}（$_target）')
      ..writeln('开始时间：${_startedAt ?? '-'}')
      ..writeln('跳数,地址,主机名,发送,丢包%,最新ms,平均ms,最小ms,最大ms,抖动ms');
    for (final hop in _hops) {
      final s = hop.stats;
      String n(double? v) => v == null ? '' : v.toStringAsFixed(1);
      buffer.writeln(
        '${hop.hop},${hop.address ?? '*'},${hop.hostName ?? ''},${s.sent},'
        '${s.lossPercent.toStringAsFixed(1)},${n(s.last)},${n(s.avg)},${n(s.min)},${n(s.max)},${n(s.jitter)}',
      );
    }
    if (samples && _samplesLog.rows.isNotEmpty) {
      buffer
        ..writeln('最近 ${_samplesLog.rows.length} 条逐跳采样')
        ..writeln(_samplesLog.tsv());
    }
    return buffer.toString();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _selected != null && _selected! < _hops.length
        ? _hops[_selected!]
        : null;
    final peak = _hops
        .map((h) => h.stats.avg ?? 0)
        .fold<double>(1, (a, b) => max(a, b));
    return NetToolFrame(
      title: '链路监测',
      status: _status,
      description:
          '先追踪到目标的每一跳路由，再逐轮测量各跳延迟。轮数填 0 持续监测，追踪本身不计入轮数。'
          '中间路由器常限制 ICMP 回复速率，某一跳丢包而之后各跳正常时，通常不是真实故障。',
      controls: [
        NetField(
          controller: _host,
          label: '目标主机或 IP',
          hint: '示例：www.example.com',
          width: 260,
          enabled: !_busy,
          onSubmitted: (_) => _busy ? null : _start(),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: _monitor,
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _monitor = v ?? true),
            ),
            const Text('追踪后采样', style: TextStyle(fontSize: 13)),
          ],
        ),
        if (_monitor) ...[
          _samples.field(enabled: !_busy),
          _interval.field(enabled: !_busy, width: 145),
          _timeout.field(enabled: !_busy, width: 145),
        ],
        _busy
            ? NetButton(label: '停止', icon: Icons.stop, onPressed: _stop)
            : NetButton(label: '开始', icon: Icons.play_arrow, onPressed: _start),
        NetButton(
          label: '采样日志',
          primary: false,
          icon: Icons.table_rows_outlined,
          onPressed: _samplesLog.rows.isEmpty
              ? null
              : () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    content: SizedBox(
                      width: 980,
                      height: 480,
                      child: ProbeLogTable(_samplesLog, title: '逐跳采样'),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                ),
        ),
        NetButton(
          label: '复制 CSV 报告',
          icon: Icons.copy,
          primary: false,
          onPressed: _hops.isEmpty
              ? null
              : () => copyText(context, _report(samples: false)),
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || _hops.isEmpty ? null : _clear,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: NetSplit(
              initial: 0.66,
              minFirst: 120,
              minSecond: 110,
              first: NetPanel(
                padding: 0,
                child: Column(
                  children: [
                    _hopRow(context, null, peak, header: true),
                    Divider(height: 1, color: scheme.outline),
                    Expanded(
                      child: _hops.isEmpty
                          ? Center(
                              child: Text(
                                _tracing ? '等待第一跳…' : '输入目标后点击开始',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            )
                          : ListView.builder(
                              itemCount: _hops.length,
                              itemExtent: 34,
                              itemBuilder: (context, index) => Material(
                                color: index == _selected
                                    ? scheme.primary.withValues(alpha: 0.12)
                                    : Colors.transparent,
                                child: InkWell(
                                  onTap: () =>
                                      setState(() => _selected = index),
                                  child: _hopRow(context, _hops[index], peak),
                                ),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
              second: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    selected == null
                        ? '选择一跳查看延迟时间线'
                        : '第 ${selected.hop} 跳 ${selected.address ?? '*'} · 时间线（红色为丢包）',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: NetPanel(
                      child: LatencyChart(
                        samples: selected?.stats.samples ?? const [],
                        height: null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _hopRow(
    BuildContext context,
    _Hop? hop,
    double peak, {
    bool header = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final s = hop?.stats;
    final silent = hop != null && hop.address == null;
    final loss = s?.lossPercent ?? 0;
    TextStyle style([Color? color]) => TextStyle(
      fontSize: 12,
      fontWeight: header ? FontWeight.w600 : FontWeight.w400,
      color: header ? scheme.onSurfaceVariant : color,
    );
    Widget cell(String text, int flex, [Color? color]) => Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Text(text, overflow: TextOverflow.ellipsis, style: style(color)),
      ),
    );
    final lossColor = silent
        ? null
        : loss >= 10
        ? scheme.error
        : loss > 0
        ? const Color(0xFFD4890A)
        : null;
    return SizedBox(
      height: header ? 32 : 34,
      child: Row(
        children: [
          cell(header ? '跳' : '${hop!.hop}', 1),
          cell(
            header
                ? '地址'
                : silent
                ? '*（无响应）'
                : hop!.unanswered
                ? '${hop.address}（目标）'
                : hop.address!,
            4,
          ),
          cell(header ? '主机名' : hop!.hostName ?? '', 5),
          cell(
            header
                ? '丢包'
                : silent
                ? '—'
                : '${loss.toStringAsFixed(1)}%',
            2,
            lossColor,
          ),
          cell(
            header
                ? '发送'
                : silent
                ? '—'
                : '${s!.sent}',
            2,
          ),
          cell(header ? '最新' : fmtMs(s!.last), 2),
          cell(header ? '平均' : fmtMs(s!.avg), 2),
          cell(header ? '最小' : fmtMs(s!.min), 2),
          cell(header ? '最大' : fmtMs(s!.max), 2),
          Expanded(
            flex: 5,
            child: header
                ? Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text('平均延迟', style: style()),
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(
                        value: (s!.avg ?? 0) / peak,
                        minHeight: 8,
                        backgroundColor: scheme.surfaceContainerHighest,
                        color: lossColor ?? scheme.primary,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
