import 'dart:async';

import 'package:flutter/material.dart';

import '../ui/app_toast.dart';
import 'diagnostic_report.dart';
import 'net_probes.dart';
import 'net_ui.dart';
import 'probe_log.dart';
import 'probe_attempt.dart';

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
      error = errorText(e);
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
  Map<String, String> rows() {
    final t = timing;
    final cert = t?.certificate;
    String phase(double? end, double? start) =>
        end == null || start == null ? '—' : fmtMs(end - start);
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
      'DNS 耗时': fmtMs(t?.dnsMs),
      'TCP 连接': phase(t?.connectMs, t?.dnsMs),
      'TLS 握手': phase(t?.tlsMs, t?.connectMs),
      '请求写入': phase(t?.requestSentMs, t?.tlsMs ?? t?.connectMs),
      '等待响应首字节': fmtMs(t?.responseWaitMs),
      '累计首字节耗时': fmtMs(t?.firstByteMs),
      '接收响应头': phase(t?.headersMs, t?.firstByteMs),
      '总耗时': fmtMs(elapsedMs),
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
  final _a = TextEditingController(), _b = TextEditingController();
  final _timeout = NetNumber.time('超时', '10', max: 120000);
  List<EndpointResult> _results = [];
  bool _busy = false;
  bool _stopped = false;
  @override
  void dispose() {
    _cancel();
    _a.dispose();
    _b.dispose();
    _timeout.dispose();
    super.dispose();
  }

  void _cancel() {
    _busy = false;
    _stopped = true;
    for (final row in _results) {
      row.attempt.cancel();
    }
  }

  Future<void> _run() async {
    if (_busy) return;
    final ms = _timeout.read(context);
    if (ms == null) return;
    final List<EndpointResult> results;
    try {
      results = [
        for (final field in [_a, _b]) EndpointResult(parseEndpoint(field.text)),
      ];
      if (results.first.uri == results.last.uri) {
        throw const FormatException('请填写两个不同的环境地址');
      }
    } on FormatException catch (e) {
      AppToast.show(context, e.message);
      return;
    }
    setState(() {
      _busy = true;
      _stopped = false;
      _results = results;
    });
    await Future.wait(
      results.map((item) async {
        await item.run(Duration(milliseconds: ms));
        if (mounted && _results == results && _busy) setState(() {});
      }),
    );
    if (!mounted || _results != results || !_busy) return;
    setState(() => _busy = false);
    ReportScope.read(context)?.record('环境对比', _text);
  }

  String get _text => [
    for (final (i, item) in _results.indexed)
      '环境 ${i == 0 ? "A" : "B"}\n${item.rows().entries.map((e) => "${e.key}  ${e.value}").join("\n")}',
  ].join('\n\n');

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ready = _results.isNotEmpty && !_busy && !_stopped;
    final tables = _results.map((e) => e.rows()).toList();
    final a = _results.firstOrNull?.timing?.totalMs,
        b = _results.lastOrNull?.timing?.totalMs;
    final status = _busy
        ? NetStatus.running('已返回 ${_results.where((r) => r.done).length}/2')
        : _stopped
        ? const NetStatus.warn('已停止')
        : !ready
        ? const NetStatus.idle('待检测')
        : _results.any((e) => e.warning)
        ? const NetStatus.warn('存在异常，请核对结果')
        : NetStatus.ok(
            a == null || b == null || a == b
                ? '已完成'
                : '本次 ${a < b ? "A" : "B"} 快 ${fmtMs((a - b).abs())}',
          );
    return NetToolFrame(
      title: '环境对比',
      status: status,
      description:
          '并行检测两个地址，发送 HEAD 请求，不跟随重定向。证书校验失败时停在 TLS 握手。建议使用相同路径。高亮行表示地址、状态或证书不同。单次耗时受缓存和网络波动影响。',
      controls: [
        NetField(
          label: '环境 A',
          controller: _a,
          hint: 'https://test.example.com/',
          enabled: !_busy,
          width: 245,
        ),
        NetField(
          label: '环境 B',
          controller: _b,
          hint: 'https://example.com/',
          enabled: !_busy,
          width: 245,
        ),
        _timeout.field(enabled: !_busy),
        NetButton(
          label: _busy ? '停止' : '开始对比',
          icon: _busy ? Icons.stop : Icons.compare_arrows,
          onPressed: _busy
              ? () {
                  setState(_cancel);
                  for (final item in _results) {
                    if (!item.done) item.error = '手动停止';
                  }
                  ReportScope.read(context)?.record('环境对比', '手动停止\n$_text');
                }
              : _run,
        ),
        NetButton(
          label: '复制',
          primary: false,
          onPressed: ready ? () => copyText(context, _text) : null,
        ),
      ],
      child: tables.isEmpty || _stopped
          ? const Center(child: Text('填写两个环境地址后开始对比'))
          : NetPanel(
              padding: 0,
              child: ListView(
                children: [
                  for (final key in ['对比项', ...tables.first.keys])
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(color: colors.outlineVariant),
                        ),
                        color: key == '对比项'
                            ? colors.surfaceContainerHighest
                            : ready &&
                                  [
                                    '结果',
                                    '解析地址',
                                    '证书校验',
                                    '证书到期',
                                    '证书主题',
                                    '颁发者',
                                  ].contains(key) &&
                                  tables[0][key] != tables[1][key]
                            ? colors.primary.withValues(alpha: 0.09)
                            : null,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 100,
                            child: Text(
                              key,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          for (final (i, table) in tables.indexed)
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: SelectableText(
                                  table[key] ?? (i == 0 ? '环境 A' : '环境 B'),
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: key == '对比项' || key == '总耗时'
                                        ? FontWeight.bold
                                        : null,
                                    color: key == '结果'
                                        ? netStateColor(
                                            context,
                                            _results[i].error != null
                                                ? NetLog.failure(
                                                    _results[i].error!,
                                                  )
                                                : NetLog.http(
                                                        table[key] ?? '',
                                                      ) ??
                                                      NetState.idle,
                                          )
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
    );
  }
}
