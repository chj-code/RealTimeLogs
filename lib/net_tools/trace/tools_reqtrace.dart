import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/network_history.dart';
import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../connectivity/ip_geo.dart';
import '../connectivity/ip_geo_dialog.dart';
import '../connectivity/route_probe_settings.dart';
import '../core/net_system.dart';
import '../history/trend_dialog.dart';
import '../http/http_editor.dart';
import '../http/http_request.dart';
import 'req_trace.dart';

/// 类似抓包工具的请求链路视图：逐个请求记录 DNS、TCP、TLS、HTTP 收发，
/// 跟随跳转，并可追踪到每个服务器地址经过的网络节点。
class RequestTraceTool extends StatefulWidget {
  const RequestTraceTool({
    super.key,
    this.parseCurl,
    this.initialTrace,
    this.input,
  });
  final HttpProbeInput? input;
  final RequestTrace? initialTrace;
  final CurlParser? parseCurl;

  @override
  State<RequestTraceTool> createState() => _RequestTraceToolState();
}

class _RequestTraceToolState extends State<RequestTraceTool> {
  late final _input = widget.input ?? HttpProbeInput();
  bool _crossOrigin = true;
  bool _tlsProbe = true;
  bool _routesOn = true;
  int _routeEvery = 0;
  RouteProbeOptions _routeOptions = RouteProbeSettings.initial('traceHop');
  bool _online = false;
  bool _allowBad = false;
  bool _compare = true;

  final _count = NetNumber('次数', '1', 1, 100000, const [
    '1',
    '5',
    '10',
    '30',
    '100',
  ], zeroLabel: '持续');
  final _timeout = NetNumber.time(
    '阶段超时',
    '15',
    max: 120000,
    timeoutKey: 'trace',
  );
  final _interval = NetNumber.time('间隔', '5', min: 1000, max: 3600000);

  /// 只为最近这么多轮保留完整记录，更早的轮次只留摘要。
  static const _keepTraces = 20;

  RequestTracer? _tracer;
  RequestTrace? _trace;
  final _log = TraceRoundLog();
  List<TraceRound> get _rounds => _log.rows;
  // 轻量采样与完整响应分开保留，避免为了对比而缓存正文。
  final _snapshots = <int, List<Observation>>{};
  List<Observation> _observations() =>
      _snapshots.values.expand((a) => a).toList();
  void _snapshot(TraceRound round) {
    final trace = round.trace;
    if (trace == null) return;
    final rows = <Observation>[];
    final byLabel = <String, List<TraceEvent>>{};
    for (final event in trace.events) {
      (byLabel[event.label] ??= []).add(event);
    }
    for (final h in trace.allHops) {
      final events = byLabel[h.label] ?? const <TraceEvent>[];
      final phases = h.measuredPhases;
      final routes = trace.routesFor(h).toList();
      final source = '${h.request.method} ${h.uri} · ${h.label}';
      rows.add(
        Observation(
          round.startedAt.add(
            Duration(microseconds: (h.startMs * 1000).round()),
          ),
          source,
          h.error ?? 'HTTP ${h.status ?? "—"}',
          failed: !h.comparable && !h.wasStopped,
          warn: h.wasStopped || h.capped,
          metrics: {
            for (final (label, start, end) in phases) '$label ms': end - start,
            if (h.totalMs != null && h.hasResponse) '总耗时 ms': h.totalMs!,
          },
          facts: {
            '轮次': '${round.index + 1}',
            if (trace.stageTimeout case final duration?)
              '阶段超时': '${duration.inMilliseconds} ms',
            if (h.remoteAddress != null) '目标 IP': h.remoteAddress!,
            if (routes.isNotEmpty)
              '路径': routes
                  .map(
                    (r) =>
                        '${r.address} · ${r.hops.map((n) => n.address ?? "*").join(" → ")}',
                  )
                  .join('\n'),
            if (h.error != null) '最后完成阶段': phases.lastOrNull?.$1 ?? '无',
            if (h.wasStopped)
              '采样状态': '已停止'
            else if (h.error != null)
              '异常阶段': h.stage
            else if ((h.status ?? 0) >= 400)
              '异常阶段': 'HTTP ${h.status! ~/ 100}xx',
            if (!h.wasStopped) ...{
              if (h.connects.isNotEmpty || h.connectMs != null)
                'TCP': h.connectMs == null ? '失败' : '成功',
              if (h.secure && h.connectMs != null)
                'TLS': h.tlsMs == null ? '失败' : '成功',
              'HTTP 响应': h.status == null ? '失败' : '成功',
              if (h.status != null)
                'HTTP 2xx': h.status! >= 200 && h.status! < 300 ? '成功' : '失败',
            },
            '响应体': '${h.wireBytes} B',
            if (h.redirect != null) '跳转地址': '${h.redirect}',
          },
          bars: [
            for (final (label, start, end) in phases)
              (label, h.startMs + start, end - start),
          ],
          detail: [
            for (final r in routes) ...[
              r.observationFor(h),
              r.analysis.summary,
              for (final node in r.hops)
                if (node.probe != null) node.probe!.detail,
            ],
            for (final c in h.connects)
              '连接 ${c.address} · ${c.ms} ms · ${c.error ?? "成功"}',
            for (final e in events.take(150))
              '${e.ms.toStringAsFixed(2)} ms · ${e.layer.label} ${e.direction} ${e.summary} (${e.bytes} B)',
            if (events.length > 150) '事件较多，仅保存前 150 条',
          ].join('\n'),
        ),
      );
    }
    _snapshots[round.index] = rows;
    if (_snapshots.length > 200) {
      _snapshots.remove(_snapshots.keys.skip(1).first);
    }
  }

  final _recent = <List<TrendPoint>>[];
  List<TrendPoint> _samples() => _recent.expand((p) => p).toList();
  void _remember(TraceRound round) {
    _recent.add(traceSamples(round));
    if (_recent.length > 200) _recent.removeAt(0);
  }

  /// 正在查看的轮次；为空时跟随最新一轮。
  TraceRound? _viewing;
  bool _running = false;
  bool _stopping = false;
  int? _target;
  Completer<void>? _wake;
  String? _phase;
  String? _error;
  int _hop = 0;

  /// 多 IP 对比中选中的单个地址请求；为空时查看跳转链本身。
  ChainHop? _focus;
  int? _event;
  TraceLayer? _layer;
  String? _labelFilter;
  Timer? _tick;
  bool _dbDownloading = false;
  double? _dbProgress;

  bool get _busy => _running;

  @override
  void initState() {
    super.initState();
    if (widget.initialTrace case final trace?) {
      _trace = trace;
      _log.add(TraceRound(0, trace.startedAt, trace)..finish());
      _remember(_rounds.last);
      _snapshot(_rounds.last);
      _hop = max(0, trace.hops.length - 1);
      _input.apply(trace.request);
    }
  }

  @override
  void dispose() {
    _stop();
    _tick?.cancel();
    if (widget.input == null) _input.dispose();
    _count.dispose();
    _timeout.dispose();
    _interval.dispose();
    super.dispose();
  }

  void _stop() {
    _stopping = true;
    _tracer?.cancel();
    if (!(_wake?.isCompleted ?? true)) _wake!.complete();
  }

  // 跳转序号和地址共同标识一次请求。同一个 IP 可能出现在多次跳转中。
  void _select(ChainHop hop, {int? event, bool allEvents = false}) {
    setState(() {
      _hop = hop.index;
      _focus = hop.pinned == null ? null : hop;
      _labelFilter = allEvents ? null : hop.label;
      _event = event;
    });
  }

  void _view(TraceRound round) {
    final trace = round.trace;
    if (trace == null) {
      AppToast.show(context, '保留首轮和最近 $_keepTraces 轮的完整记录，该轮仅有统计摘要');
      return;
    }
    setState(() {
      _viewing = identical(round, _rounds.lastOrNull) ? null : round;
      _trace = trace;
      _hop = max(0, trace.hops.length - 1);
      _focus = null;
      _event = null;
      _labelFilter = null;
    });
  }

  void _onUpdate() {
    if (_tick?.isActive ?? false) return;
    _tick = Timer(const Duration(milliseconds: 80), () {
      if (mounted) setState(() {});
    });
  }

  Future<void> _edit() async {
    try {
      final result = await _input.edit(
        context,
        widget.parseCurl,
        fullTrace: true,
      );
      if (result == null || !mounted || _busy) return;
      setState(() {
        _input.apply(result);
        _count.text = '1';
      });
    } on FormatException catch (e) {
      if (mounted) AppToast.show(context, e.message);
    }
  }

  Future<void> _run() async {
    if (_busy) return;
    final ProbeRequest request;
    try {
      request = _input.request;
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    final timeoutMs = _timeout.read(context);
    if (timeoutMs == null) return;
    final timeout = Duration(milliseconds: timeoutMs);
    final count = _count.read(context);
    if (count == null) return;
    final interval = count == 1 ? 0 : _interval.read(context);
    if (interval == null) return;
    if (!request.readOnly) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('确认发送 ${request.method} 请求？'),
          content: SizedBox(
            width: 480,
            child: SelectableText(
              '${request.uri}\n\n请求头 ${request.headers.length} 项 · 正文 ${request.bytes.length} B\n'
              '该操作可能修改服务端数据。307 / 308 跳转会再次发送正文。'
              '${count == 1 ? '' : '\n将重复发送${count == 0 ? '，直到手动停止' : ' $count 次'}。'}',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            NetButton(label: '确认发送', onPressed: () => Navigator.pop(ctx, true)),
          ],
        ),
      );
      if (!mounted || ok != true) return;
    }
    setState(() {
      _running = true;
      _stopping = false;
      _target = count;
      _log.clear();
      _recent.clear();
      _snapshots.clear();
      _viewing = null;
      _error = null;
    });
    final session = HistoryRun();
    try {
      for (var i = 0; count == 0 || i < count; i++) {
        if (i > 0) {
          setState(() => _phase = '等待下一轮');
          final wake = _wake = Completer<void>();
          final timer = Timer(Duration(milliseconds: interval), wake.complete);
          await wake.future;
          timer.cancel();
        }
        if (_stopping || !mounted) break;
        await _round(request, i, timeout);
        if (mounted && !_stopping && (count == 0 || i + 1 < count)) {
          ReportScope.read(context)?.history?.save(
            '请求链路追踪',
            '${request.method} ${request.uri}\n已完成 ${i + 1} 轮 · 阶段超时 $timeoutMs ms',
            run: session,
            finished: false,
            trends: _samples,
            observations: _observations,
          );
        }
        if (_stopping || !mounted) break;
      }
    } catch (e) {
      _error = errorText(e);
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _tracer = null;
          _phase = null;
        });
        final firstTrace = _rounds.firstOrNull?.index == 0
            ? _rounds.first.trace
            : null;
        ReportScope.read(context)?.record(
          '请求链路追踪',
          [
            '${request.method} ${request.uri}',
            _status.text,
            '阶段超时 $timeoutMs ms',
            if (_rounds.length > 1) ..._log.summary(),
            if (firstTrace != null) ...[
              for (final h in firstTrace.endpointsWithoutRoutes)
                h.endpointRecord,
              for (final route in firstTrace.routes.values) ...[
                '${route.address} · ${route.protocol} · ${route.observation}',
                if (route.probeOptions != null) route.probeOptions!.label,
                route.analysis.summary,
                for (final node in route.hops)
                  if (node.probe != null) node.probe!.detail,
                for (final h in route.endpoints(firstTrace))
                  route.endpointRecord(h),
              ],
            ],
            if (_recent.isNotEmpty)
              trendDiagnosis([for (final r in _recent) r.first], '实际用时'),
          ].join('\n'),
          run: session,
          trends: _samples,
          observations: _observations,
        );
      }
    }
  }

  /// 路径根据采集间隔复测，在线归属地只在首轮查询。
  Future<void> _round(ProbeRequest request, int index, Duration timeout) async {
    final first = index == 0;
    final tracer = RequestTracer(
      request,
      timeout: timeout,
      crossOrigin: _crossOrigin,
      tlsProbe: _tlsProbe,
      allowBadCertificate: _allowBad,
      compareAddresses: _compare,
      onUpdate: _onUpdate,
    );
    final round = TraceRound(index, DateTime.now(), tracer.trace);
    setState(() {
      _tracer = tracer;
      _log.add(round, viewing: _viewing);
      for (final old in _rounds.reversed.skip(_keepTraces)) {
        // 保留首轮作为比较基准。
        if (!identical(old, _viewing) && old.index != 0) old.trace = null;
      }
      _phase = '请求中';
      if (_viewing == null) {
        _trace = tracer.trace;
        _hop = 0;
        _focus = null;
        _event = null;
        _labelFilter = null;
      }
    });
    try {
      await tracer.run();
      // 路由和归属地查询可能很慢，HTTP 的耗时此时已经完整。
      round.finish();
      _remember(round);
      if (mounted && _viewing == null && _labelFilter == null) {
        setState(() => _hop = max(0, tracer.trace.hops.length - 1));
      }
      if (!tracer.cancelled) {
        await tracer.locateServers(online: _online && first);
      }
      if ((first || (_routeEvery > 0 && index % _routeEvery == 0)) &&
          _routesOn &&
          !tracer.cancelled &&
          tracer.trace.allHops.any((h) => h.attemptedAddresses.isNotEmpty)) {
        if (mounted) setState(() => _phase = '节点追踪中');
        await tracer.traceRoutes(
          online: _online && first,
          options: _routeOptions,
        );
      }
    } finally {
      if (!round.done) {
        round.finish();
        _remember(round);
      }
      _snapshot(round);
      if (mounted) setState(() => _tracer = null);
    }
  }

  NetStatus get _status {
    final trace = _trace;
    if (trace == null) return const NetStatus.idle('未开始');
    final last = trace.last;
    final label = [
      if (last?.status != null) 'HTTP ${last!.status}',
      '${trace.hops.length} 个请求',
      if (trace.totalMs != null) fmtMs(trace.totalMs),
    ].join(' · ');
    final multi = _target != 1 && _rounds.isNotEmpty;
    if (_busy) {
      final live = _tracer?.trace;
      final comparing =
          live != null &&
          live.compareTotal > 0 &&
          live.compareDone < live.compareTotal;
      final round = multi
          ? '第 ${_rounds.last.index + 1}${_target == 0 ? '' : '/$_target'} 轮 · '
          : '';
      return NetStatus.running(
        _phase == '等待下一轮'
            ? '$round等待下一轮 · 成功 ${_log.successes}/${_log.count}'
            : comparing
            ? '$round多 IP 对比 ${live.compareDone + 1}/${live.compareTotal}'
            : '$round${_phase ?? ''} · ${live?.last?.stage ?? ''}',
      );
    }
    if (multi && _rounds.length > 1) {
      final ok = _log.successes;
      final text = '${_log.count} 轮 · 成功 $ok';
      if (_stopping) return NetStatus.warn('$text · 已手动停止');
      return ok == _log.count
          ? NetStatus.ok(text)
          : ok == 0
          ? NetStatus.error(text)
          : NetStatus.warn(text);
    }
    if (last?.wasStopped == true) return NetStatus.warn('$label · 已停止');
    if (trace.compareStopped) return NetStatus.warn('$label · IP 对比已停止');
    if (last?.error != null) {
      return NetStatus.error('${last!.stage}失败 · ${last.error}');
    }
    if (trace.stopped != null) {
      return NetStatus.warn('$label · ${trace.stopped}');
    }
    if (last?.capped ?? false) return NetStatus.warn('$label · 正文达到读取上限');
    final variants = trace.variants.values.expand((group) => group);
    final failed = variants.where((v) => !v.comparable).length;
    final result = variants.isEmpty
        ? label
        : '主链路 $label · IP 对比 ${variants.length} 次，异常 $failed 次';
    return (last?.status ?? 0) >= 400 || failed > 0
        ? NetStatus.warn(result)
        : NetStatus.ok(result);
  }

  Future<void> _exportHar() async {
    final trace = _trace;
    if (trace == null) return;
    try {
      final saved = await FilePicker.saveFile(
        dialogTitle: '导出 HAR',
        fileName: 'request_trace_${DateTime.now().millisecondsSinceEpoch}.har',
        bytes: utf8.encode(traceToHar(trace)),
        mimeType: 'application/json',
      );
      if (mounted && saved != null) {
        AppToast.show(context, '已导出 HAR，可用浏览器开发者工具导入查看');
      }
    } catch (e) {
      if (mounted) AppToast.show(context, '导出失败，${errorText(e)}');
    }
  }

  Future<void> _manageDb() async {
    final action = await showIpDbDialog(context);
    if (!mounted) return;
    switch (action) {
      case IpDbAction.download:
        setState(() {
          _dbDownloading = true;
          _dbProgress = null;
        });
        try {
          await Ip2RegionStore.install(
            cancelled: () => !mounted,
            onProgress: (received, total) {
              if (mounted && total != null) {
                setState(() => _dbProgress = received / total);
              }
            },
          );
          if (mounted) AppToast.show(context, '离线 IP 库已安装，重新追踪后显示节点位置');
        } catch (e) {
          if (mounted && !isInstallCancelled(e)) {
            AppToast.show(context, '离线 IP 库下载失败：${errorText(e)}');
          }
        } finally {
          if (mounted) setState(() => _dbDownloading = false);
        }
      case IpDbAction.remove:
        await Ip2RegionStore.remove();
        if (mounted) setState(() {});
      case null:
        setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final trace = _trace;
    final hop = trace == null || trace.hops.isEmpty
        ? null
        : _focus ?? trace.hops[_hop.clamp(0, trace.hops.length - 1)];
    Widget option(
      String label,
      bool value,
      ValueChanged<bool> onChanged, {
      String? tip,
    }) {
      final chip = FilterChip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: value,
        visualDensity: VisualDensity.compact,
        onSelected: _busy ? null : (v) => setState(() => onChanged(v)),
      );
      return tip == null ? chip : Tooltip(message: tip, child: chip);
    }

    return NetToolFrame(
      title: '请求链路追踪',
      selectableBody: false,
      minBodyHeight: trace == null ? 120 : 350,
      minBodyWidth: trace == null ? 0 : 180 + 420 + NetSplit.handleExtent,
      modeBusy: _busy,
      status: !_busy && _focus != null && hop != null
          ? NetStatus(
              _hopState(hop),
              hop.hasResponse
                  ? '单 IP · HTTP ${hop.status}'
                  : '单 IP · ${hop.stage} · ${_hopStatus(hop)}',
            )
          : _status,
      description:
          '直连目标逐步记录 DNS、TCP、TLS 与 HTTP 收发事件，跟随完整跳转链，识别 CDN / 代理层，并追踪到每个服务器经过的网络节点。'
          '阶段超时分别用于解析、每个 IP 的连接、握手和收发等待。收到数据后重新计时。每跳超时在「探测设置」中调整。',
      controls: [
        ..._input.controls(
          busy: _busy,
          run: _run,
          edit: _edit,
          remove: () => setState(_input.clear),
          changeMethod: (v) => setState(() => _input.method = v),
        ),
        _count.field(enabled: !_busy, width: 100),
        _interval.field(enabled: !_busy, width: 110),
        _timeout.field(enabled: !_busy, width: 149),
        option(
          '跨源跳转',
          _crossOrigin,
          (v) => _crossOrigin = v,
          tip: '跟随到其他域名或协议；跨源时不发送 Authorization 和 Cookie',
        ),
        option(
          'TLS 参数探测',
          _tlsProbe,
          (v) => _tlsProbe = v,
          tip: '额外握手一次，读取 TLS 版本、密码套件和是否支持 HTTP/2',
        ),
        option(
          '多 IP 对比',
          _compare,
          (v) => _compare = v,
          tip: '域名解析出多个地址时，逐个地址直连再请求一次（最多 8 个），对比各 IP 的耗时、节点和内容；仅限 GET / HEAD',
        ),
        option(
          '节点追踪',
          _routesOn,
          (v) => _routesOn = v,
          tip:
              '对实际尝试的 IP（含连接失败）追踪路由。${NetSystem.supportsTcpTrace ? 'IPv4 优先使用 TCP' : '使用系统路由工具'}，'
              '重复检测可设置路径复测间隔',
        ),
        if (_routesOn)
          NetDropdown<int>(
            label: '复测路径',
            value: _routeEvery,
            items: const {
              0: '仅首轮',
              1: '每轮',
              5: '每 5 轮',
              10: '每 10 轮',
              30: '每 30 轮',
            },
            onChanged: _busy ? null : (v) => setState(() => _routeEvery = v),
          ),
        if (_routesOn)
          RouteProbeSettings(
            options: _routeOptions,
            timeoutKey: 'traceHop',
            onChanged: _busy ? null : (v) => setState(() => _routeOptions = v),
          ),
        option(
          '在线归属地',
          _online,
          (v) => _online = v,
          tip: '节点地址会发送到 ip-api.com 查询，用于补充境外位置和运营商',
        ),
        option(
          '忽略证书错误',
          _allowBad,
          (v) => _allowBad = v,
          tip: '证书未通过校验时仍继续发送请求，仅用于排查测试环境',
        ),
        NetButton(
          label: _busy ? '停止' : '开始追踪',
          icon: _busy ? Icons.stop : Icons.play_arrow,
          onPressed: _busy ? () => setState(_stop) : _run,
        ),
        if (_snapshots.isNotEmpty) AnalysisButton(_observations),
        NetButton(
          label: '导出 HAR',
          icon: Icons.download_outlined,
          primary: false,
          onPressed: _busy || trace == null || trace.hops.isEmpty
              ? null
              : _exportHar,
        ),
        NetButton(
          label: '复制报告',
          icon: Icons.copy,
          primary: false,
          onPressed: trace == null
              ? null
              : () => copyText(
                  context,
                  _rounds.length > 1
                      ? [
                          '多次追踪统计',
                          ..._log.summary(),
                          '',
                          roundsTsv(_rounds),
                          '',
                          '—— 第 ${(_rounds.where((r) => identical(r.trace, trace)).firstOrNull?.index ?? 0) + 1} 轮详情 ——',
                          traceReport(trace),
                        ].join('\n')
                      : traceReport(trace),
                ),
        ),
        NetButton(
          label: 'IP 库',
          icon: Icons.public,
          primary: false,
          busy: _dbDownloading,
          onPressed: _dbDownloading ? null : _manageDb,
        ),
        NetButton(
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || trace == null
              ? null
              : () => setState(() {
                  _trace = null;
                  _layer = null;
                  _labelFilter = null;
                  _log.clear();
                  _recent.clear();
                  _snapshots.clear();
                  _viewing = null;
                  _target = null;
                  _focus = null;
                  _event = null;
                  _error = null;
                }),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error != null) NetBanner(_error!),
          if (trace?.proxy != null)
            NetBanner(
              '检测到${trace!.proxy}。本工具直接连接目标，结果反映的是不经过代理的链路；浏览器和 App 可能走代理。',
              state: NetState.warn,
            ),
          if (_dbDownloading)
            NetBanner(
              '正在下载离线 IP 库${_dbProgress == null ? '' : ' ${(_dbProgress! * 100).toStringAsFixed(0)}%'}',
              state: NetState.running,
            ),
          Expanded(
            child: trace == null
                ? SelectionArea(
                    child: NetPanel(
                      child: Center(
                        child: Text(
                          '输入地址后点击「开始追踪」。可导入 cURL 追踪带请求头和正文的接口。',
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  )
                : NetSplit(
                    axis: Axis.horizontal,
                    initialExtent: 260,
                    minFirst: 180,
                    minSecond: 420,
                    first: _hopList(trace),
                    second: _tabs(trace, hop),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _hopList(RequestTrace trace) {
    final scheme = Theme.of(context).colorScheme;
    Widget item({
      required ChainHop hop,
      required bool selected,
      required VoidCallback onTap,
      required Widget child,
      EdgeInsets padding = const EdgeInsets.all(8),
    }) => SelectionArea(
      key: ObjectKey(hop),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Material(
          color: selected
              ? scheme.primary.withValues(alpha: 0.12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: onTap,
            child: Padding(padding: padding, child: child),
          ),
        ),
      ),
    );
    final small = TextStyle(fontSize: 11, color: scheme.onSurfaceVariant);
    return NetPanel(
      padding: 6,
      child: ListView(
        children: [
          for (final h in trace.hops) ...[
            item(
              hop: h,
              selected: _focus == null && h.index == _hop,
              onTap: () => _select(h, allEvents: true),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '#${h.index + 1} ${h.request.method}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (trace.compareTargets[h.index] case final list?) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '${list.length} 个 IP',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      ],
                      Expanded(
                        child: Text(
                          _hopStatus(h),
                          textAlign: TextAlign.right,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: netStateColor(context, _hopState(h)),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    h.uri.toString(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      h.remote,
                      if (h.totalMs != null) fmtMs(h.totalMs),
                      if (h.cdn?.vendor != null) h.cdn!.vendor!,
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
                  if (h.redirect != null)
                    Text(
                      '↳ ${h.redirect}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: scheme.primary),
                    ),
                ],
              ),
            ),
            for (final v in trace.variants[h.index] ?? const <ChainHop>[])
              item(
                hop: v,
                selected: identical(_focus, v),
                padding: const EdgeInsets.fromLTRB(16, 5, 8, 5),
                onTap: () => _select(v),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      v.pinned!,
                      style: TextStyle(
                        fontSize: 12,
                        color: identical(_focus, v) ? scheme.primary : null,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        Text(v.isIpv6 ? 'IPv6' : 'IPv4', style: small),
                        if (v.pinned == h.remoteAddress)
                          Text('同主链路 IP', style: small),
                        Text(
                          _hopStatus(v),
                          style: small.copyWith(
                            color: netStateColor(context, _hopState(v)),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (v.totalMs != null)
                          Text(fmtMs(v.totalMs), style: small),
                      ],
                    ),
                  ],
                ),
              ),
          ],
          if (trace.stopped != null || trace.compareNote != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: SelectableText(
                [?trace.stopped, ?trace.compareNote].join('\n'),
                style: TextStyle(
                  fontSize: 11.5,
                  color: netStateColor(context, NetState.warn),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _hopStatus(ChainHop h) {
    if (h.wasStopped) return '已停止';
    if (h.error == '超时') return '超时';
    if (h.error != null) return '失败';
    if (h.totalMs == null) return h.stage;
    return h.status?.toString() ?? h.stage;
  }

  NetState _hopState(ChainHop h) {
    if (h.wasStopped) return NetState.warn;
    if (h.error == '超时') return NetState.timeout;
    if (h.error != null) return NetState.error;
    final code = h.status;
    if (code == null || h.totalMs == null) return NetState.running;
    if (code >= 400) return NetState.error;
    if (code >= 300) return NetState.warn;
    return NetState.ok;
  }

  Widget _tabs(RequestTrace trace, ChainHop? hop) {
    final scheme = Theme.of(context).colorScheme;
    final pages = <Widget>[
      hop == null ? const SizedBox() : _overview(trace, hop),
      hop == null ? const SizedBox() : _ipCompare(trace, hop),
      _roundsView(trace),
      _waterfall(trace),
      _events(trace),
      NetTextBlock(hop == null ? '' : _exchangeText(hop)),
      NetTextBlock(hop == null ? '' : _dnsText(trace, hop)),
      NetTextBlock(
        hop == null ? '' : _tlsText(hop),
        placeholder: '该请求未使用 HTTPS',
      ),
      _routesView(trace),
    ];
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TabBar(
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: [
            const Tab(text: '概览'),
            const Tab(text: 'IP 对比'),
            Tab(text: _rounds.length > 1 ? '多次追踪 ${_log.count}' : '多次追踪'),
            const Tab(text: '瀑布图'),
            const Tab(text: '事件'),
            const Tab(text: '请求与响应'),
            const Tab(text: 'DNS 与连接'),
            const Tab(text: 'TLS 与证书'),
            const Tab(text: '节点路径'),
          ],
        ),
        if (hop != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
            child: Row(
              children: [
                Expanded(
                  child: SelectionArea(
                    key: ObjectKey(hop),
                    child: Tooltip(
                      message:
                          '${hop.label} · ${hop.request.method} ${hop.uri}',
                      child: Text(
                        '${_roundLabel(trace)}${hop.label} · ${hop.pinned == null ? '主链路' : '单 IP 直连'} · ${hop.request.method} ${hop.uri}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: hop.pinned == null
                              ? scheme.onSurfaceVariant
                              : scheme.primary,
                        ),
                      ),
                    ),
                  ),
                ),
                if (hop.pinned != null)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () =>
                        _select(trace.hops[hop.index], allEvents: true),
                    icon: const Icon(Icons.undo, size: 15),
                    label: const Text('返回主链路'),
                  ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        Expanded(
          // 追踪中会增删地址、事件和路径。各内容块在滚动视口内管理选区，
          // 避免整页选区向更新后的滚动容器重放旧边界。
          child: TabBarView(
            physics: const NeverScrollableScrollPhysics(),
            children: pages,
          ),
        ),
      ],
    );
    // 页签控制器放在布局分支之外，矮窗口改成滚动时不会把已选页签重置回概览。
    return DefaultTabController(
      length: pages.length,
      child: LayoutBuilder(
        builder: (context, box) {
          if (!box.maxHeight.isFinite || box.maxHeight >= 280) return body;
          return SingleChildScrollView(
            child: SizedBox(height: 280, child: body),
          );
        },
      ),
    );
  }

  String _roundLabel(RequestTrace trace) {
    if (_rounds.length < 2) return '';
    final round = _rounds.where((r) => identical(r.trace, trace)).firstOrNull;
    return round == null ? '' : '第 ${round.index + 1} 轮 · ';
  }

  Widget _roundsView(RequestTrace current) {
    final rounds = _rounds.reversed.toList();
    final selected = rounds.indexWhere((r) => identical(r.trace, current));
    return NetSplit(
      initial: 0.42,
      minFirst: 120,
      minSecond: 120,
      first: LayoutBuilder(
        builder: (context, box) {
          final summary = NetPanel(
            child: SelectableText(
              _log.summary().join('\n'),
              style: const TextStyle(fontSize: 12, height: 1.6),
            ),
          );
          final chart = TraceTrendChart(
            rounds: _rounds,
            focus: _focus,
            onExpand: (metric) => showTrends(
              context,
              '请求链路追踪 · 最近 200 轮',
              _samples(),
              initialMetric: metric,
              initialScope: _focus == null ? '主链路' : _ipScope(_focus!),
            ),
          );
          return SingleChildScrollView(
            child: box.maxWidth >= 900
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: summary),
                      const SizedBox(width: 8),
                      Expanded(child: chart),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [chart, const SizedBox(height: 8), summary],
                  ),
          );
        },
      ),
      second: NetTable(
        selectionScope: _log,
        columns: const [
          '轮次',
          '开始时间',
          '状态',
          '地址',
          'DNS',
          '连接',
          'TLS',
          '等待首字节',
          '接收',
          '合计',
          '说明',
        ],
        flex: const [2, 3, 2, 5, 2, 2, 2, 3, 2, 3, 5],
        rows: [
          for (final r in rounds)
            [
              '${r.index + 1}',
              r.startedAt.toLocal().toIso8601String().substring(11, 19),
              r.statusText,
              r.address ?? '',
              for (final p in const ['DNS', '连接', 'TLS', '等待首字节', '接收'])
                r.phases[p] == null ? '' : fmtMs(r.phases[p]),
              fmtMs(r.totalMs),
              [
                if (r.requests > 1) '${r.requests} 个请求',
                ?r.pop,
                ?r.error,
                ?r.stopped,
                if (r.trace == null) '仅保留摘要',
              ].join(' · '),
            ],
        ],
        cellColor: (row, column) {
          final r = rounds[row];
          if (column == 2) {
            return !r.done
                ? netStateColor(context, NetState.running)
                : netStateColor(
                    context,
                    r.ok
                        ? NetState.ok
                        : (r.error != null ? NetState.error : NetState.warn),
                  );
          }
          if (column >= 4 && column <= 8) {
            const names = ['DNS', '连接', 'TLS', '等待首字节', '接收'];
            final name = names[column - 4];
            return _phaseKinds[name]!.color(context, r.phases[name]);
          }
          if (column == 9) return TimingKind.total.color(context, r.totalMs);
          if (column == 10 && r.error != null) {
            return netStateColor(context, NetState.error);
          }
          return null;
        },
        selected: selected < 0 ? null : selected,
        onRowTap: (i) => _view(rounds[i]),
        empty: '暂无轮次',
      ),
    );
  }

  Color? _tone(String? tone) => switch (tone) {
    'ok' => netStateColor(context, NetState.ok),
    'warn' => netStateColor(context, NetState.warn),
    'error' => netStateColor(context, NetState.error),
    _ => null,
  };

  Widget _overview(RequestTrace trace, ChainHop h) {
    final scheme = Theme.of(context).colorScheme;
    final details = hopDetails(h, trace);
    final groups = <String, List<TraceDetail>>{};
    for (final d in details) {
      groups.putIfAbsent(d.group, () => []).add(d);
    }
    final diagnosis = groups.remove('访问诊断');
    final rtt = h.connects.where((c) => c.error == null).lastOrNull?.ms;
    final geo = trace.serverGeo[h.remoteAddress];
    Widget panel(String title, List<TraceDetail> rows) => NetPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          for (final d in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 118,
                    child: Text(
                      d.label,
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      d.value,
                      style: TextStyle(
                        fontSize: 12,
                        color: _tone(d.tone),
                        fontWeight: d.tone == null
                            ? FontWeight.w400
                            : FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    return SingleChildScrollView(
      child: _TraceSection(
        key: ObjectKey(h),
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              NetStat(
                '状态',
                _hopStatus(h),
                color: netStateColor(context, _hopState(h)),
              ),
              NetStat('服务器', h.remoteAddress ?? h.pinned ?? '—'),
              if (geo != null && geo.located)
                NetStat('归属地', [geo.place, geo.isp].join(' ').trim()),
              NetStat('网络往返', fmtMs(rtt)),
              NetStat('首字节', fmtMs(h.firstByteMs)),
              NetStat('合计', fmtMs(h.totalMs)),
              NetStat('线上字节', _size(h.wireBytes)),
            ],
          ),
          if (diagnosis != null) ...[
            const SizedBox(height: 10),
            panel('访问诊断', diagnosis),
          ],
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, box) {
              final width = box.maxWidth >= 860
                  ? (box.maxWidth - 10) / 2
                  : box.maxWidth;
              return Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final MapEntry(key: title, value: rows)
                      in groups.entries)
                    SizedBox(width: width, child: panel(title, rows)),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _ipCompare(RequestTrace trace, ChainHop current) {
    final scheme = Theme.of(context).colorScheme;
    final main = trace.hops[current.index];
    final list = trace.variants[current.index] ?? const <ChainHop>[];
    final targets = trace.compareTargets[current.index] ?? const <String>[];
    if (targets.isEmpty) {
      final count = {
        ...main.dns.systemAddresses,
        for (final r in main.dns.records)
          if (r.typeLabel == 'A' || r.typeLabel == 'AAAA') r.data,
      }.length;
      return NetPanel(
        child: Center(
          child: SelectableText(
            trace.compareNote ??
                (!_compare
                    ? '未开启「多 IP 对比」'
                    : identical(trace, _tracer?.trace) && trace.totalMs == null
                    ? '跳转链完成后开始逐个地址请求…'
                    : count == 1
                    ? '${main.uri.host} 只解析到 1 个地址，无需对比'
                    : '该请求没有可对比的地址'),
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }
    double? best(double? Function(ChainHop) pick) {
      final values = [
        for (final v in list)
          if (v.comparable) ?pick(v),
      ];
      return values.isEmpty ? null : values.reduce(min);
    }

    final columns = <(String, double? Function(ChainHop))>[
      (
        'TCP 往返',
        (v) => v.connects.where((c) => c.error == null).lastOrNull?.ms,
      ),
      ('TLS', (v) => v.tls?.handshakeMs),
      ('首字节', (v) => v.firstByteMs),
      ('完成', (v) => v.totalMs),
    ];
    final canRank = list.where((v) => v.comparable).length > 1;
    final bests = [for (final (_, pick) in columns) best(pick)];
    final span = max(
      1.0,
      list.fold<double>(0, (m, v) => max(m, v.totalMs ?? 0)),
    );
    final good = netStateColor(context, NetState.ok);
    final bad = netStateColor(context, NetState.error);
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NetPanel(
            child: SelectableText(
              '${main.uri.host}:${main.port} · 对比 ${targets.length} 个 IP · 主链路 ${main.remoteAddress ?? '未连接'}\n'
              '${compareSummary(main, list, trace)}',
              style: const TextStyle(fontSize: 12.5, height: 1.6),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: NetButton(
              label: '多 IP 趋势',
              primary: false,
              icon: Icons.multiline_chart,
              onPressed: () {
                final scope = _ipScope(main);
                final points = _samples()
                    .where((p) => p.scope == scope)
                    .toList();
                if (points.isEmpty) {
                  AppToast.show(context, '最近 200 轮中暂无该请求的 IP 采样，请等待本轮完成');
                  return;
                }
                showTrends(
                  context,
                  '多 IP 对比 · 最近 200 轮',
                  points,
                  initialMetric: '实际用时',
                );
              },
            ),
          ),
          SelectableText(
            '按 IP 直连，保留域名与 SNI，不跟随跳转。点击地址切换，点击「详情」查看单次请求。',
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          for (final (i, ip) in targets.indexed) ...[
            SelectionArea(
              key: ValueKey((main, ip)),
              child: _addressRow(
                trace,
                main,
                ip,
                list.elementAtOrNull(i),
                span,
              ),
            ),
            const SizedBox(height: 6),
          ],
          if (list.isNotEmpty) ...[
            const SizedBox(height: 6),
            SelectableText(
              '阶段对比 · ★ 为主链路 IP。绿色为该列最快，红色为超过最快值两倍且相差 30 ms 以上。',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            LayoutBuilder(
              builder: (context, box) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: max(
                    box.maxWidth,
                    list.any((v) => v.isIpv6) ? 1380.0 : 1100.0,
                  ),
                  height: 32.0 * list.length + 42,
                  child: NetTable(
                    selectionScope: main,
                    columns: const [
                      '地址',
                      '版本',
                      '归属地 / 运营商',
                      '状态',
                      'TCP 往返',
                      'TLS',
                      '首字节',
                      '完成',
                      'CDN 节点',
                      '正文摘要',
                    ],
                    flex: [
                      list.any((v) => v.isIpv6) ? 10 : 4,
                      2,
                      5,
                      3,
                      3,
                      3,
                      3,
                      3,
                      3,
                      3,
                    ],
                    rows: [
                      for (final v in list)
                        [
                          '${v.pinned}${v.pinned == main.remoteAddress ? ' ★' : ''}',
                          v.isIpv6 ? 'IPv6' : 'IPv4',
                          switch (trace.serverGeo[v.pinned]) {
                            final g? when g.located =>
                              '${g.place} ${g.isp}'.trim(),
                            final g? when g.scope != IpScope.public =>
                              g.scope.label,
                            _ => '—',
                          },
                          _hopStatus(v),
                          for (final (_, pick) in columns) fmtMs(pick(v)),
                          v.cdn?.layers.firstOrNull?.pop ??
                              v.cdn?.vendor ??
                              '—',
                          v.digest ?? (v.capped ? '已截断' : '—'),
                        ],
                    ],
                    selected: _focus == null ? null : list.indexOf(_focus!),
                    onRowTap: (i) => _select(list[i]),
                    cellColor: (row, column) {
                      final v = list[row];
                      if (column == 3) {
                        return netStateColor(context, _hopState(v));
                      }
                      if (canRank &&
                          v.comparable &&
                          column >= 4 &&
                          column <= 7) {
                        final value = columns[column - 4].$2(v);
                        final b = bests[column - 4];
                        if (value != null && b != null) {
                          if (value <= b + 0.05) return good;
                          if (value > b * 2 && value - b > 30) return bad;
                        }
                      }
                      return null;
                    },
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _addressRow(
    RequestTrace trace,
    ChainHop main,
    String ip,
    ChainHop? hop,
    double span,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = hop != null && identical(_focus, hop);
    final small = TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant);
    final route = hop == null ? null : trace.routesFor(hop).firstOrNull;
    final status = hop == null
        ? trace.compareStopped
              ? '未执行'
              : '等待中'
        : hop.hasResponse
        ? 'HTTP ${hop.status}'
        : _hopStatus(hop);
    final tone = hop == null ? NetState.idle : _hopState(hop);
    final radius = BorderRadius.circular(8);
    return Material(
      color: selected ? scheme.primary.withValues(alpha: 0.09) : scheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(
          color: selected
              ? scheme.primary
              : scheme.outline.withValues(alpha: 0.55),
        ),
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: hop == null ? null : () => _select(hop),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          ip,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: selected ? scheme.primary : null,
                          ),
                        ),
                        Text(ip.contains(':') ? 'IPv6' : 'IPv4', style: small),
                        if (main.remoteAddress == ip)
                          Text('★ 主链路 IP', style: small),
                        Text(
                          status,
                          style: small.copyWith(
                            color: netStateColor(context, tone),
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (hop?.totalMs != null)
                          Text(
                            fmtMs(hop!.totalMs),
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (hop != null)
                    Builder(
                      builder: (context) => TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () {
                          _select(hop);
                          DefaultTabController.of(context).animateTo(0);
                        },
                        child: const Text('详情'),
                      ),
                    ),
                ],
              ),
              if (hop != null) ...[
                CustomPaint(
                  size: const Size.fromHeight(14),
                  painter: _WaterfallPainter([
                    for (final (label, start, end) in _phases(hop))
                      (_phaseColors[label]!, start / span, end / span),
                  ], grid: scheme.outline.withValues(alpha: 0.35)),
                ),
                Wrap(
                  spacing: 12,
                  children: [
                    for (final (label, start, end) in _phases(hop))
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.circle,
                            size: 8,
                            color: _phaseColors[label],
                          ),
                          const SizedBox(width: 4),
                          Text('$label ${fmtMs(end - start)}', style: small),
                        ],
                      ),
                  ],
                ),
                if (hop.error != null && !hop.wasStopped)
                  Text(
                    '${hop.stage}失败 · ${hop.error}',
                    style: small.copyWith(
                      color: netStateColor(context, NetState.error),
                    ),
                  ),
                if (hop.redirect != null)
                  Text('跳转至 ${hop.redirect}', style: small),
                if (route != null)
                  Text(
                    '${route.protocol} · ${route.observationFor(hop)}',
                    style: small,
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static const _phaseColors = {
    'DNS': Color(0xFF14B8A6),
    '连接': Color(0xFFF59E0B),
    'TLS': Color(0xFFA855F7),
    '发送': Color(0xFF94A3B8),
    '等待首字节': Color(0xFF22C55E),
    '接收': Color(0xFF3B82F6),
    '中断': Color(0xFFEF4444),
  };

  static List<(String, double, double)> _phases(ChainHop h) {
    final out = h.measuredPhases;
    final prev = out.lastOrNull?.$3 ?? 0.0;
    final total = h.totalMs;
    if (total != null && total - prev > 0.05) out.add(('中断', prev, total));
    return out;
  }

  Widget _waterfall(RequestTrace trace) {
    final scheme = Theme.of(context).colorScheme;
    final focused = _focus;
    final hops = focused == null ? trace.hops : [focused];
    double start(ChainHop h) => focused == null ? h.startMs : 0;
    final span = max(
      1.0,
      hops.fold<double>(0, (m, h) => max(m, start(h) + (h.totalMs ?? 0))),
    );
    final stageRows = [
      for (final h in hops)
        () {
          final d = {for (final (l, s, e) in _phases(h)) l: e - s};
          String v(String k) => d[k] == null ? '—' : fmtMs(d[k]);
          return [
            '#${h.index + 1} ${_hopStatus(h)}',
            h.pinned == null ? v('DNS') : '跳过',
            v('连接'),
            h.secure ? v('TLS') : '—',
            v('发送'),
            v('等待首字节'),
            v('接收'),
            fmtMs(h.totalMs),
          ];
        }(),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final available = box.maxHeight.isFinite ? box.maxHeight : 320.0;
        final tableHeight = available < 120
            ? max(34.0, available * 0.5)
            : min(available - 48, max(120.0, available * 0.42));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: SingleChildScrollView(
                child: _TraceSection(
                  key: ValueKey((trace, focused)),
                  children: [
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      children: [
                        for (final MapEntry(key: label, value: color)
                            in _phaseColors.entries)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(width: 10, height: 10, color: color),
                              const SizedBox(width: 4),
                              Text(
                                label,
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ],
                          ),
                        Text(
                          '时间轴 0 – ${fmtMs(span)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    NetPanel(
                      padding: 8,
                      child: Column(
                        children: [
                          for (final h in hops)
                            InkWell(
                              onTap: () =>
                                  _select(h, allEvents: focused == null),
                              child: SizedBox(
                                height: 26,
                                child: Row(
                                  children: [
                                    SizedBox(
                                      width: 190,
                                      child: Text(
                                        h.pinned ??
                                            '#${h.index + 1} ${_hopStatus(h)} ${h.uri.host}${h.uri.path.length > 1 ? h.uri.path : ''}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: h.index == _hop
                                              ? FontWeight.w700
                                              : FontWeight.w400,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Tooltip(
                                        message: [
                                          for (final (l, s, e) in _phases(h))
                                            '$l ${fmtMs(e - s)}',
                                        ].join('\n'),
                                        child: CustomPaint(
                                          size: const Size.fromHeight(26),
                                          painter: _WaterfallPainter(
                                            [
                                              for (final (l, s, e) in _phases(
                                                h,
                                              ))
                                                (
                                                  _phaseColors[l]!,
                                                  (start(h) + s) / span,
                                                  (start(h) + e) / span,
                                                ),
                                            ],
                                            grid: scheme.outline.withValues(
                                              alpha: 0.35,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    SizedBox(
                                      width: 72,
                                      child: Text(
                                        fmtMs(h.totalMs),
                                        textAlign: TextAlign.right,
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          fontFeatures: [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: tableHeight,
              child: NetTable(
                selectionScope: (trace, focused),
                columns: const [
                  '请求',
                  'DNS',
                  '连接',
                  'TLS',
                  '发送',
                  '等待首字节',
                  '接收',
                  '合计',
                ],
                rows: stageRows,
                flex: const [2, 1, 1, 1, 1, 1, 1, 1],
                selected: focused == null ? _hop : 0,
                onRowTap: (i) => _select(hops[i], allEvents: focused == null),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _events(RequestTrace trace) {
    final scheme = Theme.of(context).colorScheme;
    final events = [
      for (final (i, e) in trace.events.indexed)
        if ((_layer == null || e.layer == _layer) &&
            (_labelFilter == null || e.label == _labelFilter))
          (i, e),
    ];
    final requests = {for (final h in trace.allHops) h.label: h};
    final offset = _focus?.startMs ?? 0;
    final selectedRow = events.indexWhere((x) => x.$1 == _event);
    final selected = selectedRow < 0 ? null : events[selectedRow].$2;
    var sent = 0, received = 0;
    for (final (_, e) in events) {
      if (e.direction == '→') sent += e.bytes;
      if (e.direction == '←' && e.layer == TraceLayer.http) received += e.bytes;
    }
    Color layerColor(TraceLayer layer) => switch (layer) {
      TraceLayer.dns => const Color(0xFF0D9488),
      TraceLayer.tcp => const Color(0xFFB45309),
      TraceLayer.tls => const Color(0xFF9333EA),
      TraceLayer.http => scheme.primary,
      TraceLayer.info => scheme.onSurfaceVariant,
      TraceLayer.error => netStateColor(context, NetState.error),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            NetDropdown<TraceLayer?>(
              label: '协议',
              value: _layer,
              width: 120,
              items: {
                null: '全部',
                for (final l in TraceLayer.values) l: l.label,
              },
              onChanged: (v) => setState(() {
                _layer = v;
                _event = null;
              }),
            ),
            NetDropdown<String?>(
              key: ValueKey((trace, requests.length, _labelFilter)),
              label: '请求',
              value: _labelFilter,
              width: 220,
              items: {null: '全部请求', for (final l in requests.keys) l: l},
              onChanged: (v) {
                if (v == null && trace.hops.isNotEmpty) {
                  _select(trace.hops[_hop], allEvents: true);
                } else if (requests[v] case final hop?) {
                  _select(hop);
                }
              },
            ),
            SelectionArea(
              child: Text(
                '${events.length} 条 · 发送 ${_size(sent)} · 接收 ${_size(received)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: NetSplit(
            initial: 0.58,
            minFirst: 100,
            minSecond: 80,
            first: NetTable(
              selectionScope: (trace, _labelFilter, _layer),
              columns: [
                offset == 0 ? '时间' : '相对时间',
                '请求',
                '协议',
                '方向',
                '摘要',
                '字节',
              ],
              flex: const [2, 3, 1, 1, 12, 2],
              rows: [
                for (final (_, e) in events)
                  [
                    fmtMs(e.ms - offset),
                    e.label,
                    e.layer.label,
                    e.direction,
                    e.summary,
                    e.bytes == 0 ? '' : '${e.bytes}',
                  ],
              ],
              cellColor: (row, column) =>
                  column == 2 ||
                      column == 4 && events[row].$2.layer == TraceLayer.error
                  ? layerColor(events[row].$2.layer)
                  : null,
              selected: selectedRow < 0 ? null : selectedRow,
              onRowTap: (i) {
                final (index, e) = events[i];
                final hop = requests[e.label];
                if (hop != null) {
                  _select(
                    hop,
                    event: index,
                    allEvents: _labelFilter == null && hop.pinned == null,
                  );
                }
              },
              empty: '暂无事件',
            ),
            second: NetTextBlock(
              selected == null ? '' : _eventText(selected),
              placeholder: '点击事件查看详情；收发数据以十六进制和文本显示',
            ),
          ),
        ),
      ],
    );
  }

  String _eventText(TraceEvent e) {
    final b = StringBuffer()
      ..writeln(
        '${fmtMs(e.ms - (_focus?.startMs ?? 0))}  请求 ${e.label}  ${e.layer.label}  ${e.direction}',
      )
      ..writeln(e.summary);
    if (e.data case final data?) {
      b
        ..writeln()
        ..writeln(
          '${data.length} 字节${data.length > _dumpLimit ? '，仅显示前 $_dumpLimit 字节' : ''}',
        )
        ..writeln()
        ..write(hexDump(data, limit: _dumpLimit));
    }
    return b.toString();
  }

  static const _dumpLimit = 4096;
  static const _textLimit = 64 * 1024;

  String _exchangeText(ChainHop h) {
    final b = StringBuffer()
      ..writeln(
        '── 请求 #${h.index + 1} · ${h.requestHead.length + h.requestBody.length} B ──',
      );
    if (h.requestHead.isEmpty) {
      b.writeln('（尚未发送）');
    } else {
      b.write(
        utf8
            .decode(h.requestHead, allowMalformed: true)
            .replaceAll('\r\n', '\n'),
      );
      if (h.requestBody.isNotEmpty) b.writeln(_preview(h.requestBody, true));
    }
    b
      ..writeln()
      ..writeln('── 响应 · 线上 ${h.wireBytes} B（响应头 ${h.headerBytes} B）──');
    for (final line in h.interim) {
      b.writeln('$line（中间响应）');
    }
    if (h.statusLine == null) {
      b.writeln(h.error ?? '（未收到响应头）');
      return b.toString();
    }
    b.writeln(h.statusLine);
    for (final (k, v) in h.headers) {
      b.writeln('$k: $v');
    }
    final decoded = h.decodedBody;
    final type = h.header('content-type') ?? '';
    b
      ..writeln()
      ..writeln(
        '正文 ${h.body.length} B${decoded.note == null ? '' : ' · ${decoded.note}'}'
        '${decoded.bytes.length != h.body.length ? ' · 解码后 ${decoded.bytes.length} B' : ''}'
        '${h.capped ? ' · 已达读取上限' : ''}',
      );
    if (decoded.bytes.isNotEmpty) {
      b.writeln(
        _preview(
          decoded.bytes,
          RegExp(
            r'text|json|xml|javascript|html|x-www-form',
            caseSensitive: false,
          ).hasMatch(type),
        ),
      );
    }
    return b.toString();
  }

  String _preview(Uint8List bytes, bool textual) {
    if (textual) {
      final cut = bytes.length > _textLimit;
      return utf8.decode(
            cut ? bytes.sublist(0, _textLimit) : bytes,
            allowMalformed: true,
          ) +
          (cut ? '\n…（仅显示前 ${_textLimit ~/ 1024} KiB）' : '');
    }
    return hexDump(bytes, limit: _dumpLimit);
  }

  String _dnsText(RequestTrace trace, ChainHop h) {
    final b = StringBuffer();
    final dns = (h.pinned == null ? h : trace.hops[h.index]).dns;
    b.writeln('目标 ${h.uri.host}:${h.port}');
    if (h.pinned != null) {
      b.writeln('本请求直连 ${h.pinned}，以下 DNS 结果来自跳转链中的同一请求');
    }
    final v4 = dns.records.where((r) => r.typeLabel == 'A').length;
    final v6 = dns.records.where((r) => r.typeLabel == 'AAAA').length;
    if (v4 + v6 > 0) b.writeln('直接查询得到 IPv4 $v4 个、IPv6 $v6 个');
    if (dns.systemAddresses.isEmpty && h.dnsMs != null && h.pinned == null) {
      b.writeln('目标是 IP 地址，未做 DNS 解析');
    } else {
      b
        ..writeln()
        ..writeln('系统解析（与 App 使用的结果一致）· ${fmtMs(dns.systemMs)}')
        ..writeln(
          '  ${dns.systemAddresses.isEmpty ? '—' : dns.systemAddresses.join('\n  ')}',
        )
        ..writeln()
        ..writeln(
          '直接查询 DNS ${dns.server ?? ''}${dns.queryMs == null ? '' : ' · ${fmtMs(dns.queryMs)}'}',
        );
      for (final result in dns.results) {
        b.writeln('  $result');
      }
      if (dns.queryError != null) b.writeln('  ${dns.queryError}');
      if (dns.cnames.isNotEmpty) {
        b.writeln('  CNAME 链：${[h.uri.host, ...dns.cnames].join(' → ')}');
      }
      for (final r in dns.records) {
        b.writeln('  ${r.typeLabel.padRight(6)} ${r.data}  TTL ${r.ttl}s');
      }
    }
    b
      ..writeln()
      ..writeln('TCP 连接');
    if (h.connects.isEmpty) b.writeln('  —');
    for (final c in h.connects) {
      b.writeln(
        '  ${c.address}:${h.port}  ${c.error == null ? '成功' : '失败：${c.error}'}  ${fmtMs(c.ms)}',
      );
    }
    if (h.local != null) b.writeln('  ${h.local}');
    if (h.cdn case final cdn?) {
      b
        ..writeln()
        ..writeln('CDN / 代理识别（根据响应头和 CNAME 推断）')
        ..writeln('  ${cdn.summary}');
      for (final e in cdn.evidence) {
        b.writeln('  · $e');
      }
    }
    return b.toString();
  }

  String _tlsText(ChainHop h) {
    final tls = h.tls;
    if (tls == null) return '';
    final b = StringBuffer()
      ..writeln('SNI：${tls.sni ?? '未发送（目标是 IP 地址）'}')
      ..writeln('握手耗时：${fmtMs(tls.handshakeMs)}')
      ..writeln('本次请求 ALPN：${tls.alpn ?? '未协商'}（为逐字节记录，固定使用 HTTP/1.1）');
    if (tls.hello case final hello?) {
      b.writeln(
        hello.alert != null
            ? 'TLS 参数探测：${hello.alert}'
            : '协议版本：${hello.version}\n密码套件：${hello.cipher}'
                  '${hello.retry ? '\n服务器发送了 HelloRetryRequest（要求换用其他密钥交换组）' : ''}',
      );
    } else if (tls.probeError != null) {
      b.writeln('TLS 参数探测失败：${tls.probeError}');
    }
    if (tls.serverAlpn != null || tls.hello != null) {
      b.writeln(
        'HTTP/2：${tls.serverAlpn == 'h2' ? '支持（浏览器通常会使用 h2）' : '服务器未选择 h2'}',
      );
    }
    b
      ..writeln()
      ..writeln(tls.certificateError ?? '证书已通过系统校验');
    if (tls.certificate case final cert?) {
      final days = cert.endValidity.difference(DateTime.now()).inDays;
      b
        ..writeln('主题：${cert.subject}')
        ..writeln('签发者：${cert.issuer}')
        ..writeln(
          '有效期：${cert.startValidity.toLocal()} 至 ${cert.endValidity.toLocal()}（剩余 $days 天）',
        )
        ..writeln(
          'SHA-1 指纹：${cert.sha1.map((x) => x.toRadixString(16).padLeft(2, '0')).join(':').toUpperCase()}',
        );
    }
    return b.toString();
  }

  Widget _routesView(RequestTrace trace) {
    final scheme = Theme.of(context).colorScheme;
    final focus = _focus;
    final routes =
        (focus == null ? trace.routes.values : trace.routesFor(focus)).toList();
    if (routes.isEmpty) {
      final later =
          _rounds.length > 1 &&
          _rounds.first.trace != null &&
          !identical(_rounds.first.trace, trace) &&
          _rounds.first.index == 0;
      final connected = (focus == null ? trace.allHops : [focus])
          .where((h) => h.remoteAddress != null)
          .toList();
      final last = focus ?? trace.last;
      final message =
          last?.stage == 'DNS 解析' && last?.error != null && !last!.wasStopped
          ? '${last.uri.host} 系统解析失败，没有目标 IP。请查看「概览」中的访问诊断。'
          : later && _routesOn
          ? '本轮无节点记录，可在「多次追踪」查看首轮或复测轮次'
          : identical(trace, _tracer?.trace) && _routesOn
          ? '请求完成后开始节点追踪…'
          : !_routesOn
          ? '未开启「节点追踪」'
          : connected.isNotEmpty
          ? '本次未记录逐跳路径，以下是实际连接的服务器。'
          : focus != null
          ? '${focus.pinned} 暂无节点路径'
          : '没有可追踪的服务器地址';
      return NetPanel(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                message,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              for (final h in connected) _endpointBanner(h),
            ],
          ),
        ),
      );
    }
    final missingDb = Ip2RegionStore.status.health != Ip2RegionHealth.verified;
    // 内含可滚动的节点表，外层不能用懒加载列表：含选区的表滚出视口后
    // 会被保活但不绘制，再次点击时 Flutter 的选区自动滚动会触发断言。
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (missingDb && !_online)
            const NetBanner(
              '未安装离线 IP 库，节点位置显示为未知。点击上方「IP 库」下载，或开启「在线归属地」后重新追踪。',
              state: NetState.warn,
            ),
          NetPanel(
            child: SelectableText(
              _pathOverview(trace, routes),
              style: const TextStyle(fontSize: 12.5, height: 1.6),
            ),
          ),
          const SizedBox(height: 10),
          for (final route in routes) _routeTable(trace, route),
        ],
      ),
    );
  }

  Widget _endpointBanner(ChainHop h, [ServerRoute? route]) => NetBanner(
    route?.endpointRecord(h) ?? h.endpointRecord,
    state: h.comparable ? NetState.ok : NetState.warn,
  );

  Widget _routeTable(RequestTrace trace, ServerRoute route) {
    final scheme = Theme.of(context).colorScheme;
    final analysis = route.analysis;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TraceSection(
          key: ObjectKey(route),
          children: [
            Row(
              children: [
                Flexible(
                  flex: 4,
                  child: Text(
                    '→ ${route.address}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  flex: 3,
                  child: Text(
                    '${route.protocol} · ${_hostsOf(trace, route)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (route.running)
                  const SizedBox.square(
                    dimension: 12,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '路由探测 · ${route.observation}',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: netStateColor(
                  context,
                  route.running
                      ? NetState.running
                      : route.reached
                      ? NetState.ok
                      : NetState.warn,
                ),
              ),
            ),
            if (route.probeOptions != null)
              Text(
                '${route.probeOptions!.label} · 回复为收到计时的次数 / 实测次数，点行查看原始结果。* 表示未收到回复。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (route.error != null && route.hops.isNotEmpty)
              NetBanner(route.error!, state: NetState.warn),
            if (analysis.summary.isNotEmpty)
              Text(analysis.summary, style: const TextStyle(fontSize: 12)),
          ],
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 32.0 * min(route.hops.length, 14) + 40,
          child: NetTable(
            selectionScope: route,
            columns: const ['跳', '地址', '最短', '位置', '运营商', '标记', '回复'],
            flex: const [2, 5, 3, 4, 3, 6, 2],
            onRowTap: (index) {
              final node = route.hops[index];
              showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text('第 ${node.hop} 跳 · ${node.address ?? "地址未知"}'),
                  content: SizedBox(
                    width: 450,
                    child: SingleChildScrollView(
                      child: SelectableText(
                        [
                          if (node.probe != null) node.probe!.detail,
                          if (route.nodeLabel(node).isNotEmpty)
                            route.nodeLabel(node),
                          if (node.silent)
                            '本跳未收到回复，无法确定地址与归属地。后续节点回复不能用于补全本跳地址。',
                          if ((node.probe?.addresses.length ?? 0) > 1)
                            '同一跳收到多个地址的回复，表格显示代表地址及本跳最短耗时。',
                        ].join('\n\n'),
                      ),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              );
            },
            rows: [
              for (final (i, n) in route.hops.indexed)
                [
                  '${n.hop}',
                  n.address ?? (n.silent ? '*' : '地址未知'),
                  fmtMs(n.minMs),
                  n.geo == null || n.address == null
                      ? ''
                      : n.geo!.scope != IpScope.public
                      ? n.geo!.scope.label
                      : n.geo!.located
                      ? n.geo!.place
                      : '未知',
                  n.geo?.isp ?? '',
                  [
                    route.nodeLabel(n),
                    if ((n.probe?.addresses.length ?? 0) > 1) '多地址',
                    analysis.tags[i],
                    if (analysis.suspicious[i]) '位置存疑',
                    if (analysis.jumpIndex == i) '延迟突增',
                  ].where((s) => s.isNotEmpty).join(' · '),
                  n.probe?.replies ?? '—',
                ],
            ],
            cellColor: (row, column) {
              final node = route.hops[row];
              if (node.notice != null) {
                return netStateColor(context, NetState.error);
              }
              if (column == 6 &&
                  (node.probe?.samples.contains(null) ?? false)) {
                return netStateColor(context, NetState.warn);
              }
              if (node.address == null ||
                  (!route.running &&
                      !route.reached &&
                      identical(node, route.lastReply))) {
                return netStateColor(context, NetState.warn);
              }
              if (route.isTarget(node.address)) {
                return netStateColor(context, NetState.ok);
              }
              if (column == 5 && analysis.jumpIndex == row) {
                return netStateColor(context, NetState.warn);
              }
              return null;
            },
            empty: route.running ? '追踪中…' : '无节点响应',
          ),
        ),
        for (final h in route.endpoints(trace, focus: _focus))
          _endpointBanner(h, route),
        const SizedBox(height: 14),
      ],
    );
  }

  Iterable<ChainHop> _routeRequests(RequestTrace trace, ServerRoute route) =>
      trace.allHops.where(
        (h) => (_focus == null || identical(_focus, h)) && route.matches(h),
      );

  String _hostsOf(RequestTrace trace, ServerRoute route) =>
      _routeRequests(trace, route).map((h) => h.uri.host).toSet().join('、');

  String _pathOverview(RequestTrace trace, List<ServerRoute> routes) {
    final lines = <String>['请求与节点路径'];
    for (final r in routes) {
      for (final h in _routeRequests(trace, r)) {
        final failure = h.connects
            .where((c) => c.address == r.address)
            .lastOrNull
            ?.error;
        final outcome = r.connectedTo(h)
            ? h.endpointStatus
            : failure != null
            ? 'TCP 连接失败 · $failure'
            : h.error ?? h.stage;
        final cdn = h.remoteAddress == r.address ? h.cdn : null;
        lines.add(
          '${h.label} ${h.uri.host}:${h.port} → ${r.address} · $outcome'
          '${cdn == null || cdn.isEmpty ? '' : ' · ${cdn.summary}（回源路径不可见）'}',
        );
      }
    }
    if (routes.any((r) => r.hops.any((n) => n.address == null) || !r.reached)) {
      lines.add('* 仅表示该跳没有回复路由探测。请求终点来自实际连接，不计入探测跳数。');
    }
    return lines.join('\n');
  }
}

const _phaseKinds = {
  '实际用时': TimingKind.total,
  'DNS': TimingKind.dns,
  '连接': TimingKind.rtt,
  'TLS': TimingKind.tls,
  '发送': TimingKind.write,
  '等待首字节': TimingKind.wait,
  '接收': TimingKind.body,
};

String _ipScope(ChainHop h) =>
    '第 ${h.index + 1} 跳 · ${h.request.method} ${h.uri}';

List<TrendPoint> traceSamples(TraceRound round) {
  final trace = round.trace!;
  final name = '${trace.request.method} ${trace.request.uri}';
  final points = [
    TrendPoint(
      round.startedAt,
      name,
      {
        '实际用时': TimingValue(TimingKind.total, round.totalMs),
        for (final e in round.phases.entries)
          e.key: TimingValue(_phaseKinds[e.key]!, e.value),
      },
      scope: '主链路',
      failed: !round.ok && round.error != '已停止',
      status: round.statusText,
    ),
  ];
  for (final group in trace.variants.values) {
    for (final h in group) {
      if (h.pinned == null) continue;
      points.add(
        TrendPoint(
          round.startedAt,
          h.pinned!,
          {
            '实际用时': TimingValue(TimingKind.total, h.totalMs),
            for (final (key, start, end) in h.measuredPhases)
              key: TimingValue(_phaseKinds[key]!, end - start),
          },
          scope: _ipScope(h),
          aligned: true,
          status: h.error ?? 'HTTP ${h.status}',
          failed: !h.wasStopped && !h.comparable,
        ),
      );
    }
  }
  return points;
}

/// 主链路读取轮次摘要。单 IP 使用最近保留的原始请求，缺失轮次留空。
class TraceTrendChart extends StatefulWidget {
  const TraceTrendChart({
    super.key,
    required this.rounds,
    this.focus,
    this.onExpand,
  });
  final ValueChanged<String>? onExpand;
  final List<TraceRound> rounds;
  final ChainHop? focus;

  @override
  State<TraceTrendChart> createState() => _TraceTrendChartState();
}

class _TraceTrendChartState extends State<TraceTrendChart> {
  String _metric = '实际用时';

  @override
  Widget build(BuildContext context) {
    final focus = widget.focus;
    final limit = focus == null ? 300 : _RequestTraceToolState._keepTraces;
    final recent = widget.rounds.reversed
        .where((r) => r.done)
        .take(limit)
        .toList()
        .reversed;
    final labels = <String>[];
    final samples = <Map<String, double>>[];
    for (final round in recent) {
      final values = <String, double>{};
      String status;
      if (focus == null) {
        status = round.statusText;
        if (round.totalMs != null) values['实际用时'] = round.totalMs!;
        values.addAll(round.phases);
      } else {
        final h = round.trace?.variants[focus.index]
            ?.where(
              (v) =>
                  v.pinned == focus.pinned &&
                  v.uri == focus.uri &&
                  v.request.method == focus.request.method,
            )
            .firstOrNull;
        status = h == null ? '无此 IP 的请求' : h.error ?? 'HTTP ${h.status}';
        if (h != null) {
          if (h.totalMs != null) values['实际用时'] = h.totalMs!;
          for (final (name, start, end) in h.measuredPhases) {
            values[name] = end - start;
          }
        }
      }
      labels.add('第 ${round.index + 1} 轮 · $status');
      samples.add(values);
    }
    final options = {
      for (final name in _phaseKinds.keys)
        if (samples.any((s) => s.containsKey(name)))
          name: switch (name) {
            '连接' => 'TCP 连接',
            '发送' => '请求写入',
            '接收' => '接收响应',
            _ => name,
          },
    };
    if (options.isEmpty) {
      return NetPanel(
        child: SelectableText(
          focus == null ? '等待首轮请求结果' : '最近 $limit 轮没有该 IP 的测量记录',
        ),
      );
    }
    final metric = options.containsKey(_metric) ? _metric : options.keys.first;
    final values = [for (final sample in samples) sample[metric]];
    final count = values.nonNulls.length;
    return NetPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              NetDropdown<String>(
                key: ValueKey(metric),
                label: '趋势指标',
                value: metric,
                width: 158,
                items: options,
                onChanged: (value) => setState(() => _metric = value),
              ),
              if (widget.onExpand != null)
                NetButton(
                  label: '缩放与导出',
                  icon: Icons.open_in_full,
                  primary: false,
                  onPressed: () => widget.onExpand!(metric),
                ),
              SelectionArea(
                child: Text(
                  '${focus?.pinned ?? '主链路'} · 有效 $count / ${values.length}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LatencyChart(
            key: ValueKey((metric, focus?.label)),
            kind: _phaseKinds[metric]!,
            samples: values,
            labels: labels,
            maxSamples: limit,
            height: 130,
            markMissing: false,
          ),
          Text(
            [
              if (count == 1) '仅 1 个有效点。次数可设为 5 或 10，连续采样后查看折线。',
              if (metric == '实际用时') '包含失败前已用时间。',
              if (focus != null || widget.rounds.length > limit)
                '最多显示最近 $limit 轮。',
              if (focus != null) '下方轮次表显示主链路。',
            ].join(),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _WaterfallPainter extends CustomPainter {
  _WaterfallPainter(this.segments, {required this.grid});

  final List<(Color, double, double)> segments;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (var i = 0; i <= 4; i++) {
      final x = size.width * i / 4;
      canvas.drawLine(Offset(x, 2), Offset(x, size.height - 2), line);
    }
    final top = size.height * 0.25, height = size.height * 0.5;
    for (final (color, start, end) in segments) {
      final left = start.clamp(0.0, 1.0) * size.width;
      final width = max(1.5, (end.clamp(0.0, 1.0) * size.width) - left);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, width, height),
          const Radius.circular(2),
        ),
        Paint()..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaterfallPainter old) => true;
}

String _size(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / 1024 / 1024).toStringAsFixed(2)} MiB';

/// Wireshark 风格的十六进制转储：偏移、16 字节十六进制、可打印字符。
String hexDump(Uint8List data, {int limit = 4096}) {
  final b = StringBuffer();
  final n = min(data.length, limit);
  for (var off = 0; off < n; off += 16) {
    final end = min(off + 16, n);
    b.write(off.toRadixString(16).padLeft(6, '0'));
    b.write('  ');
    for (var i = off; i < off + 16; i++) {
      b.write(i < end ? data[i].toRadixString(16).padLeft(2, '0') : '  ');
      b.write(i == off + 7 ? '  ' : ' ');
    }
    b.write(' ');
    for (var i = off; i < end; i++) {
      final c = data[i];
      b.writeCharCode(c >= 0x20 && c < 0x7f ? c : 0x2e);
    }
    b.writeln();
  }
  if (data.length > n) b.writeln('…');
  return b.toString();
}

/// 仅包含同一请求的文本和布局，滚动视口和动态表格放在区域外。
class _TraceSection extends StatelessWidget {
  const _TraceSection({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );
}
