import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/net_probes.dart';
import '../core/net_system.dart';
import '../core/probe_attempt.dart';
import '../logs/probe_log.dart';

class SpeedTool extends StatefulWidget {
  const SpeedTool({super.key});

  @override
  State<SpeedTool> createState() => _SpeedToolState();
}

class _SpeedToolState extends State<SpeedTool> {
  final _download = TextEditingController();
  final _samples = NetNumber('延迟次数', '5', 1, 20, const [
    '1',
    '3',
    '5',
    '10',
    '20',
  ]);
  final _timeout = NetNumber.time(
    '等待超时',
    '8',
    max: 120000,
    timeoutKey: 'speed',
  );
  final _uploadLimit = NetNumber.time(
    '上传时限',
    '120',
    max: 3600000,
    presets: const ['10', '30', '60', '120', '300'],
    timeoutKey: 'upload',
  );
  final _downloadMB = NetNumber('下载上限 MB', '50', 1, 100, const [
    '1',
    '5',
    '10',
    '20',
    '50',
    '100',
  ]);
  final _uploadMB = NetNumber('上传 MB', '20', 1, 50, const [
    '1',
    '5',
    '10',
    '20',
    '50',
  ]);
  final _duration = NetNumber.time(
    '下载时长',
    '12',
    min: 250,
    max: 120000,
    presets: const ['0.5', '1', '3', '5', '12', '20', '30', '60'],
  );
  final _iperfSeconds = NetNumber('单向时长（整秒）', '8', 1, 120, const [
    '3',
    '5',
    '8',
    '10',
    '30',
    '60',
  ]);
  ProbeAttempt? _attempt;
  NetProcesses? _iperfCommands;
  bool _measureLoad = false;
  HttpClient? _loadClient;
  final _loaded = <String, List<double>>{};
  final _idle = <double>[];
  bool _samplingLoad = false;
  DateTime? _nextLoad;
  Future<void> _sampleLoad(
    Uri target,
    String phase,
    ProbeAttempt attempt,
    Duration timeout,
  ) async {
    final client = _loadClient;
    if (client == null ||
        _samplingLoad ||
        !attempt.active ||
        DateTime.now().isBefore(_nextLoad ?? DateTime(0))) {
      return;
    }
    _samplingLoad = true;
    _nextLoad = DateTime.now().add(const Duration(milliseconds: 750));
    final start = DateTime.now();
    try {
      int? status;
      final ms = await SpeedTest.latency(
        target,
        samples: 1,
        timeout: timeout,
        sharedClient: client,
        onSample: (_, _, _, _, code, _) => status = code,
      );
      if (!mounted || !attempt.active || client != _loadClient) return;
      final ok = status != null && status! >= 200 && status! < 400;
      if (ok) (_loaded[phase] ??= []).add(ms);
      setState(
        () => _readings.add(
          Observation(
            start,
            '$phase负载',
            'HTTP $status',
            failed: !ok,
            metrics: {if (ok) '负载延迟 ms': ms},
          ),
        ),
      );
    } catch (e) {
      if (mounted && attempt.active && client == _loadClient) {
        _readings.add(
          Observation(start, '$phase负载', '探测失败', failed: true, detail: '$e'),
        );
      }
    } finally {
      if (client == _loadClient) _samplingLoad = false;
    }
  }

  String _loadedText(String phase) {
    final data = _loaded[phase];
    if (data == null || data.isEmpty) return '$phase · 暂无完整负载样本';
    final median = Distribution(data).percentile(50);
    final diff = _idle.isEmpty
        ? null
        : median - Distribution(_idle).percentile(50);
    return '$phase · P50 ${number(median)} ms${diff == null ? "" : " · 较空闲 ${diff >= 0 ? "+" : ""}${number(diff)} ms"} · ${data.length} 次';
  }

  void _closeLoad() {
    _loadClient?.close(force: true);
    _loadClient = null;
    _samplingLoad = false;
  }

  void _stopSpeed() {
    _closeLoad();
    _cancel = true;
    _attempt?.cancel();
    _iperfCommands?.stop();
  }

  final _upload = TextEditingController();
  final _iperfHost = TextEditingController();
  final _readings = <Observation>[];
  void _capture(String source, SpeedSample s) {
    _readings.add(
      Observation(
        DateTime.now(),
        source,
        '已采样',
        metrics: {'速率 Mbps': s.mbps},
        facts: {
          '进度': '${s.seconds.toStringAsFixed(3)} 秒',
          if (s.bytes != null) '累计字节': '${s.bytes} B',
        },
      ),
    );
  }

  final _down = <Offset>[];
  final _up = <Offset>[];
  double? _latency;
  double? _downMbps;
  double? _upMbps;
  String _phase = '';
  String? _error;
  bool _busy = false;
  bool _cancel = false;
  String? _iperf;
  String _iperfOutput = '';
  final _latencyLog = ProbeLog(const [
    ('序号', 72),
    ('状态', 102),
    ('开始时间', 180),
    ('方法', 92),
    ('往返耗时', 112),
    ('地址', 400),
  ]);
  String _testSetup = '';
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    NetSystem.which('iperf3').then((path) {
      if (mounted) setState(() => _iperf = path);
    });
  }

  @override
  void dispose() {
    _stopSpeed();
    _samples.dispose();
    _downloadMB.dispose();
    _uploadMB.dispose();
    _duration.dispose();
    _timeout.dispose();
    _uploadLimit.dispose();
    _iperfSeconds.dispose();
    _download.dispose();
    _upload.dispose();
    _iperfHost.dispose();
    super.dispose();
  }

  Uri _endpoint(TextEditingController c, String fallback) {
    final text = c.text.trim();
    return Uri.parse(text.isEmpty ? fallback : text);
  }

  Future<void> _run() async {
    final samples = _samples.read(context);
    if (samples == null) return;
    final downMB = _downloadMB.read(context);
    if (downMB == null) return;
    final upMB = _uploadMB.read(context);
    if (upMB == null) return;
    final limitMs = _duration.read(context);
    if (limitMs == null) return;
    final limit = Duration(milliseconds: limitMs);
    final ms = _timeout.read(context);
    if (ms == null) return;
    final timeout = Duration(milliseconds: ms);
    final uploadMs = _uploadLimit.read(context);
    if (uploadMs == null) return;
    setState(() {
      _busy = true;
      _cancel = false;
      _resetResults();
      _phase = '测量延迟';
    });
    try {
      final downUri = _download.text.trim().isEmpty
          ? Uri.parse(
              SpeedTest.defaultDownload,
            ).replace(queryParameters: {'bytes': '${downMB * 1000000}'})
          : Uri.parse(_download.text.trim());
      _testSetup =
          '开始时间 ${probeStamp(DateTime.now())} · 延迟 $samples 次 · 等待超时 $ms ms · 上传时限 $uploadMs ms\n下载 $downUri · 上限 $downMB MB · $limitMs ms\n上传 ${_upload.text.trim().isEmpty ? SpeedTest.defaultUpload : _upload.text.trim()} · $upMB MB';
      if (_measureLoad) {
        _loadClient = HttpClient()..connectionTimeout = timeout;
      }
      final latencyRun = _attempt = ProbeAttempt();
      final latency = await latencyRun.run(
        timeout * (samples * 3),
        () => SpeedTest.latency(
          downUri,
          samples: samples,
          timeout: timeout,
          sharedClient: _loadClient,
          attempt: latencyRun,
          onSample: (i, time, method, uri, code, ms) {
            if (!mounted || !latencyRun.active) return;
            if (code >= 200 && code < 400) _idle.add(ms);
            final result = 'HTTP $code';
            setState(
              () => _latencyLog.prepend([
                ProbeRow(NetLog.http(result) ?? NetState.idle, [
                  '#$i',
                  result,
                  probeStamp(time),
                  method,
                  TimingValue(TimingKind.rtt, ms, measuredOnFailure: true),
                  uri.toString(),
                ], series: "$method $uri"),
              ]),
            );
          },
        ),
      );
      if (!mounted || _cancel) return _finish();
      setState(() {
        _latency = latency;
        _phase = '下载测试';
      });
      final downRun = _attempt = ProbeAttempt();
      final down = await downRun.run(
        limit + timeout,
        () => SpeedTest.download(
          downUri,
          limit: limit,
          timeout: timeout,
          maxBytes: downMB * 1000000,
          attempt: downRun,
          cancelled: () => _cancel || !mounted,
          onSample: (s) {
            if (mounted && downRun.active) {
              if (_measureLoad) {
                unawaited(_sampleLoad(downUri, '下载', downRun, timeout));
              }
              _capture('下载', s);
              setState(() => _down.add(Offset(s.seconds, s.mbps)));
            }
          },
        ),
      );
      if (!mounted || _cancel) return _finish();
      setState(() {
        _downMbps = down;
        _phase = '上传测试';
      });
      final upRun = _attempt = ProbeAttempt();
      final up = await upRun.run(
        Duration(milliseconds: uploadMs),
        () => SpeedTest.upload(
          _endpoint(_upload, SpeedTest.defaultUpload),
          totalBytes: upMB * 1000000,
          timeout: timeout,
          attempt: upRun,
          cancelled: () => _cancel || !mounted,
          onSample: (s) {
            if (mounted && upRun.active) {
              if (_measureLoad) {
                unawaited(_sampleLoad(downUri, '上传', upRun, timeout));
              }
              _capture('上传', s);
              setState(() => _up.add(Offset(s.seconds, s.mbps)));
            }
          },
        ),
      );
      if (mounted) setState(() => _upMbps = up);
    } catch (e) {
      if (mounted && !_cancel) setState(() => _error = errorText(e));
    }
    _finish();
  }

  void _finish() {
    _closeLoad();
    if (mounted) {
      setState(() {
        _busy = false;
        if (_cancel && _phase.isNotEmpty) {
          _cancelled = true;
          _iperfOutput = '';
        }
        _phase = '';
        _iperfCommands = null;
        _attempt = null;
      });
      ReportScope.read(context)?.record(
        '网速测试',
        [
          _status.text,
          _testSetup,
          if (_measureLoad && _idle.isNotEmpty) ...[
            _loadedText('下载'),
            _loadedText('上传'),
          ],
          if (_latency != null) '延迟中位数 ${fmtMs(_latency)}',
          if (_latencyLog.rows.isNotEmpty) _latencyLog.tsv(),
          for (final series in {'下载': _down, '上传': _up}.entries)
            if (series.value.isNotEmpty) ...[
              '${series.key}采样 · 已用秒数 / Mbps',
              for (final point in series.value)
                '${point.dx.toStringAsFixed(3)}\t${point.dy.toStringAsFixed(3)}',
            ],
          if (_iperfOutput.isNotEmpty) _iperfOutput,
        ].join('\n'),
        observations: () => [
          ..._latencyLog.observations(),
          ..._readings,
          if (_error != null || _cancelled)
            Observation(
              DateTime.now(),
              '测速',
              _error ?? '手动停止',
              failed: _error != null,
              warn: _cancelled,
            ),
        ],
        trends: () => _latencyLog.trends(),
      );
    }
  }

  void _clear() => setState(_resetResults);
  void _resetResults() {
    _latencyLog.rows.clear();
    _testSetup = '';
    _down.clear();
    _readings.clear();
    _idle.clear();
    _loaded.clear();
    _nextLoad = null;
    _up.clear();
    _latency = _downMbps = _upMbps = null;
    _error = null;
    _cancelled = false;
    _iperfOutput = '';
  }

  NetStatus get _status {
    if (_busy) {
      return NetStatus.running(
        _phase.isEmpty ? 'iperf3 测试中' : '$_phase${_cancel ? ' · 正在停止' : ''}',
      );
    }
    if (_error != null) return NetStatus.error('测试失败：$_error');
    if (_cancelled) return const NetStatus.warn('已手动停止，结果不完整');
    if (_downMbps != null || _upMbps != null) {
      return NetStatus.ok('完成 · 下载 ${_mbps(_downMbps)} · 上传 ${_mbps(_upMbps)}');
    }
    if (_iperfOutput.isNotEmpty) return const NetStatus.ok('iperf3 测试完成');
    return const NetStatus.idle('未开始');
  }

  Future<void> _runIperf() async {
    final host = requireInput(context, _iperfHost, 'iperf3 服务器');
    if (_iperf == null || host == null) return;
    final seconds = _iperfSeconds.read(context);
    if (seconds == null) return;
    setState(() {
      _busy = true;
      _resetResults();
      _cancel = false;
      _testSetup =
          '开始时间 ${probeStamp(DateTime.now())} · iperf3 $host · $seconds 秒';
      _phase = 'iperf3 测试中';
      _iperfCommands = NetProcesses();
      _iperfOutput = '正在测试上传（本机 → 服务器）…';
    });
    String summary(String label, ProcessResult r) {
      try {
        final data = jsonDecode(r.stdout as String) as Map;
        if (data['error'] != null) {
          _error = data['error'].toString();
          return '$label：$_error';
        }
        final end = data['end'] as Map;
        final sent = end['sum_sent'] as Map;
        final received = end['sum_received'] as Map;
        if (!_readings.any((e) => e.source == label)) {
          final now = DateTime.now();
          if (data['intervals'] case List intervals) {
            for (final row in intervals) {
              if (row case {
                'sum': {
                  'bits_per_second': num bps,
                  'end': num elapsed,
                  'bytes': num size,
                },
              }) {
                _readings.add(
                  Observation(
                    now.subtract(
                      Duration(
                        milliseconds: ((seconds - elapsed) * 1000).round(),
                      ),
                    ),
                    label,
                    'iperf3',
                    metrics: {'速率 Mbps': bps / 1e6},
                    facts: {'区间字节': '$size B'},
                  ),
                );
              }
            }
          }
        }
        return '$label：发送 ${(sent['bits_per_second'] / 1e6).toStringAsFixed(1)} Mbps，'
            '接收 ${(received['bits_per_second'] / 1e6).toStringAsFixed(1)} Mbps，'
            '重传 ${sent['retransmits'] ?? '-'}';
      } catch (_) {
        _error = 'iperf3 未返回有效结果';
        return '$label：解析失败\n${r.stdout}\n${r.stderr}';
      }
    }

    try {
      final up = await NetSystem.run(
        _iperf!,
        ['-c', host, '-t', '$seconds', '-J'],
        timeout: Duration(seconds: seconds + 22),
        processes: _iperfCommands,
      );
      if (!mounted || _cancel) return _finish();
      setState(() => _iperfOutput = '${summary('上传', up)}\n正在测试下载（服务器 → 本机）…');
      final down = await NetSystem.run(
        _iperf!,
        ['-c', host, '-t', '$seconds', '-R', '-J'],
        timeout: Duration(seconds: seconds + 22),
        processes: _iperfCommands,
      );
      if (!mounted || _cancel) return _finish();
      setState(
        () => _iperfOutput = '${summary('上传', up)}\n${summary('下载', down)}',
      );
    } catch (e) {
      if (mounted && !_cancel) {
        setState(() => _error = 'iperf3 运行失败：${errorText(e)}');
      }
    }
    _finish();
  }

  String _mbps(double? v) => v == null ? '—' : '${v.toStringAsFixed(1)} Mbps';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const downColor = Color(0xFF22A06B);
    return NetToolFrame(
      title: '网速测试',
      minBodyHeight: 240,
      status: _status,
      description:
          '通过 HTTP 下载与上传测量带宽（默认 Cloudflare，下载与上传按 MB 计，1 MB = 100 万字节，自定义地址需支持 HEAD 测延迟），结果受测速服务器位置影响。'
          '等待超时限制 HTTP 各阶段连续无进展的时间，下载和上传各有总时限。局域网测速可使用下方的 iperf3。',
      controls: [
        NetField(
          controller: _download,
          label: '下载地址',
          hint: '留空使用 Cloudflare 测速',
          width: 340,
          enabled: !_busy,
        ),
        NetField(
          controller: _upload,
          label: '上传地址',
          hint: '留空使用 Cloudflare 测速',
          width: 260,
          enabled: !_busy,
        ),
        _samples.field(enabled: !_busy),
        _downloadMB.field(enabled: !_busy, width: 148),
        _uploadMB.field(enabled: !_busy),
        _duration.field(enabled: !_busy, width: 142),
        _timeout.field(enabled: !_busy, width: 145),
        _uploadLimit.field(enabled: !_busy, width: 145),
        FilterChip(
          label: const Text('负载延迟'),
          tooltip: '下载、上传时复用空闲测速连接，额外采集小请求。仅统计在传输期间完成的样本。',
          selected: _measureLoad,
          onSelected: _busy ? null : (v) => setState(() => _measureLoad = v),
        ),
        if (_readings.isNotEmpty)
          AnalysisButton(() => [..._latencyLog.observations(), ..._readings]),
        _busy
            ? NetButton(
                label: '停止',
                icon: Icons.stop,
                onPressed: _phase.isEmpty || _cancel
                    ? null
                    : () => setState(_stopSpeed),
              )
            : NetButton(label: '开始测速', icon: Icons.speed, onPressed: _run),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed:
              _busy ||
                  (_down.isEmpty &&
                      _up.isEmpty &&
                      _latency == null &&
                      _error == null &&
                      _iperfOutput.isEmpty)
              ? null
              : _clear,
        ),
      ],
      // 内含可滚动的日志表，外层不用懒加载列表，避免含选区的表滚出视口后触发选区断言。
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_error != null) NetBanner('测试失败：$_error'),
            if (_measureLoad && _idle.isNotEmpty)
              SelectionArea(
                child: Text(
                  '${_loadedText("下载")}    ${_loadedText("上传")}\n负载延迟增加可能与排队或服务器负载有关，传输过快时可能没有完整样本。',
                ),
              ),
            SelectionArea(
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  NetStat.timed(
                    'HTTP 延迟',
                    TimingValue(TimingKind.rtt, _latency),
                  ),
                  NetStat('下载', _mbps(_downMbps), color: downColor),
                  NetStat('上传', _mbps(_upMbps), color: scheme.primary),
                ],
              ),
            ),
            const SizedBox(height: 12),
            SelectionArea(
              child: NetPanel(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '实时吞吐（Mbps）· 绿色下载 / 主题色上传',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 6),
                    ThroughputChart(
                      series: {downColor: _down, scheme.primary: _up},
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SelectionArea(
                  child: Text(
                    _iperf == null
                        ? 'iperf3：未在 PATH 中找到（可用 brew install iperf3 安装）'
                        : 'iperf3：$_iperf',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                NetField(
                  controller: _iperfHost,
                  label: 'iperf3 服务器',
                  hint: '示例：192.168.1.10',
                  width: 180,
                  enabled: _iperf != null && !_busy,
                ),
                _iperfSeconds.field(
                  enabled: _iperf != null && !_busy,
                  width: 165,
                ),
                NetButton(
                  label: 'iperf3 测试',
                  icon: Icons.compare_arrows,
                  primary: false,
                  onPressed: _iperf == null || _busy ? null : _runIperf,
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_latencyLog.rows.isNotEmpty)
              SizedBox(
                height: 220,
                child: ProbeLogTable(_latencyLog, title: 'HTTP 延迟采样'),
              ),
            if (_iperfOutput.isNotEmpty)
              SizedBox(
                height: 180,
                child: NetTextBlock(
                  _iperfOutput,
                  lineState: NetLog.line,
                  onClear: _busy
                      ? null
                      : () => setState(() => _iperfOutput = ''),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
