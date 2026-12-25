import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/latency_stats.dart';
import '../core/net_system.dart';
import '../http/tools_compare.dart';
import '../local/lan_diagnostics.dart';
import '../local/lan_panel.dart';
import '../logs/monitor_log.dart';
import '../logs/probe_log.dart';

String durationLabel(Duration value) {
  if (value.isNegative) return '—';
  final s = value.inSeconds;
  if (s == 0 && value.inMilliseconds > 0) return '${value.inMilliseconds} ms';
  return '${s ~/ 3600}h ${s ~/ 60 % 60}m ${s % 60}s';
}

class LinkHistory {
  LinkHistory(this.threshold, {String host = ''})
    : isDomain = host.isNotEmpty && InternetAddress.tryParse(host) == null;
  final bool isDomain;
  String? targetIp;
  String? _previousIp;
  String get ipLabel => targetIp ?? (latency.attempts == 0 ? '—' : '未解析');
  final int threshold;
  final latency = LatencyStats();
  final samples = MonitorLog();
  final events = <String>[];
  int failures = 0, interruptions = 0;
  DateTime? _firstMiss, _lastMiss;
  String? alert;
  int _slow = 0, _normal = 0;
  bool degraded = false;

  String? sampleError;
  String get diagnosis {
    if (sampleError case final reason?) return reason;
    if (offline) return '目标已连续 $failures 次无响应，建议对照网关和其他目标检查网络或 ICMP 限制';
    if (degraded) return '往返延迟持续偏高，建议对比网关延迟，排查本地拥塞或远端负载';
    if (failures > 0) return '出现丢包，尚未达到中断阈值';
    if (interruptions > 0) return '目标已恢复响应，本次曾中断 $interruptions 次';
    if (latency.lost > 0) return '出现过零星丢包，可延长监测并对照其他目标';
    return latency.sent == 0 ? '等待采样' : '尚未发现持续异常';
  }

  void _quality(DateTime now, double ms) {
    final slow = ms > TimingKind.rtt.good;
    _slow = slow ? _slow + 1 : 0;
    _normal = slow ? 0 : _normal + 1;
    if (!degraded && _slow == 3) {
      degraded = true;
      alert = '延迟升高 · 连续 3 次超过 ${TimingKind.rtt.good} ms';
    } else if (degraded && _normal == 3) {
      degraded = false;
      alert = '延迟恢复 · 连续 3 次在 ${TimingKind.rtt.good} ms 以内';
    } else {
      return;
    }
    log(now, alert!);
  }

  Duration recoveredTime = Duration.zero;
  bool get offline => failures >= threshold;
  Duration unavailable(DateTime now) =>
      recoveredTime + (offline ? now.difference(_firstMiss!) : Duration.zero);
  void log(DateTime time, String text) {
    events.insert(0, '${reportTime(time)}  $text');
    if (events.length > 200) events.removeLast();
  }

  void gap(DateTime now) {
    if (offline && _lastMiss != null) {
      recoveredTime += _lastMiss!.difference(_firstMiss!);
    }
    _slow = _normal = failures = 0;
    degraded = false;
    _firstMiss = _lastMiss = null;
    latency.breakContinuity();
    samples.gap();
    log(now, '采样间隔过长，空白时段不计入中断，连续计数已重置');
  }

  void add(DateTime now, PingResult result) {
    alert = null;
    sampleError = result.resolutionFailed
        ? '${result.line}，未执行 Ping'
        : result.commandFailed
        ? '本机 Ping 采样失败，请查看原始输出'
        : null;
    targetIp = result.targetIp;
    final ip = targetIp;
    if (isDomain && ip != null && ip != _previousIp) {
      log(
        now,
        _previousIp == null ? '目标 IP · $ip' : '目标 IP 变更 · $_previousIp → $ip',
      );
      _previousIp = ip;
    }
    latency.record(result);
    if (sampleError != null) {
      if (offline && _lastMiss != null) {
        recoveredTime += _lastMiss!.difference(_firstMiss!);
      }
      _slow = _normal = failures = 0;
      degraded = false;
      _firstMiss = null;
      log(now, sampleError!);
      return;
    }
    if (!result.ok) {
      _slow = _normal = 0;
      _firstMiss ??= now;
      _lastMiss = now;
      failures++;
      if (failures == threshold) {
        interruptions++;
        degraded = false;
        alert = sampleError ?? '目标连续 $failures 次无响应';
        log(
          now,
          '连续 $failures 次无响应 · 从 ${reportTime(_firstMiss!)} 起 · ${result.line}',
        );
      } else if (failures == 1) {
        log(now, sampleError ?? '首次丢包 · ${result.line}');
      }
      return;
    }
    if (offline) {
      final elapsed = now.difference(_firstMiss!);
      recoveredTime += elapsed;
      alert = '恢复响应 · 持续 ${durationLabel(elapsed)}';
      log(now, '恢复响应 · 持续 ${durationLabel(elapsed)} · ${fmtMs(result.ms)}');
    } else if (failures > 0) {
      log(now, '再次响应 · 连续丢包 $failures 次，未达阈值');
    }
    _quality(now, result.ms!);
    failures = 0;
    _firstMiss = null;
  }
}

class StabilityTool extends StatefulWidget {
  final TextEditingController? target;
  const StabilityTool({
    super.key,
    this.target,
    this.onMonitoring,
    this.lanProbe = const LanProbe(),
  });
  final LanProbe lanProbe;
  final ValueChanged<bool>? onMonitoring;
  @override
  State<StabilityTool> createState() => _StabilityToolState();
}

class _StabilityToolState extends State<StabilityTool> {
  late final _host = widget.target ?? TextEditingController();
  final _interval = NetNumber.time('间隔', '5', min: 500, max: 3600000);
  final _timeout = NetNumber.time('超时', '2', timeoutKey: 'monitor');
  final _threshold = NetNumber('连续丢包阈值', '3', 1, 100, const [
    '1',
    '2',
    '3',
    '5',
    '10',
  ]);
  final _count = NetNumber('次数', '0', 1, 1000000, const [
    '10',
    '60',
    '120',
    '360',
    '720',
  ], zeroLabel: '持续');
  late HistoryRun _run;
  LinkHistory _data = LinkHistory(3);
  Timer? _next;
  NetProcesses? _processes;
  bool _alerts = true;
  bool _lanEnabled = false;
  List<LanPeer> _peers = const [];
  LanSession? _lan;
  MonitorLog get _samples => _lan?.log ?? _data.samples;

  Future<void> _editPeers() async {
    final peers = await editLanPeers(context, _peers);
    if (mounted && !_busy && peers != null) setState(() => _peers = peers);
  }

  String _target = '';
  DateTime? _start, _last;
  bool get _busy => _processes != null;

  void _cancel() {
    _next?.cancel();
    _processes?.stop();
    _processes = null;
  }

  @override
  void dispose() {
    _cancel();
    if (widget.target == null) _host.dispose();
    for (final c in [_interval, _timeout, _threshold, _count]) {
      c.dispose();
    }
    super.dispose();
  }

  void _begin() {
    final host = requireInput(context, _host, '目标主机或 IP');
    if (host == null || _busy) return;
    if (host.startsWith('-') || RegExp(r'[\s/]').hasMatch(host)) {
      AppToast.show(context, '目标只需输入主机名或 IP');
      return;
    }
    final ms = _interval.read(context);
    if (ms == null) return;
    final timeout = _timeout.read(context);
    if (timeout == null) return;
    final count = _count.read(context);
    if (count == null) return;
    final threshold = _threshold.read(context);
    if (threshold == null) return;
    _run = HistoryRun();
    final commands = NetProcesses();
    setState(() {
      _target = host;
      _processes = commands;
      _start = _last = DateTime.now();
      _lan = _lanEnabled ? LanSession(threshold) : null;
      _data = LinkHistory(threshold, host: host)
        ..log(
          _start!,
          '开始监测 $host · 间隔 $ms ms · 超时 $timeout ms · 阈值 $threshold 次',
        );
    });
    DateTime? due;
    Future<void> sample() async {
      final start = DateTime.now();
      final watch = Stopwatch()..start();
      final lan = _lan;
      final duration = Duration(milliseconds: timeout);
      final LanRound? round;
      final PingResult result;
      try {
        if (lan != null) {
          round = await widget.lanProbe.sample(
            host,
            _peers,
            duration,
            commands,
          );
          if (!mounted || _processes != commands || round.readings.isEmpty) {
            return;
          }
          result = round.readings.first.result;
        } else {
          round = null;
          result = await NetSystem.pingOnce(
            host,
            timeout: duration,
            processes: commands,
          );
        }
      } catch (e) {
        if (!mounted || _processes != commands) return;
        final reason = '采样失败 · ${errorText(e)}';
        _end(reason);
        AppToast.show(context, reason);
        return;
      }
      if (!mounted || _processes != commands) return;
      final elapsedMs = watch.elapsedMicroseconds / 1000;
      setState(() {
        _last = DateTime.now();
        final expected = due;
        if (expected != null &&
            start.difference(expected) > const Duration(seconds: 10)) {
          _data.gap(start);
          lan?.gap(start);
        }
        _data.add(_last!, result);
        if (round != null && lan != null) {
          lan.add(round, timeout, ms);
        } else {
          _data.samples.prepend([
            _data.samples.reading(
              sequence: _data.latency.attempts,
              start: start,
              host: host,
              result: result,
              elapsedMs: elapsedMs,
              timeout: timeout,
              interval: ms,
              stats: _data.latency,
              misses: _data.failures,
              threshold: threshold,
              diagnosis: _data.diagnosis,
              event: _data.alert,
            ),
          ]);
        }
      });
      final alert = lan == null ? _data.alert : lan.alert;
      if (_alerts && alert != null) {
        AppToast.show(context, '$host · $alert');
      }
      if (_data.latency.attempts == count) {
        _end('已完成');
        return;
      }
      _record();
      final delay = Duration(milliseconds: ms) - watch.elapsed;
      due = DateTime.now().add(delay.isNegative ? Duration.zero : delay);
      _next = Timer(delay, sample);
    }

    widget.onMonitoring?.call(true);
    sample();
  }

  String get _report {
    final l = _data.latency;
    final ip = _data.isDomain ? ' · 目标 IP ${_data.ipLabel}' : '';
    final detail =
        _lan?.report ??
        '诊断 · ${_data.diagnosis}\n最近 ${_data.samples.rows.length} 次采样\n${_data.samples.tsv()}';
    return '$_target$ip · ${_busy ? "监测中" : "已结束"} · ${reportTime(_start!)} 至 ${reportTime(_last!)}\n'
        '${l.errors} · 发送 ${l.sent} · 丢包 ${l.lost}（${l.sent == 0 ? "—" : "${l.lossPercent.toStringAsFixed(2)}%"}） · 平均 ${fmtMs(l.avg)} · 抖动 ${fmtMs(l.jitter)}\n'
        '中断 ${_data.interruptions} 次 · 累计 ${durationLabel(_data.unavailable(_last!))}\n${_data.events.join("\n")}\n$detail';
  }

  // 多节点日志最多 2000 行。按历史保存周期生成报告，发生事件及结束时立即刷新。
  final _reportTimer = Stopwatch();
  void _record() {
    final book = ReportScope.read(context);
    if (book == null) return;
    if (_busy &&
        _data.latency.attempts > 1 &&
        _data.alert == null &&
        _lan?.alert == null &&
        _reportTimer.elapsed.inSeconds < 30) {
      return;
    }
    _reportTimer
      ..reset()
      ..start();
    book.record(
      '稳定性监测',
      _report,
      run: _run,
      finished: !_busy,
      observations: _samples.snapshots,
      trends: () => _samples.trends(fallback: _target),
    );
  }

  void _end(String reason) {
    widget.onMonitoring?.call(false);
    setState(() {
      _cancel();
      _last = DateTime.now();
      if (_lan?.rounds == 0) {
        _lan!.diagnosis = '$reason，尚未取得完整采样。';
      }
      _data.log(_last!, reason);
    });
    _record();
  }

  @override
  Widget build(BuildContext context) {
    final l = _data.latency;
    final status = !_busy
        ? NetStatus.idle(_start == null ? '未开始' : '已结束 · $_target')
        : _data.sampleError != null
        ? NetStatus.warn(_data.sampleError!)
        : _data.offline
        ? NetStatus.error('目标连续 ${_data.failures} 次无响应')
        : _data.degraded
        ? const NetStatus.warn('往返延迟持续偏高')
        : NetStatus.running('$_target · 已检测 ${l.attempts} 次');
    return NetToolFrame(
      title: '稳定性监测',
      minBodyHeight: 220,
      modeBusy: _busy,
      status: status,
      description: _lanEnabled
          ? '同轮对照目标、默认网关及参考设备。无响应可能是 Ping 受限，无法仅凭此确定故障端口。次数填 0 持续运行。'
          : '持续 Ping 单个目标，达到阈值后从首次丢包计时。次数填 0 持续运行，切换页面不中断。无响应也可能由目标限制 ICMP 引起。',
      controls: [
        NetField(
          label: '主机或 IP',
          controller: _host,
          enabled: !_busy,
          hint: '例如网关 IP',
          onSubmitted: (_) => _begin(),
        ),
        _interval.field(enabled: !_busy),
        _timeout.field(enabled: !_busy),
        _threshold.field(enabled: !_busy, width: 145),
        _count.field(enabled: !_busy, width: 110),
        FilterChip(
          label: const Text('内网故障诊断'),
          selected: _lanEnabled,
          onSelected: _busy ? null : (v) => setState(() => _lanEnabled = v),
        ),
        if (_lanEnabled)
          NetButton(
            label: _peers.isEmpty ? '参考设备' : '参考设备 ${_peers.length}',
            icon: Icons.devices,
            primary: false,
            onPressed: _busy ? null : _editPeers,
          ),
        Tooltip(
          message: '连续 3 次延迟超出或恢复参考值、目标中断与恢复时，在应用内提醒',
          child: FilterChip(
            label: const Text('异常提醒'),
            selected: _alerts,
            onSelected: (v) => setState(() => _alerts = v),
          ),
        ),
        NetButton(
          label: _busy ? '停止' : '开始监测',
          icon: _busy ? Icons.stop : Icons.play_arrow,
          onPressed: _busy ? () => _end('手动停止') : _begin,
        ),
        if (_samples.rows.isNotEmpty) AnalysisButton(_samples.snapshots),
        NetButton(
          label: '复制报告',
          primary: false,
          onPressed: _start == null ? null : () => copyText(context, _report),
        ),
      ],
      child: LayoutBuilder(
        // 内含可滚动的日志表，外层不用懒加载列表，避免含选区的表滚出视口后触发选区断言。
        builder: (_, box) => SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_lan case final session?) ...[
                SelectionArea(
                  key: ObjectKey(session),
                  child: LanPanel(session),
                ),
                const SizedBox(height: 10),
              ],
              SelectionArea(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (_data.isDomain)
                      NetStat(
                        '目标 IP',
                        _data.ipLabel,
                        help:
                            '最近一次 Ping 使用的地址。域名对应多个 IP 时，每次只探测一个，地址变化会记入事件日志。超时仍可显示已解析的地址。',
                      ),
                    NetStat(
                      '监测时长',
                      _start == null
                          ? '—'
                          : durationLabel(_last!.difference(_start!)),
                    ),
                    NetStat(
                      '丢包率',
                      l.sent == 0
                          ? '—'
                          : '${l.lossPercent.toStringAsFixed(2)}%',
                    ),
                    NetStat.timed('最近', TimingValue(TimingKind.rtt, l.last)),
                    NetStat.timed('平均', TimingValue(TimingKind.rtt, l.avg)),
                    NetStat.timed(
                      '抖动',
                      TimingValue(TimingKind.jitter, l.jitter),
                    ),
                    NetStat('中断次数', '${_data.interruptions}'),
                    NetStat(
                      '累计无响应',
                      _last == null
                          ? '—'
                          : durationLabel(_data.unavailable(_last!)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SelectionArea(
                child: NetPanel(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        _lan == null
                            ? '最近 120 次延迟 · 红叉为丢包'
                            : '目标 · $_target · 最近 120 次延迟 · 红叉为未响应',
                        style: const TextStyle(fontSize: 12),
                      ),
                      LatencyChart(samples: List.of(l.samples), height: 124),
                      if (l.sent > 0 && _lan == null)
                        Text(
                          '诊断 · ${_data.diagnosis}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: (box.maxHeight - 320).clamp(166.0, 600.0),
                child: ProbeLogTable(
                  _samples,
                  key: ObjectKey(_samples),
                  title: _lan == null ? '网络监测日志' : '逐节点采样',
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 170,
                child: NetTextBlock(
                  [...?_lan?.events, ..._data.events].join('\n'),
                  lineState: NetLog.line,
                  placeholder: '显示最近 200 条中断、恢复和监测事件',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

NetStatus certificateStatus({
  required DateTime start,
  required DateTime expiry,
  required DateTime now,
  required int days,
  required bool trusted,
}) {
  if (!expiry.isAfter(now)) return const NetStatus.error('证书已过期');
  if (start.isAfter(now)) return const NetStatus.error('证书尚未生效');
  final remaining = certRemaining(expiry, now);
  if (!trusted) return NetStatus.error('系统校验失败 · $remaining');
  if (expiry.difference(now) <= Duration(days: days)) {
    return NetStatus.warn('临近到期 · $remaining');
  }
  return NetStatus.ok('校验通过 · $remaining');
}

class CertificateTool extends StatefulWidget {
  const CertificateTool({super.key, this.onMonitoring});
  final ValueChanged<bool>? onMonitoring;
  @override
  State<CertificateTool> createState() => _CertificateToolState();
}

class _CertificateToolState extends State<CertificateTool> {
  final _host = TextEditingController();
  final _days = NetNumber('提前提醒（天）', '30', 1, 365, const [
    '3',
    '7',
    '14',
    '30',
    '60',
    '90',
  ]);
  final _interval = NetNumber('复查间隔（分）', '60', 1, 10080, const [
    '5',
    '15',
    '30',
    '60',
    '360',
    '1440',
  ]);
  final _timeout = NetNumber.time('超时', '10', timeoutKey: 'certificate');
  NetStatus _status = const NetStatus.idle('未检查');
  EndpointResult? _current;
  Timer? _timer;
  String? _alert;
  final _checks = ProbeLog(const [
    ('开始时间', 180),
    ('结果', 212),
    ('地址', 224),
    ('连接 IP', 166),
    ('DNS', 96),
    ('TCP', 96),
    ('TLS', 96),
    ('总耗时', 104),
    ('到期时间', 166),
  ]);
  DateTime? _next;
  bool get _busy => _current != null || _timer != null;
  void _stop() {
    _timer?.cancel();
    _timer = null;
    _current?.attempt.cancel();
    _current = null;
    _next = null;
  }

  @override
  void dispose() {
    _stop();
    for (final c in [_host, _days, _interval, _timeout]) {
      c.dispose();
    }
    super.dispose();
  }

  void _start(bool monitor) {
    if (_busy) return;
    final Uri uri;
    try {
      uri = parseEndpoint(_host.text, tlsOnly: true);
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    final days = _days.read(context);
    if (days == null) return;
    final minutes = monitor ? _interval.read(context) : 0;
    if (minutes == null) return;
    final ms = _timeout.read(context);
    if (ms == null) return;
    _alert = null;
    Future<void> check() async {
      final item = EndpointResult(uri);
      setState(() {
        _current = item;
        _timer = null;
        _next = null;
        _status = NetStatus.running('正在检查 ${uri.host}');
      });
      await item.run(Duration(milliseconds: ms), tlsOnly: true);
      if (!mounted || _current != item) return;
      final time = DateTime.now();
      final t = item.timing;
      final cert = t?.certificate;
      final status = item.error != null || cert == null
          ? NetStatus.error(item.error ?? '未取得证书')
          : certificateStatus(
              start: cert.startValidity,
              expiry: cert.endValidity,
              now: time,
              days: days,
              trusted: t?.certificateError == null,
            );
      final detail = [
        '${uri.origin}    ${status.text}',
        '检测时间    ${reportTime(time)}',
        '解析地址    ${t?.resolvedAddress ?? "—"}',
        '全部地址    ${t?.addresses.join(", ") ?? "—"}',
        'DNS 解析    ${logMs(t?.dnsMs)}',
        'TCP 连接    ${item.rows()["TCP 连接"]}',
        '本地端点    ${t?.localEndpoint ?? "—"}',
        '协商协议    ${t?.alpn ?? "—"}',
        '总耗时    ${logMs(item.elapsedMs)}',
        '当前阶段    ${t?.stage ?? "—"}',
        'TLS 握手    ${t?.tlsMs == null ? "—" : fmtMs(t!.tlsMs! - t.connectMs!)}',
        if (cert != null) ...[
          '生效时间    ${reportTime(cert.startValidity)}',
          '到期时间    ${reportTime(cert.endValidity)}',
          '证书主题    ${cert.subject}',
          '颁发机构    ${cert.issuer}',
        ],
      ].join('\n');
      setState(() {
        _status = status;
        final times = item.times;
        _checks.prepend([
          ProbeRow(
            NetLog.status(status),
            [
              probeStamp(t?.startedAt ?? time),
              status.text,
              uri.origin,
              t?.resolvedAddress ?? '—',
              for (final key in ['DNS 耗时', 'TCP 连接', 'TLS 握手', '总耗时'])
                times[key]!,
              cert == null ? '—' : reportTime(cert.endValidity),
            ],
            series: uri.origin,
            metrics: {
              if (cert != null)
                '剩余有效期 天': cert.endValidity.difference(time).inSeconds / 86400,
            },
            facts: {
              if (cert != null) ...{
                '证书指纹': cert.sha1
                    .map((v) => v.toRadixString(16).padLeft(2, '0'))
                    .join(),
                '颁发机构': cert.issuer,
                '到期时间': reportTime(cert.endValidity),
              },
              '目标 IP': t?.resolvedAddress ?? '—',
            },
            detail: detail,
          ),
        ]);
        _current = null;
        if (monitor) {
          final delay = Duration(minutes: minutes);
          _next = time.add(delay);
          _timer = Timer(delay, check);
        }
      });
      ReportScope.read(context)?.record(
        '证书监测',
        detail,
        observations: () => _checks.observations(subset: _checks.rows.take(1)),
        trends: () => _checks.trends(subset: _checks.rows.take(1)),
      );
      final alert = status.state == NetState.ok
          ? null
          : '${status.state} ${cert?.endValidity} ${item.error}';
      if (monitor && alert != null && alert != _alert) {
        AppToast.show(context, '${uri.host} · ${status.text}');
      }
      _alert = alert;
    }

    if (monitor) widget.onMonitoring?.call(true);
    check();
  }

  @override
  Widget build(BuildContext context) => NetToolFrame(
    title: '证书监测',
    status: _status,
    description:
        '检查 HTTPS 服务端证书，不发送 HTTP 请求。开启监测后在应用运行期间定时复查，到期临近或校验失败时弹出提醒。退出应用后停止。',
    controls: [
      NetField(
        label: '域名或 HTTPS 地址',
        controller: _host,
        hint: 'example.com:443',
        enabled: !_busy,
        width: 230,
        onSubmitted: (_) => _start(false),
      ),
      if (_checks.rows.isNotEmpty) AnalysisButton(_checks.observations),
      _days.field(enabled: !_busy, width: 160),
      _interval.field(enabled: !_busy, width: 165),
      _timeout.field(enabled: !_busy),
      if (_busy)
        NetButton(
          label: '停止',
          icon: Icons.stop,
          onPressed: () => setState(() {
            _stop();
            widget.onMonitoring?.call(false);
            _status = const NetStatus.idle('已停止');
          }),
        )
      else ...[
        NetButton(
          label: '检查一次',
          icon: Icons.verified_outlined,
          onPressed: () => _start(false),
        ),
        NetButton(
          label: '开启监测',
          primary: false,
          icon: Icons.schedule,
          onPressed: () => _start(true),
        ),
      ],
    ],
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_next != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: SelectionArea(child: Text('下次复查  ${reportTime(_next!)}')),
          ),
        Expanded(child: ProbeLogTable(_checks, title: '证书监测日志')),
      ],
    ),
  );
}
