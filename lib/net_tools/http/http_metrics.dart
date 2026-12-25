import '../../shared/diagnostics/ui/net_ui.dart';
import '../core/net_probes.dart';
import '../logs/probe_log.dart';

typedef HttpMetric = ({
  String label,
  String value,
  String help,
  TimingValue? timing,
});

List<HttpMetric> httpMetrics(HttpTiming? t, {required bool secure}) {
  double? elapsed(double? end, double? start) =>
      end == null || start == null ? null : end - start;
  HttpMetric duration(String label, TimingValue timing, String help) =>
      (label: label, timing: timing, value: timing.text, help: help);
  final ready = secure ? t?.tlsMs : t?.connectMs;
  return [
    (
      label: '解析地址',
      timing: null,
      value: t?.resolvedAddress ?? '—',
      help: '本次实际连接的 IP 地址。系统可能返回多个地址，优先选用 IPv4，完整列表见链路详情。',
    ),
    duration(
      'DNS 解析',
      TimingValue(TimingKind.dns, t?.dnsMs),
      '从开始检测到系统返回地址列表的时间。系统缓存、hosts 配置或直接输入 IP 都可能让这一步很快。',
    ),
    duration(
      'TCP 连接',
      TimingValue(TimingKind.rtt, elapsed(t?.connectMs, t?.dnsMs)),
      '从解析完成到建立 TCP 连接的耗时。包含与目标主机握手的网络往返。',
    ),
    if (secure)
      duration(
        'TLS 握手',
        TimingValue(TimingKind.tls, elapsed(t?.tlsMs, t?.connectMs)),
        '从 TCP 连接建立到加密通道就绪的耗时，包括协商参数和系统证书校验。明文 HTTP 跳过此步骤。',
      ),
    duration(
      '请求写入',
      TimingValue(TimingKind.write, elapsed(t?.requestSentMs, ready)),
      '从连接就绪到本机写入并刷新 HTTP 请求的时间。写入完成不代表服务器已经收到请求。',
    ),
    duration(
      '等待响应首字节',
      TimingValue(TimingKind.wait, t?.responseWaitMs),
      '从本机写完请求，到收到第一个响应字节的时间。包括网络往返、代理转发和服务端处理，不能单独代表后端耗时。中间响应也算首字节。',
    ),
    duration(
      '累计首字节耗时',
      TimingValue(TimingKind.ttfb, t?.firstByteMs),
      '从开始检测到收到首个响应字节的累计时间（TTFB），包含 DNS、TCP、TLS、请求写入和等待响应。此项已包含前面的阶段，无需再相加。',
    ),
    duration(
      '接收响应头',
      TimingValue(TimingKind.headers, elapsed(t?.headersMs, t?.firstByteMs)),
      '从首字节到收齐最终响应头的时间，包含可能的中间响应。一次读取就收齐时可能为 0 ms。',
    ),
    duration(
      '接收响应体',
      TimingValue(
        TimingKind.body,
        t?.noBody == true ? null : elapsed(t?.totalMs, t?.headersMs),
        empty: t?.noBody == true ? '无正文' : '—',
      ),
      '从最终响应头收齐到结束读取的耗时。HEAD、204 和 304 等没有正文。最多读取 4 MiB，分块传输会去掉分块标记。没有长度或分块信息时，读取到连接关闭。',
    ),
    duration(
      '总耗时',
      TimingValue(TimingKind.total, t?.totalMs),
      '从开始解析到本次读取结束的累计时间。达到读取上限会提前结束，每一跳单独计时，不加载其他页面资源。',
    ),
    (
      label: '状态',
      timing: null,
      value: t?.statusLine?.split(' ').skip(1).join(' ') ?? '—',
      help: '服务器最终返回的 HTTP 状态。2xx 表示成功，3xx 通常表示跳转或缓存，4xx 表示请求问题，5xx 表示服务端问题。',
    ),
  ];
}

final _traceHeader = RegExp(
  r'^(location|server-timing|content-type|content-encoding|transfer-encoding|content-length|via|x-cache|cf-ray|traceparent|x-b3-traceid|(?:x-)?(?:trace|request)-?id):',
  caseSensitive: false,
);

String httpTrace(HttpTiming t, {required bool secure}) {
  final cert = t.certificate;
  return [
    '链路详情 · ${t.stage} · 以下时间从当前一跳开始累计',
    '开始时间  ${probeStamp(t.startedAt)}',
    if (t.localEndpoint != null)
      '本地端点  ${t.localEndpoint}  远端端口  ${t.remotePort}',
    if (t.requestSentMs != null || t.requestHeadersMs != null)
      '请求头  ${t.requestHeaderBytes} B',
    if (t.headersMs != null)
      '响应头  ${t.headerBytes} B  已读正文  ${t.bodyBytes} B  声明长度  ${t.contentLength ?? "未知"}',
    if (t.dnsMs != null) '${fmtMs(t.dnsMs)}  解析完成  ${t.addresses.join(", ")}',
    if (t.connectMs != null)
      '${fmtMs(t.connectMs)}  TCP 已连接  ${t.resolvedAddress}',
    if (t.tlsMs != null)
      '${fmtMs(t.tlsMs)}  TLS 就绪  ${t.alpn ?? ""}  ${t.certificateError ?? "系统校验通过"}',
    if (t.requestHeadersMs != null) '${fmtMs(t.requestHeadersMs)}  已写入请求头',
    if (t.requestSentMs != null)
      '${fmtMs(t.requestSentMs)}  已写入 HTTP/1.1 请求 · 正文 ${t.requestBodyBytes} B',
    if (t.firstByteMs != null) '${fmtMs(t.firstByteMs)}  收到响应首字节',
    for (final line in t.interim) '中间响应  $line',
    if (t.headersMs != null)
      '${fmtMs(t.headersMs)}  收齐响应头  ${t.headerBytes} B  ${t.statusLine}',
    for (final h in t.headers)
      if (_traceHeader.hasMatch(h)) '    $h',
    if (t.totalMs != null)
      '${fmtMs(t.totalMs)}  ${t.stage} · 已读正文 ${t.bodyBytes} B',
    '',
    for (final m in httpMetrics(t, secure: secure)) '${m.label}  ${m.value}',
    if (cert != null)
      '证书主题  ${cert.subject}\n颁发者  ${cert.issuer}\n有效期  ${cert.startValidity.toLocal()} 至 ${cert.endValidity.toLocal()}',
  ].join('\n');
}
