import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/latency_stats.dart';
import '../core/net_parsers.dart';
import '../core/net_system.dart';
import '../core/probe_attempt.dart';
import '../logs/probe_log.dart';
import 'ip_geo.dart';
import 'ip_geo_dialog.dart';
import 'route_probe_settings.dart';

class PingTool extends StatefulWidget {
  final TextEditingController? target;
  const PingTool({super.key, this.target});

  @override
  State<PingTool> createState() => _PingToolState();
}

class _PingToolState extends State<PingTool> {
  late final _host = widget.target ?? TextEditingController();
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
  final _timeout = NetNumber.time('超时', '1', min: 1, timeoutKey: 'ping');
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
    if (widget.target == null) _host.dispose();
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
        _stats.record(result);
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
        '$_target · $state · ${_stats.errors} · 发送 ${_stats.sent} · 丢包 ${_stats.lost}（${_stats.lossPercent.toStringAsFixed(2)}%） · 平均 ${fmtMs(_stats.avg)} · 抖动 ${fmtMs(_stats.jitter)}';
    ReportScope.read(context)?.record(
      'Ping',
      finished ? '$summary\n${_log.tsv()}' : summary,
      run: _run,
      finished: finished,
      observations: () => _log.observations(fallback: _target),
      trends: () => _log.trends(fallback: _target),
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
        '正在 Ping $_target · 已完成 ${s.attempts} 次'
        '${s.sent == 0
            ? ''
            : s.last == null
            ? ' · 最近一次未获有效回复'
            : ' · ${fmtMs(s.last)}'}',
      );
    }
    final end = _finished ? '已完成' : '已停止';
    if (s.attempts == 0) return const NetStatus.idle('未开始');
    if (s.attempts > s.sent) {
      return NetStatus.warn('$end · ${s.errors} · 实发 ${s.sent} · 丢包 ${s.lost}');
    }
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
      minBodyHeight: 355,
      modeBusy: _running,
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
        if (_log.rows.isNotEmpty)
          AnalysisButton(() => _log.observations(fallback: _target)),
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
          onPressed: _running || s.attempts == 0 ? null : _clear,
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectionArea(
            child: Wrap(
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
                NetStat.timed('最新', TimingValue(TimingKind.rtt, s.last)),
                NetStat.timed('最小', TimingValue(TimingKind.rtt, s.min)),
                NetStat.timed('平均', TimingValue(TimingKind.rtt, s.avg)),
                NetStat.timed('最大', TimingValue(TimingKind.rtt, s.max)),
                NetStat.timed('抖动', TimingValue(TimingKind.jitter, s.jitter)),
              ],
            ),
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
  _Hop(this.hop, this.address, {this.unanswered = false, this.probe});
  final TraceHop? probe;
  String get number => unanswered ? '目标' : '$hop';
  String get label => unanswered ? '目标（单独 Ping）' : '第 $hop 跳';

  final int hop;
  final String? address;

  /// 路由追踪没有到达目标时追加的目标行。
  final bool unanswered;
  String? hostName;
  IpGeo? offline;
  IpGeo? online;
  final routeStats = LatencyStats();
  final pingStats = LatencyStats();
  LatencyStats get stats => pingStats.attempts > 0 ? pingStats : routeStats;
  double? lastPing;
}

/// 仿 PingPlotter：先追踪路由，再对每一跳持续 ping，观察哪一跳开始丢包或变慢。
class TraceMonitorTool extends StatefulWidget {
  final TextEditingController? target;
  const TraceMonitorTool({super.key, this.target});

  @override
  State<TraceMonitorTool> createState() => _TraceMonitorToolState();
}

class _TraceMonitorToolState extends State<TraceMonitorTool> {
  late final _host = widget.target ?? TextEditingController();
  final _hops = <_Hop>[];
  RouteProbeOptions _options = RouteProbeSettings.initial('routeHop');
  RouteProbeOptions _used = const RouteProbeOptions();
  final _dnsTimeout = NetNumber.time('解析超时', '3', timeoutKey: 'routeDns');
  Duration _dnsLimit = const Duration(seconds: 3);
  int get _hopCount => _hops.where((h) => !h.unanswered).length;
  final _interval = NetNumber.time('采样间隔', '2', min: 500, max: 3600000);
  final _samples = NetNumber('采样轮数', '0', 1, 10000, const [
    '1',
    '5',
    '10',
    '30',
    '60',
  ], zeroLabel: '持续');
  final _timeout = NetNumber.time('采样超时', '2', min: 1, timeoutKey: 'routePing');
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
  bool _onlineGeo = false;
  bool _geoBusy = false;
  String? _geoError;
  Ip2RegionStatus _dbStatus = Ip2RegionStore.status;
  bool _dbChecking = false;
  bool _dbDownloading = false;
  bool _dbCancel = false;
  double? _dbProgress;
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
    if (widget.target == null) _host.dispose();
    _samples.dispose();
    _dnsTimeout.dispose();
    _interval.dispose();
    _timeout.dispose();
    super.dispose();
  }

  bool get _busy => _tracing || _sampling;

  Future<void> _start() async {
    if (_busy) return;
    final host = requireInput(context, _host, '主机或 IP');
    if (host == null) return;
    final dnsMs = _dnsTimeout.read(context);
    if (dnsMs == null) return;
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
      _used = _options;
      _dnsLimit = Duration(milliseconds: dnsMs);
      _tracing = true;
      _sampling = false;
      _error = null;
      _selected = null;
      _target = null;
      _geoError = null;
      _startedAt = DateTime.now();
    });
    final locating = <Future<void>>[];
    try {
      final addresses = await InternetAddress.lookup(host).timeout(
        _dnsLimit,
        onTimeout: () => throw TimeoutException('目标域名解析超时（$dnsMs ms）'),
      );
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
        options: _used,
        processes: _commands,
      )) {
        if (!mounted || generation != _generation) return;
        final entry = _Hop(hop.hop, hop.address, probe: hop);
        for (final t in hop.samples) {
          entry.routeStats.add(t);
        }
        setState(() => _hops.add(entry));
        _resolveName(entry);
        locating.add(_locate(entry));
        if (hop.address == target) break;
      }
      if (!mounted || generation != _generation) return;
      // 保留真实的末段星号。独立 Ping 目标是附加采样，不得当成下一跳。
      if (_monitor && _hops.every((h) => h.address != target)) {
        final entry = _Hop(0, target, unanswered: true);
        _hops.add(entry);
        _resolveName(entry);
        locating.add(_locate(entry));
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
    // 报告和历史要带上归属地，先等离线定位完成；在线查询期间仍算追踪中，「停止」可用。
    await Future.wait(locating.map((f) => f.catchError((Object _) {})));
    if (_onlineGeo) await _lookupOnline();
    if (!mounted || generation != _generation) return;
    setState(() {
      _tracing = false;
      _selected = _hops.isEmpty ? null : _hops.length - 1;
      _sampling = _monitor;
    });
    ReportScope.read(context)?.record(
      '链路监测',
      _report(),
      run: _run,
      finished: !_sampling,
      observations: _observations,
    );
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
            ProbeRow(
              r.ok ? NetState.ok : NetLog.failure(r.line),
              [
                '$_round',
                r.ok
                    ? '成功'
                    : r.commandFailed
                    ? '采样失败'
                    : '丢包',
                probeStamp(start),
                targets[i].number,
                targets[i].address!,
                TimingValue(TimingKind.rtt, r.ms),
                r.ttl?.toString() ?? '—',
                r.line,
              ],
              series: '${targets[i].label} · ${targets[i].address}',
              facts: {
                if (targets[i].lastPing != null && r.ms != null)
                  '较上次 Ping':
                      '${(r.ms! - targets[i].lastPing!).toStringAsFixed(2)} ms',
                '探测方式': '对已知地址单独 Ping，不代表重新追踪路径',
                '命令': r.commandFailed ? '失败' : '成功',
                if (!r.commandFailed) 'Ping': r.ok ? '成功' : '失败',
                if (!r.ok) '异常阶段': r.commandFailed ? '本机命令' : 'ICMP',
                if (!r.ok && !r.commandFailed)
                  '判断依据': results.skip(i + 1).any((v) => v.ok)
                      ? '同轮有后续地址响应，该节点可能限制回包，无法据此认定转发中断。'
                      : '同轮无后续响应，需对照目标服务判断。',
              },
              detail: r.output ?? '',
            ),
        ]);
        for (var i = 0; i < targets.length; i++) {
          targets[i].lastPing = results[i].ms;
          targets[i].pingStats.record(results[i]);
        }
      });
      ReportScope.read(context)?.record(
        '链路监测',
        _report(samples: !_sampling),
        run: _run,
        finished: !_sampling,
        observations: _observations,
        trends: () => _samplesLog.trends(),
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
      ).reverse().timeout(_dnsLimit);
      if (reversed.host != address && mounted) {
        setState(() => hop.hostName = reversed.host);
      }
    } catch (_) {}
  }

  Future<void> _locate(_Hop hop) async {
    final address = hop.address;
    if (address == null) return;
    final geo = await IpGeoLookup.offline(address);
    if (!mounted) return;
    setState(() {
      hop.offline = geo;
      _dbStatus = Ip2RegionStore.status;
    });
  }

  Future<void> _lookupOnline() async {
    final hops = _hops.where((h) => h.address != null).toList();
    if (hops.isEmpty || _geoBusy) return;
    setState(() {
      _geoBusy = true;
      _geoError = null;
    });
    try {
      final found = await IpGeoLookup.online(hops.map((h) => h.address!));
      if (!mounted) return;
      setState(() {
        for (final h in hops) {
          h.online = found[h.address];
        }
      });
    } catch (e) {
      if (mounted) setState(() => _geoError = '在线位置查询失败：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _geoBusy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    if (Ip2RegionStore.installed) _checkDb();
  }

  /// 使用前先校验离线库完整性，结果同时决定按钮和提示。
  Future<void> _checkDb() async {
    setState(() => _dbChecking = true);
    await Ip2RegionStore.load();
    if (!mounted) return;
    setState(() {
      _dbChecking = false;
      _dbStatus = Ip2RegionStore.status;
    });
  }

  Future<void> _installDb() async {
    setState(() {
      _dbDownloading = true;
      _dbCancel = false;
      _dbProgress = null;
      _geoError = null;
    });
    try {
      await Ip2RegionStore.install(
        cancelled: () => _dbCancel || !mounted,
        onProgress: (received, total) {
          if (mounted && total != null) {
            setState(() => _dbProgress = received / total);
          }
        },
      );
      if (!mounted) return;
      setState(() => _dbStatus = Ip2RegionStore.status);
      _relocate();
    } catch (e) {
      if (mounted && !isInstallCancelled(e)) {
        setState(() => _geoError = '离线 IP 库下载失败：${errorText(e)}');
      }
    } finally {
      if (mounted) setState(() => _dbDownloading = false);
    }
  }

  Future<void> _manageDb() async {
    final action = await showIpDbDialog(context);
    if (!mounted) return;
    switch (action) {
      case IpDbAction.download:
        await _installDb();
      case IpDbAction.remove:
        await Ip2RegionStore.remove();
        if (!mounted) return;
        setState(() => _dbStatus = Ip2RegionStore.status);
        _relocate();
      case null:
        setState(() => _dbStatus = Ip2RegionStore.status);
    }
  }

  void _relocate() {
    for (final hop in _hops) {
      _locate(hop);
    }
  }

  IpGeo? _geo(_Hop hop) {
    final offline = hop.offline;
    if (offline == null) return _onlineGeo ? hop.online : null;
    return IpGeoLookup.merge(offline, _onlineGeo ? hop.online : null);
  }

  RouteAnalysis _analysis() => RouteAnalysis.of([
    for (final h in _hops)
      if (!h.unanswered)
        RouteNode(h.hop, h.address, h.routeStats.min, _geo(h), probe: h.probe),
  ]);

  void _stop() {
    _generation++;
    _pause.cancel();
    _commands?.stop();
    setState(() {
      _tracing = false;
      _sampling = false;
    });
    ReportScope.read(context)?.record(
      "链路监测",
      "手动停止\n${_report()}",
      run: _run,
      observations: _observations,
      trends: () => _samplesLog.trends(),
    );
  }

  void _clear() => setState(() {
    _generation++;
    _hops.clear();
    _samplesLog.rows.clear();
    _target = null;
    _selected = null;
    _error = null;
    _geoError = null;
    _startedAt = null;
  });

  NetStatus get _status {
    if (_error != null) return NetStatus.error('失败：$_error');
    if (_tracing) {
      return NetStatus.running('正在追踪路由 ${_target ?? ''} · 已探测 $_hopCount 跳');
    }
    final reached =
        _hops.isNotEmpty &&
        !_hops.last.unanswered &&
        _hops.last.probe?.notice == null &&
        _hops.last.address == _target;
    final last = _hops.isEmpty ? null : _hops.last.pingStats;
    if (_sampling) {
      final lossy = last != null && last.lossPercent > 0;
      return NetStatus(
        lossy ? NetState.warn : NetState.running,
        '监测中 · $_hopCount 跳 · 已采样 $_round 轮'
        '${lossy ? ' · 目标丢包 ${last.lossPercent.toStringAsFixed(1)}%' : ''}',
      );
    }
    if (_hops.isEmpty) {
      return _startedAt == null
          ? const NetStatus.idle('未开始')
          : const NetStatus.warn('未获得路由节点');
    }
    final end = _round == 0 ? '追踪结束' : '采样结束 · $_round 轮';
    if (_round > 0 && last != null) {
      if (last.commandErrors == last.attempts) {
        return NetStatus.warn('$end · 目标 Ping 命令未能执行');
      }
      if (last.lost > 0) {
        return NetStatus.warn('$end · 目标 Ping 丢包 ${last.lost}/${last.sent}');
      }
      if (!reached && last.received > 0) {
        return NetStatus.warn('$end · 路由追踪未到达目标，独立 Ping 有响应');
      }
    }
    return reached
        ? NetStatus.ok('$end · $_hopCount 跳到达目标')
        : NetStatus.warn('$end · 目标未响应路由追踪');
  }

  String get _sampleLabel =>
      _round == 0 ? '表格统计首次路由探测' : '表格统计独立 Ping，未返回地址的跳点不参与采样';

  List<Observation> _observations() => [
    if (_startedAt != null && _hops.isNotEmpty)
      Observation(
        _startedAt!,
        '初始路径 · $_target',
        '路由观测',
        warn: _hops.any((h) => h.address == null),
        facts: {
          '路径': _hops
              .where((h) => !h.unanswered)
              .map((h) => '${h.number} ${h.address ?? "*"}')
              .join(' → '),
        },
        detail: _report(samples: false),
      ),
    ..._samplesLog.observations(),
  ];
  String _report({bool samples = true}) {
    final buffer = StringBuffer()
      ..writeln('链路监测：${_host.text.trim()}（$_target）')
      ..writeln('开始时间：${_startedAt ?? '-'}');
    final analysis = _analysis();
    buffer.writeln('解析超时 ${_dnsLimit.inMilliseconds} ms · ${_used.label}');
    buffer.writeln(_sampleLabel);
    if (_hopCount > 0) buffer.writeln('路线：${analysis.summary}');
    for (final h in _hops) {
      if (h.probe != null) buffer.writeln(h.probe!.detail);
    }
    buffer.writeln(
      '跳数,地址,主机名,网段,位置,运营商,AS,位置存疑,发送,丢包%,最新ms,平均ms,最小ms,最大ms,抖动ms',
    );
    String csv(String v) =>
        v.contains(',') ? '"${v.replaceAll('"', '""')}"' : v;
    for (final (i, hop) in _hops.indexed) {
      final s = _round == 0 ? hop.routeStats : hop.pingStats;
      final geo = _geo(hop);
      String n(double? v) => v == null ? '' : v.toStringAsFixed(1);
      buffer.writeln(
        '${hop.number},${hop.address ?? '*'},${hop.hostName ?? ''},'
        '${analysis.tags.elementAtOrNull(i) ?? ''},${csv(geo?.place ?? '')},${csv(geo?.isp ?? '')},'
        '${csv(geo?.asn ?? '')},${analysis.suspicious.elementAtOrNull(i) == true ? '是' : ''},${s.sent},'
        '${s.sent == 0 ? '' : s.lossPercent.toStringAsFixed(1)},${n(s.last)},${n(s.avg)},${n(s.min)},${n(s.max)},${n(s.jitter)}',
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
    final analysis = _analysis();
    final selectedGeo = selected == null ? null : _geo(selected);
    return NetToolFrame(
      title: '链路监测',
      minBodyHeight: _hops.isEmpty ? 245 : 460,
      modeBusy: _busy,
      status: _status,
      description:
          '先追踪到目标的每一跳路由，再逐轮测量各跳延迟。轮数填 0 持续监测，追踪本身不计入轮数。'
          '解析超时分别限制目标域名解析和每跳主机名反查。每跳探测超时在「探测设置」中调整。'
          '中间路由器常限制 ICMP 回复速率，某一跳丢包而之后各跳正常时，通常不是真实故障。'
          '节点位置查本机离线库（ip2region，首次点击「下载 IP 库」安装），勾选「在线补充」会把各跳 IP 通过 HTTP 发给 '
          '${IpGeoLookup.onlineService} 补充 AS 号和海外位置。骨干网地址常按注册地定位，'
          '与往返耗时明显矛盾时标为「存疑」。',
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
        Tooltip(
          message:
              '通过 HTTP 把各跳公网 IP 发给 ${IpGeoLookup.onlineService}，'
              '补充 AS 号和海外节点位置',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                value: _onlineGeo,
                onChanged: (v) {
                  setState(() => _onlineGeo = v ?? false);
                  if (_onlineGeo && !_tracing) _lookupOnline();
                },
              ),
              const Text('在线补充位置', style: TextStyle(fontSize: 13)),
            ],
          ),
        ),
        NetButton(
          label: _dbDownloading
              ? '下载中 ${_dbProgress == null ? '' : '${(_dbProgress! * 100).toStringAsFixed(0)}% '}· 取消'
              : _dbChecking
              ? 'IP 库校验中'
              : switch (_dbStatus.health) {
                  Ip2RegionHealth.missing => '下载 IP 库',
                  Ip2RegionHealth.verified => 'IP 库',
                  Ip2RegionHealth.corrupted => 'IP 库异常',
                },
          icon: switch (_dbStatus.health) {
            Ip2RegionHealth.missing => Icons.download_outlined,
            Ip2RegionHealth.verified => Icons.verified_outlined,
            Ip2RegionHealth.corrupted => Icons.gpp_bad_outlined,
          },
          primary: false,
          busy: _dbDownloading || _dbChecking,
          onPressed: _dbDownloading
              ? () => setState(() => _dbCancel = true)
              : _dbChecking
              ? null
              : _manageDb,
        ),
        _dnsTimeout.field(enabled: !_busy, width: 145),
        RouteProbeSettings(
          options: _options,
          timeoutKey: 'routeHop',
          onChanged: _busy ? null : (v) => setState(() => _options = v),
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
        if (_hops.isNotEmpty) AnalysisButton(_observations),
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
          if (_geoError != null) ...[
            NetBanner(
              _geoError!,
              state: NetState.warn,
              onClose: () => setState(() => _geoError = null),
            ),
            const SizedBox(height: 8),
          ] else if (_dbStatus.health == Ip2RegionHealth.corrupted &&
              !_dbDownloading) ...[
            NetBanner(
              '离线 IP 库完整性校验失败，已停用：${_dbStatus.problem}。'
              '点击「IP 库异常」重新下载。',
              state: NetState.error,
            ),
            const SizedBox(height: 8),
          ] else if (_dbStatus.health == Ip2RegionHealth.missing &&
              !_dbDownloading &&
              !_onlineGeo &&
              _hops.isNotEmpty) ...[
            NetBanner(
              '未安装离线 IP 库，节点位置为空。点击「下载 IP 库」'
              '（${Ip2RegionStore.approxSize}，只需一次），或勾选「在线补充位置」。',
              state: NetState.idle,
            ),
            const SizedBox(height: 8),
          ],
          if (_hops.isNotEmpty) ...[
            NetPanel(
              padding: 10,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.route_outlined, size: 16, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 78),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          '${_used.label} · $_sampleLabel${_hopCount > 0 ? ' · ${analysis.summary}' : ' · 未获得路由节点'}${_geoBusy ? " · 正在在线补充位置…" : ""}',
                          style: const TextStyle(fontSize: 12, height: 1.5),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: NetSplit(
              initial: 0.66,
              minFirst: 120,
              minSecond: 110,
              first: NetPanel(
                padding: 0,
                child: LayoutBuilder(
                  builder: (context, box) => _hopTable(
                    context,
                    analysis,
                    peak,
                    wide: box.maxWidth >= 1100,
                  ),
                ),
              ),
              second: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectionArea(
                    child: Tooltip(
                      message: selected?.probe?.detail ?? '',
                      child: Text(
                        selected == null
                            ? '选择一跳查看延迟时间线'
                            : [
                                '${selected.label} ${selected.address ?? '*'}',
                                if (selected.probe != null)
                                  '初次探测 ${selected.probe!.replies} · ${selected.probe!.raw}',
                                ?selected.hostName,
                                if (selectedGeo != null &&
                                    selectedGeo.scope == IpScope.public) ...[
                                  selectedGeo.place,
                                  if (selectedGeo.network.isNotEmpty)
                                    selectedGeo.network,
                                  if (selectedGeo.source.isNotEmpty)
                                    '来源：${selectedGeo.source}',
                                ],
                                '时间线（红叉为丢包）',
                              ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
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

  Widget _hopTable(
    BuildContext context,
    RouteAnalysis analysis,
    double peak, {
    required bool wide,
  }) {
    return NetColumnResize(
      flex: wide
          ? const [1, 4, 3, 5, 4, 4, 2, 2, 2, 2, 2, 2, 3]
          : const [1, 4, 3, 5, 4, 2, 2, 2, 3],
      builder: (context, flex, header) => _hopColumn(
        context,
        analysis,
        peak,
        wide: wide,
        flex: flex,
        header: header,
      ),
    );
  }

  Widget _hopColumn(
    BuildContext context,
    RouteAnalysis analysis,
    double peak, {
    required bool wide,
    required List<int> flex,
    required Widget Function(Widget) header,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        header(
          SelectionArea(
            child: _hopRow(context, null, peak, flex, header: true, wide: wide),
          ),
        ),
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
              : SelectionArea(
                  child: ListView.builder(
                    itemCount: _hops.length,
                    itemExtent: 34,
                    itemBuilder: (context, index) => Material(
                      color: index == _selected
                          ? scheme.primary.withValues(alpha: 0.12)
                          : Colors.transparent,
                      child: InkWell(
                        onTap: () => setState(() => _selected = index),
                        child: _hopRow(
                          context,
                          _hops[index],
                          peak,
                          flex,
                          wide: wide,
                          tag: analysis.tags.elementAtOrNull(index) ?? '',
                          suspicious:
                              analysis.suspicious.elementAtOrNull(index) ??
                              false,
                          jump: analysis.jumpIndex == index
                              ? analysis.jumpMs
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _hopRow(
    BuildContext context,
    _Hop? hop,
    double peak,
    List<int> flex, {
    bool header = false,
    bool wide = true,
    String tag = '',
    bool suspicious = false,
    double? jump,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final warn = netStateColor(context, NetState.warn);
    final s = hop?.stats;
    final geo = hop == null ? null : _geo(hop);
    final tagColor = switch (tag) {
      '出境' || '境外' => scheme.tertiary,
      '目标网络' => netStateColor(context, NetState.ok),
      '国内' || '本地区' || '公网' => null,
      _ => scheme.onSurfaceVariant,
    };
    var column = 0;
    int next() => flex[column++];
    final silent = hop != null && (hop.address == null || hop.stats.sent == 0);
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
          cell(
            header
                ? '跳'
                : hop!.unanswered
                ? '—'
                : hop.number,
            next(),
          ),
          cell(
            header
                ? '地址'
                : silent
                ? '*（${hop.probe?.replies ?? "未响应"}）'
                : hop!.unanswered
                ? '目标 · ${hop.address}'
                : hop.address ?? '地址未知',
            next(),
          ),
          cell(
            header
                ? '网段'
                : [
                    tag,
                    if (jump != null) '↑${jump.toStringAsFixed(0)}ms',
                  ].where((t) => t.isNotEmpty).join(' '),
            next(),
            jump != null ? scheme.error : tagColor,
          ),
          Expanded(
            flex: next(),
            child: suspicious
                ? Tooltip(
                    message:
                        '定位与往返耗时矛盾：最小耗时 ${fmtMs(s?.min)} 到不了这么远，'
                        '多半是 IP 注册地而非机房位置',
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        '${geo?.place ?? ''}（存疑）',
                        overflow: TextOverflow.ellipsis,
                        style: style(warn),
                      ),
                    ),
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(
                      header ? '位置' : geo?.place ?? '',
                      overflow: TextOverflow.ellipsis,
                      style: style(),
                    ),
                  ),
          ),
          cell(header ? '运营商 / AS' : geo?.network ?? '', next()),
          if (wide) cell(header ? '主机名' : hop!.hostName ?? '', next()),
          cell(
            header
                ? '丢包'
                : silent
                ? '—'
                : '${loss.toStringAsFixed(1)}%',
            next(),
            lossColor,
          ),
          if (wide)
            cell(
              header
                  ? '发送'
                  : silent
                  ? '—'
                  : '${s!.sent}',
              next(),
            ),
          cell(
            header ? '最新' : fmtMs(s!.last),
            next(),
            TimingKind.rtt.color(context, s?.last),
          ),
          cell(
            header ? '平均' : fmtMs(s!.avg),
            next(),
            TimingKind.rtt.color(context, s?.avg),
          ),
          if (wide) ...[
            cell(
              header ? '最小' : fmtMs(s!.min),
              next(),
              TimingKind.rtt.color(context, s?.min),
            ),
            cell(
              header ? '最大' : fmtMs(s!.max),
              next(),
              TimingKind.rtt.color(context, s?.max),
            ),
          ],
          Expanded(
            flex: next(),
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
