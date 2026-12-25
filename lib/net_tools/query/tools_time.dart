import 'dart:async';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_probes.dart';
import 'net_time.dart';

class _TimeResult {
  _TimeResult.pending() : sample = null, error = null, busy = true;
  _TimeResult.done(this.sample) : error = null, busy = false;
  _TimeResult.failed(this.error) : sample = null, busy = false;

  final TimeSample? sample;
  final String? error;
  final bool busy;
}

String clockStatus(TimeSample sample) {
  if (sample.rttMs > 1000) return '往返过长，结果不可靠';
  if (sample.offsetMs.abs() > 1000) return '偏差较大';
  if (sample.coarse) return '秒级精度';
  return '正常';
}

String fmtOffset(double ms) {
  final sign = ms >= 0 ? '+' : '−';
  final abs = ms.abs();
  return abs >= 1000
      ? '$sign${(abs / 1000).toStringAsFixed(3)} s'
      : '$sign${abs.toStringAsFixed(1)} ms';
}

String _clock(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}'
      '.${t.millisecond.toString().padLeft(3, '0')}';
}

/// 网络授时：对比 NTP 服务器与 HTTP 授时接口，检测本机时钟偏差。
class TimeSyncTool extends StatefulWidget {
  const TimeSyncTool({
    super.key,
    required this.active,
    this.sources = timeSources,
  });
  final List<TimeSource> sources;

  final bool active;

  @override
  State<TimeSyncTool> createState() => _TimeSyncToolState();
}

class _TimeSyncToolState extends State<TimeSyncTool> {
  static const _filters = {
    'all': '全部',
    'domestic': '国内',
    'international': '国外',
    'ntp': '仅 NTP',
    'http': '仅 HTTP',
  };

  final _custom = TextEditingController();
  final _samples = NetNumber('单源 NTP 次数', '5', 1, 20, const [
    '1',
    '3',
    '5',
    '10',
    '20',
  ]);
  final _timeout = NetNumber.time(
    'NTP 超时',
    '2',
    min: 100,
    max: 10000,
    timeoutKey: 'clockNtp',
  );
  final _httpTimeout = NetNumber.time(
    'HTTP 超时',
    '10',
    max: 120000,
    timeoutKey: 'clockHttp',
  );
  final _gap = NetNumber.time('采样间隔', '1', min: 500, max: 30000);
  final _customSources = <TimeSource>[];
  final _results = <TimeSource, _TimeResult>{};
  String _filter = 'all';
  TimeSource? _reference;
  TimeSource? _selected;
  final _logs = <TimeSource, String>{};
  final _inspecting = <TimeSource>{};
  bool _running = false;
  int _generation = 0;

  List<TimeSource> get _visible => [
    for (final s in [..._customSources, ...widget.sources])
      if (switch (_filter) {
        'domestic' => s.region == TimeRegion.domestic,
        'international' => s.region == TimeRegion.international,
        'ntp' => s.protocol == TimeProtocol.ntp,
        'http' => s.protocol == TimeProtocol.http,
        _ => true,
      })
        s,
  ];

  void _setFilter(String value) {
    _filter = value;
    if (!_visible.contains(_selected)) _selected = null;
  }

  @override
  void dispose() {
    _generation++;
    _custom.dispose();
    _samples.dispose();
    _timeout.dispose();
    _httpTimeout.dispose();
    _gap.dispose();
    super.dispose();
  }

  /// 未手动指定时，优先取往返最短的 NTP 结果，其次毫秒级 HTTP，最后秒级来源。
  TimeSource? get _effectiveReference {
    final visible = _visible;
    if (visible.contains(_reference) && _results[_reference]?.sample != null) {
      return _reference;
    }
    TimeSource? best;
    int rank(TimeSample s) => s.rttMs > 1000
        ? 3
        : s.stratum != null
        ? 0
        : (s.coarse ? 2 : 1);
    for (final source in visible) {
      final sample = _results[source]?.sample;
      if (sample == null) continue;
      final current = best == null ? null : _results[best]!.sample!;
      if (current == null ||
          rank(sample) < rank(current) ||
          (rank(sample) == rank(current) && sample.rttMs < current.rttMs)) {
        best = source;
      }
    }
    return best;
  }

  final _observations = <Observation>[];
  String status(_TimeResult? r) {
    if (r == null) return '未测试';
    if (r.busy) return '测试中…';
    if (r.error != null) return r.error!;
    return clockStatus(r.sample!);
  }

  void _reading(
    TimeSource source,
    int generation,
    TimeSample? sample,
    String? error,
  ) {
    if (!mounted || generation != _generation) return;
    final state = sample == null ? error ?? '失败' : clockStatus(sample);
    _observations.add(
      Observation(
        DateTime.now(),
        source.address,
        state,
        failed: sample == null,
        warn: sample != null && state != '正常',
        metrics: {
          if (sample != null) ...{
            '偏差 ms': sample.offsetMs,
            '往返 ms': sample.rttMs,
          },
        },
        facts: {
          '协议': source.protocolLabel,
          if (sample?.ip != null) '目标 IP': sample!.ip!,
        },
      ),
    );
  }

  Future<void> _probe(
    TimeSource source,
    int generation,
    Duration timeout,
  ) async {
    if (!mounted || generation != _generation) return;
    setState(() => _results[source] = _TimeResult.pending());
    final r = await inspectTime(
      source,
      onReading: (v, e) => _reading(source, generation, v, e),
      ntpSamples: 3,
      timeout: timeout,
      cancelled: () => !mounted || generation != _generation,
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _logs[source] = r.log;
      _results[source] = r.best == null
          ? _TimeResult.failed(r.error ?? '失败')
          : _TimeResult.done(r.best);
    });
  }

  Future<void> _runAll() async {
    final sources = _visible;
    final limits = <TimeProtocol, Duration>{};
    for (final protocol in sources.map((s) => s.protocol).toSet()) {
      final ms = (protocol == TimeProtocol.ntp ? _timeout : _httpTimeout).read(
        context,
      );
      if (ms == null) return;
      limits[protocol] = Duration(milliseconds: ms);
    }
    final generation = ++_generation;
    _observations.clear();
    setState(() {
      _running = true;
      for (final s in sources) {
        _results.remove(s);
        _logs.remove(s);
      }
    });
    await runPool<TimeSource>(
      sources,
      8,
      (s) => _probe(s, generation, limits[s.protocol]!),
      shouldStop: () => !mounted || generation != _generation,
    );
    if (mounted && generation == _generation) {
      setState(() => _running = false);
      ReportScope.read(
        context,
      )?.record('网络授时', _report(), observations: () => _observations);
    }
  }

  void _stop() => setState(() {
    if (_running) {
      ReportScope.read(context)?.history?.save(
        '网络授时',
        '手动停止\n${_report()}',
        observations: () => _observations,
      );
    }
    for (final source in _inspecting) {
      ReportScope.read(context)?.history?.save(
        '单源授时',
        '${source.address} · 手动停止\n${_logs[source] ?? ""}',
        observations: () => _observations,
      );
    }
    _generation++;
    _running = false;
    _inspecting.clear();
    _results.removeWhere((_, r) => r.busy);
  });

  Future<void> _runCustom() async {
    if (_running || _inspecting.isNotEmpty) return;
    final input = requireInput(context, _custom, 'NTP 服务器或 HTTP 地址');
    if (input == null) return;
    final source = TimeSource.custom(input);
    try {
      if (source.protocol == TimeProtocol.ntp) {
        source.ntpEndpoint;
      }
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    setState(() {
      for (final old in _customSources.where(
        (s) => s.address == source.address,
      )) {
        _results.remove(old);
        _logs.remove(old);
        if (_reference == old) _reference = null;
      }
      _customSources.removeWhere((s) => s.address == source.address);
      _customSources.insert(0, source);
      if (!_visible.contains(source)) _filter = 'all';
      _selected = source;
    });
    await _inspect(source);
  }

  /// 单独测试：NTP 逐次记录，HTTP 记录原始响应。
  Future<void> _inspect(TimeSource source) async {
    if (_running || _inspecting.isNotEmpty) return;
    final ntp = source.protocol == TimeProtocol.ntp;
    final samples = ntp ? _samples.read(context) : 1;
    if (samples == null) return;
    final timeout = (ntp ? _timeout : _httpTimeout).read(context);
    if (timeout == null) return;
    final gap = samples > 1 ? _gap.read(context) : 0;
    if (gap == null) return;
    final generation = ++_generation;
    _observations.clear();
    setState(() {
      _logs.remove(source);
      _inspecting.add(source);
      _results[source] = _TimeResult.pending();
    });
    final r = await inspectTime(
      source,
      onReading: (v, e) => _reading(source, generation, v, e),
      ntpSamples: samples,
      timeout: Duration(milliseconds: timeout),
      interval: Duration(milliseconds: gap),
      cancelled: () => generation != _generation,
      onProgress: (log) {
        if (mounted && generation == _generation) {
          setState(() => _logs[source] = log);
        }
      },
    );
    if (!mounted || generation != _generation) return;
    setState(() {
      _inspecting.remove(source);
      _logs[source] = r.log;
      _results[source] = r.best == null
          ? _TimeResult.failed(r.error ?? '失败')
          : _TimeResult.done(r.best);
    });
    ReportScope.read(context)?.record(
      '单源授时',
      '${source.address}\n${r.log}',
      observations: () => _observations,
    );
  }

  String _report() {
    final buffer = StringBuffer('名称,地址,协议,偏差ms,往返ms,层级,参考,状态\n');
    for (final s in _visible) {
      final r = _results[s];
      final sample = r?.sample;
      buffer.writeln(
        [
              s.name,
              s.address,
              s.protocolLabel,
              sample?.offsetMs.toStringAsFixed(1) ?? '',
              sample?.rttMs.toStringAsFixed(1) ?? '',
              sample?.stratum ?? '',
              sample?.refId ?? '',
              status(r),
            ]
            .map((v) {
              final field = v.toString();
              return field.contains(RegExp(r'[,"\r\n]'))
                  ? '"${field.replaceAll('"', '""')}"'
                  : field;
            })
            .join(','),
      );
    }
    return buffer.toString();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sources = _visible;
    final reference = _effectiveReference;
    final refSample = reference == null ? null : _results[reference]!.sample;
    final ok = sources.where((s) => _results[s]?.sample != null).length;
    final failed = sources.where((s) => _results[s]?.error != null).length;

    final rows = [
      for (final s in sources)
        () {
          final r = _results[s];
          final sample = r?.sample;
          return [
            '${s == reference ? '★ ' : ''}${s.name}',
            s.protocolLabel,
            sample == null ? '—' : fmtOffset(sample.offsetMs),
            sample == null ? '—' : fmtMs(sample.rttMs),
            sample?.stratum == null
                ? '—'
                : '${sample!.stratum}${sample.refId == null ? '' : ' · ${sample.refId}'}',
            status(r),
          ];
        }(),
    ];

    final tested = sources.where((s) => _results[s]?.busy == false).length;
    final testing = _running || _inspecting.isNotEmpty;
    final NetStatus frameStatus;
    if (_inspecting.isNotEmpty) {
      frameStatus = NetStatus.running('单独测试 · ${_inspecting.first.name}');
    } else if (_running) {
      frameStatus = NetStatus.running(
        '正在测试 · $tested / ${sources.length} · 成功 $ok',
      );
    } else if (ok == 0 && failed == 0) {
      frameStatus = const NetStatus.idle('未测试');
    } else if (refSample == null) {
      frameStatus = NetStatus.error('全部失败（$failed 个），请检查网络或 UDP 123 端口');
    } else {
      final offset = refSample.offsetMs.abs();
      final text =
          '本机偏差 ${fmtOffset(refSample.offsetMs)} · 成功 $ok / 失败 $failed';
      frameStatus = offset > 1000
          ? NetStatus.error('$text · 请校准系统时间')
          : offset > 100 || failed > 0
          ? NetStatus.warn(text)
          : NetStatus.ok(text);
    }

    return NetToolFrame(
      title: '网络授时',
      minBodyHeight: 500,
      minBodyWidth: 420 + 320 + NetSplit.handleExtent,
      status: frameStatus,
      description:
          '对比国内外 NTP 服务器和常用 HTTP 授时接口，检测本机时钟偏差。'
          '偏差 = 服务器时间 − 本机时间，正值表示本机偏慢。单源和批量测试均使用对应协议的超时。次数和间隔仅用于单源 NTP。不会修改系统时间。',
      controls: [
        NetDropdown<String>(
          label: '范围',
          value: _filter,
          items: _filters,
          width: 120,
          onChanged: testing ? null : (v) => setState(() => _setFilter(v)),
        ),
        NetButton(
          label: testing ? '停止' : '全部测试',
          icon: testing ? Icons.stop : Icons.play_arrow,
          onPressed: testing
              ? _stop
              : sources.isEmpty
              ? null
              : _runAll,
        ),
        NetField(
          controller: _custom,
          label: '自定义',
          hint: '示例：ntp.example.com 或 https://www.example.com',
          width: 320,
          onSubmitted: (_) => _runCustom(),
        ),
        NetButton(
          label: '测试',
          primary: false,
          onPressed: testing ? null : _runCustom,
        ),
        _samples.field(enabled: !testing, width: 150),
        _gap.field(enabled: !testing, width: 143),
        _timeout.field(enabled: !testing, width: 143),
        _httpTimeout.field(enabled: !testing, width: 150),
        if (_observations.isNotEmpty) AnalysisButton(() => _observations),
        NetButton(
          label: '复制 CSV',
          icon: Icons.copy,
          primary: false,
          onPressed: tested == 0 ? null : () => copyText(context, _report()),
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: testing || (_results.isEmpty && _customSources.isEmpty)
              ? null
              : () => setState(() {
                  _results.clear();
                  _observations.clear();
                  _logs.clear();
                  _customSources.clear();
                  _reference = null;
                  if (_selected?.region == TimeRegion.custom) _selected = null;
                }),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectionArea(
            child: NetPanel(
              child: Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _ClockView(
                    active: widget.active,
                    offsetMs: refSample?.offsetMs,
                  ),
                  NetStat(
                    '本机偏差',
                    refSample == null ? '—' : fmtOffset(refSample.offsetMs),
                    color: refSample == null
                        ? null
                        : refSample.offsetMs.abs() > 1000
                        ? scheme.error
                        : refSample.offsetMs.abs() > 100
                        ? netStateColor(context, NetState.warn)
                        : netStateColor(context, NetState.ok),
                  ),
                  NetStat('参考源', reference?.name ?? '—'),
                  NetStat.timed(
                    '参考往返',
                    TimingValue(TimingKind.rtt, refSample?.rttMs),
                  ),
                  NetStat('成功 / 失败', '$ok / $failed'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: NetSplit(
              axis: Axis.horizontal,
              initial: 0.58,
              minFirst: 420,
              minSecond: 320,
              first: NetTable(
                columns: const ['名称', '协议', '偏差', '往返', '层级 · 参考', '状态'],
                flex: const [3, 3, 2, 2, 3, 4],
                rows: rows,
                cellColor: (i, column) {
                  final result = _results[sources[i]];
                  if (column == 3) {
                    return TimingKind.rtt.color(context, result?.sample?.rttMs);
                  }
                  if (column != 5) return null;
                  if (result == null || result.busy) return null;
                  return netStateColor(
                    context,
                    result.error != null
                        ? NetLog.failure(result.error!)
                        : status(result) == '正常'
                        ? NetState.ok
                        : NetState.warn,
                  );
                },
                selected: _selected == null || !sources.contains(_selected)
                    ? null
                    : sources.indexOf(_selected!),
                rowColors: [
                  for (final s in sources)
                    _results[s]?.error != null
                        ? netStateColor(
                            context,
                            NetLog.failure(_results[s]!.error!),
                          ).withValues(alpha: 0.06)
                        : null,
                ],
                onRowTap: (i) => setState(() => _selected = sources[i]),
                empty: '没有符合条件的授时源',
              ),
              second: _selected == null
                  ? const _SourceHint()
                  : _detail(context, _selected!, reference),
            ),
          ),
          const SizedBox(height: 8),
          SelectionArea(
            child: Text(
              '点击一行查看接口详情并单独测试，★ 为当前参考源。全部测试时 NTP 每个源采样 3 次取往返最短的一次；'
              'HTTP Date 和秒级接口误差约 ±500 ms。公司或校园网络可能拦截 UDP 123 端口。',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _detail(BuildContext context, TimeSource s, TimeSource? reference) {
    final scheme = Theme.of(context).colorScheme;
    final r = _results[s];
    final sample = r?.sample;
    final busy = _inspecting.contains(s) || (r?.busy ?? false);
    final isNtp = s.protocol == TimeProtocol.ntp;
    final (host, port) = isNtp ? s.ntpEndpoint : ('', 0);
    final manual = _reference == s;
    final info = <(String, String)>[
      ('协议', isNtp ? 'NTP（SNTP v4，UDP）' : s.protocolLabel),
      ('地区', s.regionLabel),
      if (isNtp) ...[
        ('主机', host),
        ('端口', '$port'),
      ] else ...[
        ('请求', 'GET'),
        ('URL', s.address),
      ],
      ('时间字段', s.fieldLabel),
      ('精度', s.precisionLabel),
    ];
    final result = <(String, String)>[
      if (sample != null) ...[
        ('本机偏差', fmtOffset(sample.offsetMs)),
        ('往返', fmtMs(sample.rttMs)),
        if (sample.stratum != null) ('层级', '${sample.stratum}'),
        if (sample.refId != null && sample.refId!.isNotEmpty)
          ('参考标识', sample.refId!),
        if (sample.ip != null) ('服务器 IP', sample.ip!),
        ('服务器时间', _clock(sample.serverTime.toLocal())),
      ],
      if (r?.error != null) ('错误', r!.error!),
    ];
    final NetStatus status = busy
        ? const NetStatus.running('测试中')
        : r?.error != null
        ? NetStatus.error(
            NetLog.failure(r!.error!) == NetState.timeout ? '超时' : '失败',
          )
        : sample == null
        ? const NetStatus.idle('未测试')
        : clockStatus(sample) != '正常'
        ? NetStatus.warn(clockStatus(sample))
        : const NetStatus.ok('正常');

    Widget rows(List<(String, String)> items) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (k, v) in items)
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 72,
                  child: SelectionArea(
                    child: Text(
                      k,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: SelectableText(
                    v,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
      ],
    );

    Widget section(String title) => Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 6),
      child: SelectionArea(
        child: Text(
          title,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: scheme.primary,
          ),
        ),
      ),
    );

    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    isNtp ? Icons.schedule : Icons.http,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SelectionArea(
                    key: ObjectKey(s),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${s == reference ? '★ ' : ''}${s.name}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          s.address,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                NetStatusChip(status, compact: true),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outline),
          Expanded(
            child: NetSplit(
              initial: 0.55,
              minFirst: 140,
              minSecond: 100,
              first: ListView(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 8),
                children: [
                  section('接口详情'),
                  rows(info),
                  if (result.isNotEmpty) ...[section('最近结果'), rows(result)],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      NetButton(
                        label: '单独测试',
                        icon: Icons.play_arrow,
                        busy: busy,
                        onPressed: _running || _inspecting.isNotEmpty
                            ? null
                            : () => _inspect(s),
                      ),
                      NetButton(
                        label: manual ? '取消参考源' : '设为参考源',
                        icon: manual ? Icons.star : Icons.star_outline,
                        primary: false,
                        onPressed: sample == null && !manual
                            ? null
                            : () => setState(
                                () => _reference = manual ? null : s,
                              ),
                      ),
                      NetButton(
                        label: '复制地址',
                        icon: Icons.copy,
                        primary: false,
                        onPressed: () => copyText(context, s.address),
                      ),
                    ],
                  ),
                ],
              ),
              second: Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                child: NetTextBlock(
                  _logs[s] ?? '',
                  lineState: NetLog.line,
                  placeholder: isNtp
                      ? '点击「单独测试」按上方次数采样，显示每次的偏差、往返和层级'
                      : '点击「单独测试」显示 HTTP 状态码、响应头、响应体和解析结果',
                  onClear: _logs[s] == null
                      ? null
                      : () => setState(() => _logs.remove(s)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SourceHint extends StatelessWidget {
  const _SourceHint();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SelectionArea(
      child: NetPanel(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.schedule, size: 40, color: scheme.primary),
              const SizedBox(height: 10),
              const Text(
                '选择左侧授时源',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                '查看接口地址、请求方式、时间字段和精度，\n并可单独测试、查看原始响应或逐次采样结果。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 本机时间与按参考偏差校正后的网络时间，可见时每 50 ms 刷新。
class _ClockView extends StatefulWidget {
  const _ClockView({required this.active, required this.offsetMs});

  final bool active;
  final double? offsetMs;

  @override
  State<_ClockView> createState() => _ClockViewState();
}

class _ClockViewState extends State<_ClockView> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _ClockView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _sync();
  }

  void _sync() {
    _timer?.cancel();
    _timer = widget.active
        ? Timer.periodic(
            const Duration(milliseconds: 50),
            (_) => setState(() {}),
          )
        : null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final offset = widget.offsetMs;
    Widget clock(String label, String value, {Color? color}) => Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              color: color,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        clock('本机时间', _clock(now)),
        clock(
          '网络时间',
          offset == null
              ? '--:--:--.---'
              : _clock(
                  now.add(Duration(microseconds: (offset * 1000).round())),
                ),
          color: scheme.primary,
        ),
      ],
    );
  }
}
