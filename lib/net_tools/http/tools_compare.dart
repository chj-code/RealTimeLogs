import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_probes.dart';
import '../core/probe_attempt.dart';
import '../history/trend_dialog.dart';
import '../logs/probe_log.dart';
import 'http_chain.dart';

Uri parseEndpoint(String value, {bool tlsOnly = false}) {
  final input = value.trim();
  final uri = Uri.tryParse(input.contains('://') ? input : 'https://$input');
  if (uri == null ||
      uri.host.isEmpty ||
      uri.host.contains(RegExp(r'\s')) ||
      uri.userInfo.isNotEmpty ||
      uri.port < 1 ||
      uri.port > 65535 ||
      !(uri.scheme == 'https' || (!tlsOnly && uri.scheme == 'http'))) {
    throw FormatException(
      tlsOnly ? '请输入 HTTPS 域名或地址' : '请输入 HTTP 或 HTTPS 地址，请勿包含账号密码',
    );
  }
  return uri.removeFragment();
}

String certRemaining(DateTime expiry, DateTime now) {
  final left = expiry.difference(now);
  if (left <= Duration.zero) return '已过期';
  if (left.inDays == 0) return '不足 1 天';
  return '剩余 ${left.inDays} 天';
}

class EndpointResult {
  EndpointResult(this.uri);
  final Uri uri;
  HttpTiming? timing;
  double? elapsedMs;
  String? error;
  bool done = false;
  final attempt = ProbeAttempt();
  Future<void> run(Duration timeout, {bool tlsOnly = false}) async {
    final clock = Stopwatch()..start();
    try {
      timing = await attempt.run(
        timeout,
        () => HttpProbe.run(
          uri,
          method: 'HEAD',
          timeout: timeout,
          handshakeOnly: tlsOnly,
          requireTrustedCertificate: true,
          attempt: attempt,
          onProgress: (t) {
            if (attempt.active) timing = t;
          },
        ),
      );
      if (tlsOnly && timing?.certificate == null) error = '未取得证书';
      if (!tlsOnly) error = timing?.certificateError;
    } catch (e) {
      error ??= errorText(e);
    }
    elapsedMs = timing?.totalMs ?? clock.elapsedMicroseconds / 1000;
    done = true;
  }

  bool get warning =>
      error != null ||
      timing?.certificateError != null ||
      (int.tryParse(timing?.statusLine?.split(' ').elementAtOrNull(1) ?? '') ??
              0) >=
          400;
  Map<String, TimingValue> get times {
    final t = timing;
    double? phase(double? end, double? start) =>
        end == null || start == null ? null : end - start;
    return {
      'DNS 耗时': TimingValue(TimingKind.dns, t?.dnsMs, measuredOnFailure: true),
      'TCP 连接': TimingValue(
        TimingKind.rtt,
        phase(t?.connectMs, t?.dnsMs),
        measuredOnFailure: true,
      ),
      'TLS 握手': TimingValue(
        TimingKind.tls,
        phase(t?.tlsMs, t?.connectMs),
        measuredOnFailure: true,
      ),
      '请求写入': TimingValue(
        TimingKind.write,
        phase(t?.requestSentMs, t?.tlsMs ?? t?.connectMs),
      ),
      '等待响应首字节': TimingValue(TimingKind.wait, t?.responseWaitMs),
      '累计首字节耗时': TimingValue(TimingKind.ttfb, t?.firstByteMs),
      '接收响应头': TimingValue(
        TimingKind.headers,
        phase(t?.headersMs, t?.firstByteMs),
      ),
      '总耗时': TimingValue(
        TimingKind.total,
        elapsedMs,
        measuredOnFailure: t?.totalMs != null,
      ),
    };
  }

  Map<String, String> rows() {
    final t = timing;
    final cert = t?.certificate;
    return {
      '目标': uri.toString(),
      '结果': error ?? t?.statusLine ?? (done ? '无 HTTP 状态' : '检测中…'),
      '开始时间': t == null ? '—' : probeStamp(t.startedAt),
      '阶段': t?.stage ?? '—',
      '解析地址': t?.resolvedAddress ?? '—',
      '全部解析地址': t?.addresses.join(', ') ?? '—',
      '本地端点': t?.localEndpoint ?? '—',
      '目标端口': '${uri.port}',
      '请求头字节': t?.requestSentMs == null ? '—' : '${t!.requestHeaderBytes} B',
      '响应头字节': t?.headersMs == null ? '—' : '${t!.headerBytes} B',
      '协商协议': t?.alpn ?? '—',
      for (final item in times.entries) item.key: item.value.text,
      '证书校验': uri.scheme == 'http'
          ? '明文 HTTP'
          : cert == null
          ? '—'
          : t?.certificateError == null
          ? '通过'
          : '未通过',
      '证书到期': cert == null ? '—' : reportTime(cert.endValidity),
      '证书主题': cert?.subject ?? '—',
      '颁发者': cert?.issuer ?? '—',
    };
  }
}

class CompareTool extends StatefulWidget {
  const CompareTool({super.key});
  @override
  State<CompareTool> createState() => _CompareToolState();
}

class _CompareToolState extends State<CompareTool> {
  static const _letters = 'ABCDEF';
  String _label(int index) => '环境 ${_letters[index]}';
  final _fields = [TextEditingController(), TextEditingController()];
  final _inputs = ScrollController();
  final _horizontal = ScrollController();
  double _labelWidth = 118;
  final _timeout = NetNumber.time(
    '超时',
    '10',
    max: 120000,
    timeoutKey: 'compare',
  );
  final _cycles = NetNumber('次数', '1', 1, 500, const [
    '1',
    '3',
    '5',
    '10',
    '30',
    '100',
  ]);
  final _interval = NetNumber.time('间隔', '2', min: 100, max: 3600000);
  final _pause = ProbePause();
  final _points = <TrendPoint>[];
  final _archive = <Observation>[];
  int _round = 0, _total = 1;
  bool _waiting = false;
  late HistoryRun _session;
  List<EndpointResult> _results = [];
  bool _busy = false;
  bool _stopped = false;
  @override
  void dispose() {
    _cancel();
    for (final field in _fields) {
      field.dispose();
    }
    _inputs.dispose();
    _horizontal.dispose();
    _cycles.dispose();
    _interval.dispose();
    _timeout.dispose();
    super.dispose();
  }

  void _add() {
    if (_busy || _fields.length >= _letters.length) return;
    setState(() {
      _fields.add(TextEditingController());
      _results = [];
      _points.clear();
      _archive.clear();
      _round = 0;
      _stopped = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _inputs.hasClients) {
        _inputs.jumpTo(_inputs.position.maxScrollExtent);
      }
    });
  }

  void _remove(int index) {
    if (_busy || _fields.length <= 2) return;
    setState(() {
      _fields.removeAt(index).dispose();
      _results = [];
      _points.clear();
      _archive.clear();
      _round = 0;
      _stopped = false;
    });
  }

  void _cancel() {
    _busy = false;
    _pause.cancel();
    _waiting = false;
    _stopped = true;
    for (final row in _results) {
      row.attempt.cancel();
    }
  }

  Future<void> _run() async {
    if (_busy) return;
    final ms = _timeout.read(context);
    if (ms == null) return;
    final count = _cycles.read(context);
    if (count == null) return;
    final gap = count == 1 ? 0 : _interval.read(context);
    if (gap == null) return;
    final results = <EndpointResult>[];
    for (final (index, field) in _fields.indexed) {
      try {
        final uri = parseEndpoint(field.text);
        final duplicate = results.indexWhere((r) => r.uri == uri);
        if (duplicate >= 0) {
          AppToast.show(
            context,
            '${_label(index)} 与${_label(duplicate)} 地址相同，请修改',
          );
          return;
        }
        results.add(EndpointResult(uri));
      } on FormatException catch (e) {
        AppToast.show(context, '${_label(index)} · ${e.message}');
        return;
      }
    }
    if (_horizontal.hasClients) _horizontal.jumpTo(0);
    final session = _session = HistoryRun();
    _total = count;
    _points.clear();
    _archive.clear();
    _busy = true;
    _stopped = false;
    bool active() => mounted && _busy && _session == session;
    for (var i = 1; i <= count; i++) {
      if (i > 1) {
        setState(() => _waiting = true);
        await _pause.wait(Duration(milliseconds: gap));
        if (!active()) return;
      }
      final start = DateTime.now();
      final current = i == 1
          ? results
          : [for (final item in results) EndpointResult(item.uri)];
      setState(() {
        _round = i;
        _waiting = false;
        _results = current;
      });
      await Future.wait(
        current.map((item) async {
          await item.run(Duration(milliseconds: ms));
          if (active()) setState(() {});
        }),
      );
      if (!active()) return;
      for (final (index, item) in current.indexed) {
        _points.add(
          TrendPoint(
            start,
            '${_label(index)} · ${item.uri}',
            {
              ...item.times,
              '总耗时': TimingValue(TimingKind.total, item.timing?.totalMs),
            },
            failed: item.warning,
            status: item.error ?? item.timing?.statusLine ?? '无 HTTP 状态',
          ),
        );
        final point = _points.last;
        final fields = item.rows();
        _archive.add(
          Observation(
            start,
            point.series,
            point.status,
            failed: item.warning,
            bars: item.timing == null
                ? const []
                : httpBars(item.timing!, item.uri.scheme == 'https'),
            metrics: {
              for (final e in point.values.entries) '${e.key} ms': ?e.value.ms,
            },
            facts: {
              '轮次': '$_round',
              '目标 IP': item.timing?.resolvedAddress ?? '—',
              if (item.error != null) '异常阶段': item.timing?.stage ?? '连接',
            },
            detail:
                '第 $_round 轮 · ${_label(index)}\n${fields.entries.map((e) => "${e.key}  ${e.value}").join("\n")}',
          ),
        );
      }
      if (mounted && i < count) {
        ReportScope.read(context)?.history?.save(
          '环境对比',
          _text,
          run: session,
          finished: false,
          trends: () => _points,
          observations: () => _archive,
        );
      }
    }
    setState(() => _busy = false);
    _record();
  }

  void _record() {
    ReportScope.read(context)?.record(
      '环境对比',
      '${_stopped ? "手动停止\n" : ""}$_text',
      run: _session,
      trends: () => _points,
      observations: () => _archive,
    );
  }

  String get _text => [
    if (_total > 1) '完成 ${_points.length ~/ _results.length}/$_total 轮 · 各轮详情',
    if (_points.isNotEmpty) trendDiagnosis(_points, '总耗时'),
    for (final row in _archive) row.detail,
    if (_archive.isEmpty ||
        (_stopped && _archive.length < _results.length * _round))
      for (final (i, item) in _results.indexed)
        '${_label(i)}\n${item.rows().entries.map((e) => "${e.key}  ${e.value}").join("\n")}',
  ].join('\n\n');

  NetStatus get _status {
    if (_busy) {
      return NetStatus.running(
        _waiting
            ? '已完成 $_round/$_total 轮 · 等待下一轮'
            : '${_total > 1 ? "第 $_round/$_total 轮 · " : ""}已返回 ${_results.where((r) => r.done).length}/${_results.length}',
      );
    }
    if (_stopped) return const NetStatus.warn('已停止');
    if (_results.isEmpty) return const NetStatus.idle('待检测');
    if (_total > 1) {
      final errors = _points.where((p) => p.failed).length;
      return errors == 0
          ? NetStatus.ok('已完成 $_round 轮 · 下表为末轮结果')
          : NetStatus.warn('$_round 轮中 $errors 次异常 · 下表为末轮结果');
    }
    final warnings = _results.where((e) => e.warning).length;
    if (warnings > 0) return NetStatus.warn('$warnings 个环境异常，请核对结果');
    final times = [for (final r in _results) ?r.timing?.totalMs];
    if (times.length != _results.length) return const NetStatus.ok('已完成');
    final best = times.reduce(min);
    final worst = times.reduce(max);
    if (best == worst) return const NetStatus.ok('已完成');
    final fastest = [
      for (final (i, t) in times.indexed)
        if (t == best) _letters[i],
    ].join('、');
    final diff = fmtMs(worst - best);
    return NetStatus.ok(
      times.length == 2 ? '本次 $fastest 快 $diff' : '$fastest 最快 · 相差 $diff',
    );
  }

  Widget _addresses() => LayoutBuilder(
    builder: (context, box) {
      final count = min(
        _fields.length,
        (box.maxWidth / 260).floor().clamp(1, 3),
      );
      final width = (box.maxWidth - (count - 1) * 10) / count;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 164),
        child: SingleChildScrollView(
          controller: _inputs,
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final (index, field) in _fields.indexed)
                SizedBox(
                  key: ObjectKey(field),
                  width: width,
                  child: Row(
                    children: [
                      Expanded(
                        child: NetField(
                          label: _label(index),
                          controller: field,
                          hint: 'https://example.com/',
                          enabled: !_busy,
                          width: null,
                        ),
                      ),
                      if (_fields.length > 2)
                        IconButton(
                          tooltip: '移除${_label(index)}',
                          icon: const Icon(Icons.close, size: 17),
                          onPressed: _busy ? null : () => _remove(index),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );

  void _stop() {
    setState(_cancel);
    for (final item in _results) {
      if (!item.done) item.error = '手动停止';
    }
    _record();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _results.isNotEmpty && !_busy && !_stopped;
    return NetToolFrame(
      title: '环境对比',
      status: _status,
      description:
          '并行对比 2 至 6 个网址，建议使用相同路径。发送 HEAD 请求，不跟随重定向。证书校验失败时停止握手，差异项会高亮显示。横条按同一行有效耗时的最大值缩放，越短越快。',
      controls: [
        _addresses(),
        const TimingHelp(),
        NetButton(
          label: '添加环境',
          icon: Icons.add,
          primary: false,
          onPressed: _busy || _fields.length >= _letters.length ? null : _add,
        ),
        _timeout.field(enabled: !_busy),
        _cycles.field(enabled: !_busy, width: 105),
        _interval.field(enabled: !_busy, width: 120),
        NetButton(
          label: _busy ? '停止' : '开始对比',
          icon: _busy ? Icons.stop : Icons.compare_arrows,
          onPressed: _busy ? _stop : _run,
        ),
        if (_archive.isNotEmpty) AnalysisButton(() => _archive),
        NetButton(
          label: '对比趋势',
          icon: Icons.show_chart,
          primary: false,
          onPressed: _points.isEmpty
              ? null
              : () =>
                    showTrends(context, '网址对比', _points, initialMetric: '总耗时'),
        ),
        NetButton(
          label: '复制',
          primary: false,
          onPressed: _results.isNotEmpty && !_busy
              ? () => copyText(context, _text)
              : null,
        ),
      ],
      child: _results.isEmpty
          ? const Center(child: SelectionArea(child: Text('填写各环境网址后开始对比')))
          : _table(ready),
    );
  }

  Widget _table(bool ready) =>
      LayoutBuilder(builder: (context, box) => _tableBody(ready, box.maxWidth));

  Widget _tableBody(bool ready, double maxWidth) {
    final colors = Theme.of(context).colorScheme;
    final tables = _results.map((e) => e.rows()).toList();
    final metrics = tables.first.keys.toList();
    final times = [
      for (final item in _results)
        item.warning ? <String, TimingValue>{} : item.times,
    ];
    const differences = {'结果', '解析地址', '证书校验', '证书到期', '证书主题', '颁发者'};
    // 窗口缩窄后，对比项列不能盖住全部环境列。
    final labelWidth = _labelWidth
        .clamp(72.0, max(72.0, maxWidth - 160))
        .toDouble();

    Widget row(String metric, {bool header = false}) {
      final highlight =
          ready &&
          differences.contains(metric) &&
          tables.skip(1).any((table) => table[metric] != tables.first[metric]);
      final background = header
          ? colors.surfaceContainerHighest
          : highlight
          ? Color.alphaBlend(
              colors.primary.withValues(alpha: 0.09),
              colors.surface,
            )
          : colors.surface;
      final bold = header || metric == '总耗时';
      final peak = times
          .map((t) => t[metric]?.ms)
          .whereType<double>()
          .fold(0.0, max);
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: colors.outlineVariant)),
          color: background,
        ),
        child: Stack(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: labelWidth),
                for (final (i, table) in tables.indexed)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SelectableText(
                            header ? _label(i) : table[metric]!,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: bold ? FontWeight.bold : null,
                              color: metric == '结果'
                                  ? netStateColor(
                                      context,
                                      _results[i].error != null
                                          ? NetLog.failure(_results[i].error!)
                                          : NetLog.http(table[metric]!) ??
                                                NetState.idle,
                                    )
                                  : times[i][metric]?.color(context),
                            ),
                          ),
                          if (peak > 0 && times[i][metric]?.ms != null) ...[
                            const SizedBox(height: 5),
                            LinearProgressIndicator(
                              value: times[i][metric]!.ms! / peak,
                              minHeight: 4,
                              borderRadius: BorderRadius.circular(3),
                              color: times[i][metric]!.color(context),
                              backgroundColor: colors.surfaceContainerHighest,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            // 横向查看后面的环境时，对比项固定在左侧。
            Positioned(
              left: 0,
              top: 0,
              bottom: 1,
              width: labelWidth,
              child: AnimatedBuilder(
                animation: _horizontal,
                builder: (_, child) => Transform.translate(
                  offset: Offset(
                    _horizontal.hasClients ? _horizontal.offset : 0,
                    0,
                  ),
                  child: child,
                ),
                child: Container(
                  padding: const EdgeInsets.only(left: 10, top: 10),
                  color: background,
                  child: SelectionArea(
                    child: Text(
                      metric,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return NetPanel(
      padding: 0,
      child: LayoutBuilder(
        builder: (context, box) => ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: Scrollbar(
            controller: _horizontal,
            thumbVisibility: true,
            notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
            child: SingleChildScrollView(
              controller: _horizontal,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: max(box.maxWidth, labelWidth + 205 * tables.length),
                child: Column(
                  children: [
                    Stack(
                      children: [
                        row('对比项', header: true),
                        AnimatedBuilder(
                          animation: _horizontal,
                          builder: (_, child) => Positioned(
                            left:
                                labelWidth -
                                5 +
                                (_horizontal.hasClients
                                    ? _horizontal.offset
                                    : 0),
                            top: 0,
                            bottom: 0,
                            width: 10,
                            child: child!,
                          ),
                          child: NetColumnHandle(
                            onDrag: (dx) => setState(
                              () => _labelWidth = (_labelWidth + dx).clamp(
                                72.0,
                                max(72.0, box.maxWidth - 160),
                              ),
                            ),
                            onReset: () => setState(() => _labelWidth = 118),
                          ),
                        ),
                      ],
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.only(bottom: 14),
                        itemCount: metrics.length,
                        itemBuilder: (_, index) => row(metrics[index]),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
