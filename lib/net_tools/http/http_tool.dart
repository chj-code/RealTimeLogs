import 'package:flutter/material.dart';

import '../../shared/diagnostics/analysis_dialog.dart';
import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';
import '../core/net_probes.dart';
import '../core/probe_batch.dart';
import '../logs/probe_log.dart';
import 'http_chain.dart';
import 'http_editor.dart';
import 'http_metrics.dart';
import 'http_request.dart';

/// 独立日志窗口没有网络工具页。先让用户核对请求，再在本窗口显示检测结果。
Future<void> showLogHttpTrace(
  BuildContext context,
  Map draft,
  ReportBook book,
  CurlParser? parseCurl,
) async {
  final RequestDraft initial;
  try {
    initial = RequestDraft.fromMap(draft);
  } on FormatException catch (error) {
    AppToast.show(context, error.message);
    return;
  }
  final request = await showDialog<ProbeRequest>(
    context: context,
    builder: (_) => HttpEditor(initial: initial, parseCurl: parseCurl),
  );
  if (!context.mounted || request == null) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialog) => Dialog.fullscreen(
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => Navigator.of(dialog).pop(),
              icon: const Icon(Icons.close, size: 16),
              label: const Text('返回 App端日志'),
            ),
          ),
          Expanded(
            child: ReportScope(
              book: book,
              child: HttpTool(parseCurl: parseCurl, initial: request),
            ),
          ),
        ],
      ),
    ),
  );
}

class HttpTool extends StatefulWidget {
  const HttpTool({super.key, this.parseCurl, this.initial, this.input});
  final HttpProbeInput? input;
  final ProbeRequest? initial;
  final CurlParser? parseCurl;

  @override
  State<HttpTool> createState() => HttpToolState();
}

class HttpToolState extends State<HttpTool> {
  late final _input = widget.input ?? HttpProbeInput();
  final _batch = ProbeBatch('15', timeoutKey: 'http');
  final _requests = HttpRequestLog();
  bool get _busy => _batch.busy;
  HttpTiming? _timing;
  String? _error;
  bool _secure = true;
  ProbeRequest? get _imported => _input.imported;
  HttpChain? _chain;
  bool _confirming = false;
  @override
  void initState() {
    super.initState();
    if (widget.initial case final request?) _applyRequest(request);
  }

  String _rule = '';
  Future<void> _editRule() async {
    String draft = _rule;
    String? error;
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('业务成功条件'),
          content: SizedBox(
            width: 410,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '检查最后一跳完整的 JSON 正文（最多 2 KiB）。用点分隔字段，等号右边填 JSON 值。正文不完整时标为无法判断，留空关闭。',
                ),
                const SizedBox(height: 12),
                TextFormField(
                  initialValue: _rule,
                  autofocus: true,
                  onChanged: (v) => draft = v,
                  decoration: InputDecoration(
                    hintText: 'data.code=0 或 result="ok"',
                    errorText: error,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () {
                try {
                  if (draft.trim().isNotEmpty) BusinessRule.parse(draft);
                  Navigator.pop(ctx, draft.trim());
                } on FormatException {
                  update(() => error = '示例 data.success=true 或 code=0');
                }
              },
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
    if (mounted && value != null) {
      setState(() {
        _rule = value;
        _requests.rule = value.isEmpty ? null : BusinessRule.parse(value);
      });
    }
  }

  void _applyRequest(ProbeRequest request) {
    _input.apply(request);
    _secure = request.uri.scheme == 'https';
    _batch.count.text = '1';
  }

  Future<void> edit({Map? fromLog}) async {
    if (_busy || _confirming) {
      AppToast.show(context, '请先停止当前检测');
      return;
    }
    try {
      final result = await _input.edit(
        context,
        widget.parseCurl,
        fromLog: fromLog,
      );
      if (result == null || !mounted || _busy) return;
      setState(() {
        _clearRequest();
        _applyRequest(result);
      });
    } on FormatException catch (e) {
      if (mounted) AppToast.show(context, e.message);
    }
  }

  void _clearRequest() {
    _input.clear();
    _secure = true;
    _batch.clear();
    _error = null;
    _timing = null;
    _chain = null;
  }

  @override
  void dispose() {
    _batch.dispose();
    if (widget.input == null) _input.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (_busy || _confirming) return;
    final ProbeRequest request;
    try {
      request = _input.request;
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    final uri = request.uri;
    final method = request.method;
    if (!request.readOnly) {
      final count = _batch.count.read(context);
      if (count == null) return;
      _confirming = true;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('确认发送 $count 次 $method 请求？'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: SelectableText(
                '$uri\n\n请求头 ${request.headers.length} 项 · 正文 ${request.bytes.length} B\n该操作可能修改服务端数据。请确认目标环境和发送次数。',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认发送'),
            ),
          ],
        ),
      );
      _confirming = false;
      if (!mounted || ok != true) return;
    }
    final previous = _batch.status;
    final batchRows = <ProbeRow>[];
    await _batch.start(
      context,
      refresh: () => setState(() {}),
      reset: () {
        _secure = uri.scheme == 'https';
        _chain = HttpChain(request);
        _timing = null;
        _error = null;
      },
      onError: (message) {
        _error = '${_timing?.stage ?? "请求"} · $message';
      },
      onResult: (round, total, result) {
        final rows = _requests.capture(_chain!, round, total, result);
        batchRows.addAll(rows);
        ReportScope.read(context)?.history?.save(
          'HTTP / TLS',
          [
            '$method $uri · 第 $round/$total 次',
            result.text,
            '超时 ${_batch.timeout.parsed} ms · 间隔 ${_batch.interval.parsed} ms',
            _requests.tsv(rows),
            _chain!.trace,
          ].join('\n'),
          observations: () => _requests.observations(subset: rows),
          trends: () => _requests.trends(subset: rows),
        );
      },
      check: (attempt, timeout) async {
        final chain = _chain!;
        final timing = await chain.run(attempt, timeout, (t) {
          if (mounted && attempt.active) {
            setState(() => _timing = t);
          }
        });
        final code = int.tryParse(
          timing.statusLine?.split(' ').elementAtOrNull(1) ?? '',
        );
        if (code == null) throw const FormatException('无法识别 HTTP 状态码');
        final label =
            'HTTP $code · ${fmtMs(chain.elapsedMs)}${chain.hops.length > 1 ? " · ${chain.hops.length} 跳" : ""}';
        if (chain.stopped != null) {
          return NetStatus.warn('$label · ${chain.stopped}');
        }
        if (timing.capped) return NetStatus.warn('$label · 达到 4 MiB 读取上限');
        final rule = _requests.rule;
        if (rule != null) {
          final matches = rule.matches(timing);
          if (matches == null) return NetStatus.warn('$label · 业务无法判断');
          if (!matches) return NetStatus.warn('$label · 业务条件未满足');
          return code >= 400
              ? NetStatus.warn('$label · 业务条件满足')
              : NetStatus.ok('$label · 业务条件满足');
        }
        return code >= 400 ? NetStatus.warn(label) : NetStatus.ok(label);
      },
    );
    if (mounted && !_busy && _batch.status != previous) {
      ReportScope.read(context)?.record(
        'HTTP / TLS',
        '$method $uri\n${_batch.status?.text}\n${_requests.tsv(batchRows)}',
        archive: false,
        observations: () => _requests.observations(subset: batchRows),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = _timing;
    final cert = t?.certificate;
    return NetToolFrame(
      title: 'HTTP / TLS',
      modeBusy: _busy,
      status: _batch.checking && t != null
          ? NetStatus.running('${_batch.status?.text} · ${t.stage}')
          : _batch.status ?? const NetStatus.idle('未检查'),
      description: _imported == null
          ? '可导入 cURL、JSON 或从 App 端日志跟踪接口。点击问号查看口径。证书校验失败时停止发送。每跳一行，横向滚动查看全部耗时，点击行查看响应和链路。'
          : '${_input.method} · 自定义请求头 ${_imported!.headers.length} 项 · 正文 ${_imported!.bytes.length} B · ${_imported!.follow ? "跟踪同源跳转" : "不跟随跳转"} · 指标显示当前一跳，完整过程见链路详情。',
      controls: [
        ..._input.controls(
          busy: _busy,
          run: _run,
          edit: () => edit(),
          remove: () => setState(_clearRequest),
          changeMethod: (v) => setState(() => _input.method = v),
        ),
        ..._batch.controls,
        NetButton(
          label: _busy
              ? '停止'
              : _imported == null
              ? '检查'
              : '发送并跟踪',
          icon: _busy ? Icons.stop : Icons.bolt,
          onPressed: _busy ? () => setState(_batch.stop) : _run,
        ),
        NetButton(
          label: _rule.isEmpty ? '业务条件' : '业务条件 ✓',
          primary: false,
          icon: Icons.rule,
          onPressed: _busy ? null : _editRule,
        ),
        if (_requests.rows.isNotEmpty) AnalysisButton(_requests.observations),
        NetButton(
          label: '链路详情',
          icon: Icons.timeline,
          primary: false,
          onPressed: t == null
              ? null
              : () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('HTTP / TLS 链路详情'),
                    content: SizedBox(
                      width: 680,
                      height: 440,
                      child: NetTextBlock(
                        _chain!.trace,
                        lineState: NetLog.line,
                      ),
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
          label: '清除',
          icon: Icons.delete_sweep_outlined,
          primary: false,
          onPressed: _busy || (_batch.status == null && _requests.rows.isEmpty)
              ? null
              : () => setState(() {
                  _batch.clear();
                  _requests.rows.clear();
                  _timing = null;
                  _chain = null;
                  _error = null;
                }),
        ),
      ],
      child: NetSplit(
        initial: 0.42,
        minFirst: 56,
        minSecond: 140,
        first: SingleChildScrollView(
          child: SelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_error != null) NetBanner('请求失败：$_error'),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final metric in httpMetrics(t, secure: _secure))
                      NetStat(
                        metric.label,
                        metric.value,
                        color: metric.label == '状态' && t?.statusLine != null
                            ? netStateColor(
                                context,
                                NetLog.http(t!.statusLine!) ?? NetState.idle,
                              )
                            : null,
                        timing: metric.timing,
                        help: metric.help,
                      ),
                  ],
                ),
                if (cert != null) ...[
                  const SizedBox(height: 10),
                  NetPanel(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t!.certificateError ?? '证书已通过系统校验',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            color: t.certificateError == null
                                ? const Color(0xFF22A06B)
                                : scheme.error,
                          ),
                        ),
                        const SizedBox(height: 6),
                        SelectableText(
                          '主题：${cert.subject}\n颁发者：${cert.issuer}\n'
                          '有效期：${cert.startValidity.toLocal()} 至 ${cert.endValidity.toLocal()}'
                          '（剩余 ${cert.endValidity.difference(DateTime.now()).inDays} 天）'
                          '${t.alpn == null ? '' : '\nALPN：${t.alpn}'}',
                          style: const TextStyle(fontSize: 12, height: 1.5),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        second: ProbeLogTable(_requests, title: 'HTTP 请求日志'),
      ),
    );
  }
}
