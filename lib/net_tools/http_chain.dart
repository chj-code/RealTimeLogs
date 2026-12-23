import 'http_request.dart';
import 'http_metrics.dart';
import 'net_probes.dart';
import 'net_ui.dart';
import 'probe_attempt.dart';
import 'probe_log.dart';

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
    final reason = last ? result.text : t.statusLine ?? '—';
    TimingValue delta(TimingKind kind, double? end, double? start) =>
        TimingValue(kind, end == null || start == null ? null : end - start);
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
    return ProbeRow(
      state,
      [
        '$round/$total · ${i + 1}',
        label,
        uri.toString(),
        t.resolvedAddress ?? '—',
        TimingValue(TimingKind.dns, t.dnsMs),
        delta(TimingKind.rtt, t.connectMs, t.dnsMs),
        secure
            ? delta(TimingKind.tls, t.tlsMs, t.connectMs)
            : const TimingValue(TimingKind.tls, null, empty: '不适用'),
        TimingValue(TimingKind.wait, t.responseWaitMs),
        TimingValue(TimingKind.total, t.totalMs ?? partial),
        probeStamp(t.startedAt),
        chain.request.method,
        '${t.remotePort ?? uri.port}',
        delta(TimingKind.write, t.requestSentMs, ready),
        TimingValue(TimingKind.ttfb, t.firstByteMs),
        delta(TimingKind.headers, t.headersMs, t.firstByteMs),
        t.noBody
            ? const TimingValue(TimingKind.body, null, empty: '无正文')
            : delta(TimingKind.body, t.totalMs, t.headersMs),
        TimingValue(TimingKind.total, chain.elapsedMs),
        t.stage,
        partial == null
            ? '—'
            : logMs((partial - lastMilestone).clamp(0.0, double.infinity)),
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
      hop: i + 1,
      lastHop: last,
      interrupted: partial != null,
      detail: httpTrace(t, secure: secure),
      responseHeaders: List.unmodifiable(t.headers),
      bodyPreview: t.bodyPreview,
    );
  }
}
