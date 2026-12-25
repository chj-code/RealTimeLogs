import 'dart:convert';

import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/net_probes.dart';
import '../core/probe_attempt.dart';
import '../logs/probe_log.dart';
import 'http_metrics.dart';
import 'http_request.dart';

/// 一轮包含若干独立的 HTTP/1.1 连接，共用外层 ProbeAttempt 的总超时与取消信号。
class HttpChain {
  HttpChain(this.request);
  final ProbeRequest request;
  final hops = <({Uri uri, HttpTiming timing})>[];
  String? stopped;
  final _clock = Stopwatch();
  double? elapsedMs;
  double _hopStart = 0;
  double? interruptedMs;

  // 外层超时或用户停止时，底层 DNS / socket 可能尚未返回，先冻结已用时间。
  void finish() {
    if (elapsedMs != null) return;
    _clock.stop();
    elapsedMs = _clock.elapsedMicroseconds / 1000;
    if (hops.isNotEmpty && hops.last.timing.totalMs == null) {
      interruptedMs = elapsedMs! - _hopStart;
    }
  }

  String get trace => [
    if (elapsedMs != null) '本轮累计 ${fmtMs(elapsedMs)} · ${hops.length} 次连接',
    ?stopped,
    if (interruptedMs != null)
      '中断阶段  ${hops.last.timing.stage}  本跳已用 ${logMs(interruptedMs)}',
    for (final h in request.headers)
      if (RegExp(
        r'^(traceparent|x-b3-traceid|(?:x-)?(?:trace|request)-?id)$',
        caseSensitive: false,
      ).hasMatch(h.name))
        '请求标识 · ${h.name}: ${h.value}',
    for (final (i, hop) in hops.indexed)
      '第 ${i + 1} 跳 · ${request.method} ${hop.uri}\n${httpTrace(hop.timing, secure: hop.uri.scheme == "https")}',
  ].join('\n\n');

  Future<HttpTiming> run(
    ProbeAttempt attempt,
    Duration timeout,
    void Function(HttpTiming) progress,
  ) async {
    _clock.start();
    var current = request;
    try {
      while (true) {
        if (!attempt.active) throw StateError('检测已停止');
        final uri = current.uri;
        _hopStart = _clock.elapsedMicroseconds / 1000;
        final timing = await HttpProbe.run(
          uri,
          request: current,
          attempt: attempt,
          timeout: timeout,
          onProgress: (t) {
            if (!attempt.active) return;
            if (hops.isEmpty || hops.last.timing != t) {
              hops.add((uri: uri, timing: t));
            }
            progress(t);
          },
        );
        if (!attempt.active) throw StateError('检测已停止');
        if (timing.certificateError != null) {
          throw FormatException(timing.certificateError!);
        }
        final code = int.tryParse(
          timing.statusLine?.split(' ').elementAtOrNull(1) ?? '',
        );
        if (!current.follow || ![301, 302, 303, 307, 308].contains(code)) {
          return timing;
        }
        final header = timing.headers
            .where((h) => h.toLowerCase().startsWith('location:'))
            .firstOrNull;
        if (header == null || header.substring(9).trim().isEmpty) {
          stopped = '重定向缺少 Location';
          return timing;
        }
        final next = uri.resolve(header.substring(9).trim()).removeFragment();
        if (!['http', 'https'].contains(next.scheme) ||
            next.host.isEmpty ||
            next.userInfo.isNotEmpty ||
            next.origin != request.uri.origin) {
          stopped = '已停止跨源跳转，未向新地址发送请求';
        } else if (hops.any((hop) => hop.uri == next)) {
          stopped = '已停止循环跳转';
        } else if (hops.length >= 6) {
          stopped = '已达到 5 次跳转上限';
        }
        if (stopped != null) return timing;
        current = current.redirect(next);
      }
    } finally {
      finish();
    }
  }
}

/// 每个 HTTP 连接独立一行。未完成的阶段不填零，额外标记中断位置和已用时间。
class HttpRequestLog extends ProbeLog {
  BusinessRule? rule;
  HttpRequestLog()
    : super(const [
        ('轮 / 跳', 86),
        ('结果', 86),
        ('请求地址', 214),
        ('连接 IP', 133),
        ('DNS', 90),
        ('TCP', 90),
        ('TLS', 90),
        ('首字节等待', 100),
        ('本跳耗时', 100),
        ('开始时间', 182),
        ('方法', 72),
        ('端口', 62),
        ('请求写入', 104),
        ('TTFB', 110),
        ('响应头耗时', 110),
        ('正文耗时', 110),
        ('本轮耗时', 110),
        ('阶段', 142),
        ('中断阶段已用', 123),
        ('请求头 B', 90),
        ('请求体 B', 90),
        ('响应头 B', 90),
        ('已读正文 B', 107),
        ('声明长度 B', 106),
        ('本地端点', 192),
        ('全部解析地址', 280),
        ('协议', 98),
        ('证书校验', 106),
        ('重定向地址', 246),
        ('响应类型', 180),
        ('Server-Timing', 206),
        ('结果说明', 300),
      ], limit: 6000);

  List<ProbeRow> capture(
    HttpChain chain,
    int round,
    int total,
    NetStatus result,
  ) {
    chain.finish();
    final rows = [
      for (final (i, hop) in chain.hops.indexed)
        _hop(chain, round, total, i, hop.uri, hop.timing, result),
    ];
    prepend(rows);
    return rows;
  }

  ProbeRow _hop(
    HttpChain chain,
    int round,
    int total,
    int i,
    Uri uri,
    HttpTiming t,
    NetStatus result,
  ) {
    final last = i == chain.hops.length - 1;
    final partial = last ? chain.interruptedMs : null;
    final secure = uri.scheme == 'https';
    final ready = secure ? t.tlsMs : t.connectMs;
    final code = t.statusLine?.split(' ').elementAtOrNull(1);
    final failure = last && (result.state == NetState.error || partial != null);
    final state = last
        ? NetLog.status(result)
        : NetLog.http(t.statusLine ?? '') ?? NetState.warn;
    final label = failure
        ? (state == NetState.timeout
              ? '超时'
              : state == NetState.warn
              ? '已停止'
              : '失败')
        : code == null
        ? '—'
        : 'HTTP $code';
    final cancelled =
        last && result.state == NetState.warn && result.text.contains('手动停止');
    final reason = last ? result.text : t.statusLine ?? '—';
    // HTTP 错误响应也有真实耗时。超时只保留已经结束的阶段，不将等待上限算作响应。
    TimingValue measured(TimingKind kind, double? ms) =>
        TimingValue(kind, ms, measuredOnFailure: true);
    TimingValue delta(TimingKind kind, double? end, double? start) =>
        measured(kind, end == null || start == null ? null : end - start);
    String header(String key) {
      final values = t.headers
          .where((s) => s.toLowerCase().startsWith('$key:'))
          .map((s) => s.substring(key.length + 1).trim());
      return values.isEmpty ? '—' : values.join(', ');
    }

    final lastMilestone =
        t.headersMs ??
        t.firstByteMs ??
        t.requestSentMs ??
        t.requestHeadersMs ??
        t.tlsMs ??
        t.connectMs ??
        t.dnsMs ??
        0;
    final matched = last ? rule?.matches(t) : null;
    final httpCode = int.tryParse(code ?? '');
    final bodyDuration = t.totalMs != null && t.headersMs != null
        ? t.totalMs! - t.headersMs!
        : null;
    final facts = {
      '轮次': '$round',
      '跳转': '${i + 1}',
      '请求地址': uri.toString(),
      '目标 IP': t.resolvedAddress ?? '—',
      if (cancelled)
        '采样状态': '已停止'
      else ...{
        if (t.dnsMs != null) 'TCP': t.connectMs == null ? '失败' : '成功',
        if (secure && t.connectMs != null) 'TLS': t.tlsMs == null ? '失败' : '成功',
        if (t.certificateError != null) '证书校验': '失败',
        'HTTP 响应': httpCode == null ? '失败' : '成功',
        if (httpCode != null)
          'HTTP 2xx': httpCode >= 200 && httpCode < 300 ? '成功' : '失败',
        if (last && rule != null) ...{
          '业务判断': matched == null
              ? '无法判断'
              : matched
              ? '成功'
              : '失败',
          '判断条件': '${rule!.path}=${jsonEncode(rule!.expected)}',
        },
        if (t.certificateError != null)
          '异常阶段': '证书校验'
        else if (failure || partial != null)
          '异常阶段': t.stage
        else if (httpCode != null && httpCode >= 400)
          '异常阶段': 'HTTP ${httpCode ~/ 100}xx'
        else if (matched == false)
          '异常阶段': '业务判断',
      },
    };
    return ProbeRow(
      state,
      [
        '$round/$total · ${i + 1}',
        label,
        uri.toString(),
        t.resolvedAddress ?? '—',
        measured(TimingKind.dns, t.dnsMs),
        delta(TimingKind.rtt, t.connectMs, t.dnsMs),
        secure
            ? delta(TimingKind.tls, t.tlsMs, t.connectMs)
            : const TimingValue(TimingKind.tls, null, empty: '不适用'),
        measured(TimingKind.wait, t.responseWaitMs),
        TimingValue(
          TimingKind.total,
          t.totalMs ?? partial,
          measuredOnFailure: t.totalMs != null && t.statusLine != null,
        ),
        probeStamp(t.startedAt),
        chain.request.method,
        '${t.remotePort ?? uri.port}',
        delta(TimingKind.write, t.requestSentMs, ready),
        measured(TimingKind.ttfb, t.firstByteMs),
        delta(TimingKind.headers, t.headersMs, t.firstByteMs),
        t.noBody
            ? const TimingValue(TimingKind.body, null, empty: '无正文')
            : delta(TimingKind.body, t.totalMs, t.headersMs),
        TimingValue(
          TimingKind.total,
          chain.elapsedMs,
          measuredOnFailure: t.totalMs != null && t.statusLine != null,
        ),
        t.stage,
        if (partial == null)
          '—'
        else
          measured(
            TimingKind.total,
            (partial - lastMilestone).clamp(0.0, double.infinity),
          ),
        t.requestHeaderBytes > 0 ? '${t.requestHeaderBytes}' : '—',
        t.requestSentMs == null ? '—' : '${t.requestBodyBytes}',
        t.headerBytes == 0 ? '—' : '${t.headerBytes}',
        t.headersMs == null ? '—' : '${t.bodyBytes}',
        t.contentLength?.toString() ?? '—',
        t.localEndpoint ?? '—',
        t.addresses.isEmpty ? '—' : t.addresses.join(', '),
        t.statusLine?.split(' ').first ?? t.alpn ?? '—',
        !secure
            ? '不适用'
            : t.certificateError != null
            ? '未通过'
            : t.tlsMs != null
            ? '通过'
            : '—',
        header('location'),
        header('content-type'),
        header('server-timing'),
        reason,
      ],
      series: '${chain.request.method} ${chain.request.uri}',
      facts: facts,
      bars: httpBars(t, secure),
      metrics: {
        if (bodyDuration != null && bodyDuration > 0 && t.bodyBytes > 0)
          '正文读取 KiB/s': t.bodyBytes * 1000 / bodyDuration / 1024,
      },
      hop: i + 1,
      lastHop: last,
      interrupted: partial != null || cancelled,
      detail: [
        httpTrace(t, secure: secure),
        for (final e in facts.entries) '${e.key}  ${e.value}',
      ].join('\n'),
      responseHeaders: List.unmodifiable(t.headers),
      bodyPreview: t.bodyPreview,
    );
  }
}

/// 只判断已完整收到的 JSON。数字、布尔值和字符串用 JSON 类型区分。
class BusinessRule {
  const BusinessRule(this.path, this.expected);
  final String path;
  final Object? expected;
  static BusinessRule parse(String text) {
    final split = text.indexOf('=');
    if (split < 1) throw const FormatException('请输入字段路径和 JSON 值');
    final key = text.substring(0, split).trim();
    if (key.split('.').any((s) => s.isEmpty)) {
      throw const FormatException('字段路径有空段');
    }
    final value = jsonDecode(text.substring(split + 1));
    if (value is Map || value is List) {
      throw const FormatException('请使用字符串、数字、布尔值或 null');
    }
    return BusinessRule(key, value);
  }

  bool? matches(HttpTiming t) {
    if (t.bodyPreview == null ||
        t.capped ||
        t.totalMs == null ||
        t.bodyBytes > 2048 ||
        t.noBody ||
        t.bodyPreview!.contains('\uFFFD') ||
        utf8.encode(t.bodyPreview!).length != t.bodyBytes ||
        (t.contentLength != null && t.bodyBytes != t.contentLength)) {
      return null;
    }
    try {
      Object? data = jsonDecode(t.bodyPreview!);
      for (final key in path.split('.')) {
        if (data is! Map || !data.containsKey(key)) return false;
        data = data[key];
      }
      return data == expected;
    } on FormatException {
      return null;
    }
  }
}

List<(String, double, double)> httpBars(HttpTiming t, bool secure) {
  final bars = <(String, double, double)>[];
  double start = 0;
  for (final (label, end) in [
    ('DNS', t.dnsMs),
    ('TCP', t.connectMs),
    if (secure) ('TLS', t.tlsMs),
    ('写入', t.requestSentMs),
    ('等待首字节', t.firstByteMs),
    ('接收响应头', t.headersMs),
    if (!t.noBody) ('正文', t.totalMs),
  ]) {
    if (end == null || end < start) break;
    bars.add((label, start, end - start));
    start = end;
  }
  return bars;
}
