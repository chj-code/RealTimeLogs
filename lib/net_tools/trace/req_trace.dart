import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../connectivity/ip_geo.dart';
import '../core/net_system.dart';
import '../core/probe_attempt.dart';
import '../http/http_request.dart';
import '../query/dns_client.dart';
import 'req_trace_cdn.dart';
import 'req_trace_tls.dart';

part 'req_trace_diagnostics.dart';

/// 事件所在的协议层，对应 Wireshark 的协议列。
enum TraceLayer {
  dns('DNS'),
  tcp('TCP'),
  tls('TLS'),
  http('HTTP'),
  info('信息'),
  error('错误');

  const TraceLayer(this.label);
  final String label;
}

/// 一条事件：应用层可见的一次收发或状态变化。
class TraceEvent {
  TraceEvent(
    this.hop,
    this.ms,
    this.layer,
    this.direction,
    this.summary, {
    this.bytes = 0,
    this.data,
    String? label,
  }) : label = label ?? '#${hop + 1}';

  /// 所属跳转（第几个请求），从 0 开始。
  final int hop;

  /// 请求标签，多 IP 对比的请求带上目标地址，例如「#2 @1.2.3.4」。
  final String label;

  /// 距本次追踪开始的毫秒数。
  final double ms;
  final TraceLayer layer;

  /// → 本机发出，← 收到，· 状态。
  final String direction;
  final String summary;
  final int bytes;
  final Uint8List? data;
}

class TraceDns {
  String? server;
  final cnames = <String>[];
  final records = <DnsRecord>[];
  double? queryMs;
  String? queryError;
  final results = <String>[];
  final systemAddresses = <String>[];
  double? systemMs;
}

class TraceTls {
  String? sni;
  String? alpn;
  double? handshakeMs;
  X509Certificate? certificate;
  String? certificateError;
  TlsHello? hello;
  String? serverAlpn;
  String? probeError;
}

/// 跳转链中的一个请求。各阶段时间均相对本跳开始。
class ChainHop {
  ChainHop(this.index, this.request, this.startMs, {this.pinned});

  final int index;
  final ProbeRequest request;
  final double startMs;

  /// 多 IP 对比时直接连接的地址；Host 和 SNI 仍使用域名。
  final String? pinned;

  bool get wasStopped => error == '已停止';
  bool get hasResponse => totalMs != null && error == null && status != null;
  bool get comparable => hasResponse && status! < 400;

  String get label =>
      pinned == null ? '#${index + 1}' : '#${index + 1} @$pinned';
  bool get isIpv6 => (remoteAddress ?? pinned ?? '').contains(':');
  Uri get uri => request.uri;
  bool get secure => uri.scheme == 'https';
  int get port => uri.hasPort ? uri.port : (secure ? 443 : 80);

  // 只使用本次确实尝试过的地址，不把所有 DNS 记录当成请求路径。
  Set<String> get attemptedAddresses => {
    ?remoteAddress,
    for (final attempt in connects) attempt.address,
  };

  final dns = TraceDns();
  final connects = <({String address, double ms, String? error})>[];
  TraceTls? tls;
  String? remoteAddress;
  String? local;
  double? dnsMs, connectMs, tlsMs, sentMs, firstByteMs, headersMs, totalMs;
  Uint8List requestHead = Uint8List(0);
  Uint8List requestBody = Uint8List(0);
  String? statusLine;
  int? status;
  final headers = <(String, String)>[];
  final interim = <String>[];
  Uint8List body = Uint8List(0);
  int wireBytes = 0;
  int headerBytes = 0;
  bool capped = false;
  bool closedByServer = false;
  String stage = 'DNS 解析';
  String? error;
  CdnInfo? cdn;
  Uri? redirect;
  String? _digest;

  /// 请求完成后才计算并缓存正文摘要。
  String? get digest => totalMs == null ? null : _digest ??= bodyDigest(this);

  String? header(String name) {
    final key = name.toLowerCase();
    for (final (k, v) in headers) {
      if (k.toLowerCase() == key) return v;
    }
    return null;
  }

  /// 瀑布图和各轮趋势使用同一组起止时间。中断阶段不能当作已完成。
  List<(String, double, double)> get measuredPhases {
    final ends = <(String, double?)>[
      if (pinned == null) ('DNS', dnsMs),
      ('连接', connectMs),
      if (secure) ('TLS', tlsMs),
      ('发送', sentMs),
      ('等待首字节', firstByteMs),
      ('接收', error == null ? totalMs : null),
    ];
    final phases = <(String, double, double)>[];
    var previous = 0.0;
    for (final (name, end) in ends) {
      if (end == null || !end.isFinite || end < previous) break;
      phases.add((name, previous, end));
      previous = end;
    }
    return phases;
  }

  String get remote => remoteAddress == null
      ? '—'
      : remoteAddress!.contains(':')
      ? '[$remoteAddress]:$port'
      : '$remoteAddress:$port';

  /// 解开 gzip / deflate 后的响应正文；br 等无法解码时返回原始字节。
  ({Uint8List bytes, String? note}) get decodedBody {
    final encoding = header('content-encoding')?.toLowerCase().trim();
    if (encoding == null || encoding.isEmpty || encoding == 'identity') {
      return (bytes: body, note: null);
    }
    if (capped) return (bytes: body, note: '正文已截断，未解压（$encoding）');
    try {
      final data = switch (encoding) {
        'gzip' || 'x-gzip' => gzip.decode(body),
        'deflate' => zlib.decode(body),
        _ => null,
      };
      if (data == null) return (bytes: body, note: '$encoding 压缩，未解码');
      return (bytes: Uint8List.fromList(data), note: '已解压 $encoding');
    } catch (e) {
      return (bytes: body, note: '$encoding 解压失败');
    }
  }
}

/// 节点路径（二期）：到某个服务器地址经过的网络节点。
class ServerRoute {
  ServerRoute(this.address, this.port);

  final String address;
  final int port;
  final hops = <RouteNode>[];
  RouteProbeOptions? probeOptions;
  bool running = true;
  bool tcp = false;
  bool stopped = false;
  String? error;
  RouteAnalysis get analysis => RouteAnalysis.of(hops);
}

class RequestTrace {
  RequestTrace(this.request, {this.stageTimeout});
  final Duration? stageTimeout;

  final ProbeRequest request;
  final startedAt = DateTime.now();
  final hops = <ChainHop>[];
  final events = <TraceEvent>[];
  final routes = <String, ServerRoute>{};

  // TCP 追踪与端口有关。同一个地址的 ICMP / UDP 路径可以在请求间复用。
  Map<String, ServerRoute> routeTargets({required bool tcp}) {
    final targets = <String, ServerRoute>{};
    for (final h in allHops) {
      for (final ip in h.attemptedAddresses) {
        final useTcp = tcp && NetSystem.canTraceTcp(ip);
        final key = useTcp ? 'tcp:$ip:${h.port}' : ip;
        targets.putIfAbsent(key, () => ServerRoute(ip, h.port)..tcp = useTcp);
      }
    }
    return targets;
  }

  // 后续轮次或关闭节点追踪时，仍保留这一轮实际建立的连接。
  Iterable<ChainHop> get endpointsWithoutRoutes => routes.isEmpty
      ? allHops.where((h) => h.remoteAddress != null)
      : const <ChainHop>[];

  Iterable<ServerRoute> routesFor(ChainHop hop) =>
      routes.values.where((r) => r.matches(hop));

  /// 多 IP 对比：跳转链第几个请求 → 分别连接每个解析地址的结果。
  // 等待中的地址不创建 ChainHop，避免事件和 HAR 混入未发送的请求。
  final compareTargets = <int, List<String>>{};
  final variants = <int, List<ChainHop>>{};
  bool compareStopped = false;
  final serverGeo = <String, IpGeo>{};
  int compareDone = 0;
  int compareTotal = 0;
  String? compareNote;
  String? stopped;
  String? proxy;
  double? totalMs;

  ChainHop? get last => hops.lastOrNull;
  Iterable<ChainHop> get allHops => [
    ...hops,
    for (final list in variants.values) ...list,
  ];
}

class _Stopped implements Exception {
  const _Stopped();
}

/// 直接用 socket 走完整个跳转链，逐步记录 DNS、TCP、TLS 和 HTTP 事件。
class RequestTracer {
  RequestTracer(
    ProbeRequest request, {
    this.followRedirects = true,
    this.crossOrigin = true,
    this.tlsProbe = true,
    this.allowBadCertificate = false,
    this.timeout = const Duration(seconds: 15),
    this.maxRedirects = 10,
    this.maxBody = 8 * 1024 * 1024,
    this.compareAddresses = true,
    this.maxAddresses = 8,
    this.compareMaxBody = 1024 * 1024,
    this.dnsServer,
    this.onUpdate,
  }) : trace = RequestTrace(request, stageTimeout: timeout);

  /// 域名解析出多个地址时，逐个地址再请求一次，便于对比各 IP 的表现。
  final bool compareAddresses;
  final int maxAddresses;
  final int compareMaxBody;

  final RequestTrace trace;
  final bool followRedirects;
  final bool crossOrigin;
  final bool tlsProbe;
  final bool allowBadCertificate;
  final Duration timeout;
  final int maxRedirects;
  final int maxBody;
  final String? dnsServer;
  final void Function()? onUpdate;

  final _clock = Stopwatch();
  Socket? _socket;
  bool _cancelled = false;
  List<String>? _servers;
  NetProcesses? _routes;
  final _dnsCommands = NetProcesses();
  final _extras = <ProbeAttempt>{};

  // 辅助解析和握手可并行进行。较长的自定义超时不应阻塞手动停止。
  Future<T> _extra<T>(Future<T> Function(ProbeAttempt) action) async {
    _check();
    final attempt = ProbeAttempt();
    _extras.add(attempt);
    try {
      return await attempt.run(timeout, () => action(attempt));
    } finally {
      _extras.remove(attempt);
    }
  }

  double get _now => _clock.elapsedMicroseconds / 1000;
  bool get cancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _socket?.destroy();
    _dnsCommands.stop();
    for (final extra in _extras.toList()) {
      extra.cancel();
    }
    _routes?.stop();
  }

  void _check() {
    if (_cancelled) throw const _Stopped();
  }

  Future<RequestTrace> run() async {
    // 读取系统代理要启动子进程，不计入追踪耗时。
    trace.proxy = await systemProxy(scheme: trace.request.uri.scheme);
    if (_cancelled) {
      onUpdate?.call();
      return trace;
    }
    _clock.start();
    var current = trace.request;
    try {
      while (true) {
        final hop = ChainHop(trace.hops.length, current, _now);
        trace.hops.add(hop);
        await _runHop(hop);
        if (hop.error != null || _cancelled) break;
        final next = _next(hop);
        if (next == null) break;
        current = next;
      }
    } finally {
      trace.totalMs = _now;
      _socket?.destroy();
      onUpdate?.call();
    }
    if (compareAddresses && !_cancelled) {
      try {
        await _compare();
      } finally {
        trace.compareStopped = _cancelled;
        onUpdate?.call();
      }
    }
    return trace;
  }

  Future<void> _compare() async {
    final jobs = <(ChainHop, List<String>)>[];
    for (final hop in List.of(trace.hops)) {
      final addresses = <String>{
        for (final raw in [
          ...hop.dns.systemAddresses,
          for (final r in hop.dns.records)
            if (r.type == DnsType.a.code || r.type == DnsType.aaaa.code) r.data,
        ])
          ?InternetAddress.tryParse(raw)?.address,
      };
      if (addresses.length > 1) {
        jobs.add((hop, addresses.take(maxAddresses).toList()));
      }
    }
    if (jobs.isEmpty) return;
    if (!trace.request.readOnly) {
      trace.compareNote = '${trace.request.method} 可能修改服务端数据，未对多个地址重复发送';
      return;
    }
    trace.compareTotal = jobs.fold(0, (n, j) => n + j.$2.length);
    for (final (hop, addresses) in jobs) {
      trace.compareTargets[hop.index] = addresses;
    }
    for (final (hop, addresses) in jobs) {
      if (_cancelled) return;
      final list = trace.variants[hop.index] = [];
      _event(
        hop,
        TraceLayer.info,
        '·',
        '多 IP 对比：${hop.uri.host} 共 ${addresses.length} 个地址，逐个直连再请求一次',
      );
      for (final address in addresses) {
        if (_cancelled) return;
        final variant = ChainHop(hop.index, hop.request, _now, pinned: address);
        list.add(variant);
        await _runHop(variant);
        final location = variant.header('location')?.trim();
        if ([301, 302, 303, 307, 308].contains(variant.status) &&
            location != null &&
            location.isNotEmpty) {
          final target = Uri.tryParse(location);
          if (target != null) variant.redirect = variant.uri.resolveUri(target);
        }
        trace.compareDone++;
        onUpdate?.call();
      }
    }
  }

  /// 查询所有服务器地址的归属地。
  Future<void> locateServers({bool online = false}) async {
    final ips = {for (final h in trace.allHops) ?h.remoteAddress};
    for (final ip in ips) {
      trace.serverGeo[ip] = await IpGeoLookup.offline(ip);
    }
    if (online && ips.isNotEmpty && !_cancelled) {
      try {
        final found = await IpGeoLookup.online(ips);
        for (final ip in ips) {
          trace.serverGeo[ip] = IpGeoLookup.merge(
            trace.serverGeo[ip]!,
            found[ip],
          );
        }
      } catch (_) {}
    }
    onUpdate?.call();
  }

  void _event(
    ChainHop hop,
    TraceLayer layer,
    String direction,
    String summary, {
    int bytes = 0,
    List<int>? data,
  }) {
    trace.events.add(
      TraceEvent(
        hop.index,
        _now,
        layer,
        direction,
        summary,
        bytes: bytes,
        data: data == null ? null : Uint8List.fromList(data),
        label: hop.label,
      ),
    );
    onUpdate?.call();
  }

  Future<void> _runHop(ChainHop hop) async {
    final uri = hop.uri;
    final t0 = _now;
    double lap() => _now - t0;
    String ms(double v) => '${v.toStringAsFixed(1)} ms';
    Future<void>? detail;
    try {
      _check();
      _event(
        hop,
        TraceLayer.info,
        '·',
        hop.pinned == null
            ? '第 ${hop.index + 1} 个请求 · ${hop.request.method} $uri'
            : '直连 ${hop.pinned} · ${hop.request.method} $uri',
      );
      final List<InternetAddress> addresses;
      final literal = InternetAddress.tryParse(uri.host);
      if (hop.pinned case final pinned?) {
        addresses = [InternetAddress(pinned)];
        hop.dnsMs = lap();
        _event(
          hop,
          TraceLayer.dns,
          '·',
          '使用指定地址 $pinned，跳过 DNS；Host 与 SNI 仍为 ${uri.host}',
        );
      } else if (literal != null) {
        addresses = [literal];
        hop.dnsMs = lap();
        _event(hop, TraceLayer.dns, '·', '目标是 IP 地址，跳过 DNS');
      } else {
        _event(hop, TraceLayer.dns, '→', '系统解析 ${uri.host}');
        // 直接向 DNS 服务器查询与连接并行，不阻塞也不计入 TCP 连接耗时。
        detail = _dnsDetail(hop);
        addresses = await InternetAddress.lookup(uri.host).timeout(timeout);
        _check();
        if (addresses.isEmpty) throw const SocketException('DNS 未返回可用地址');
        hop
          ..dnsMs = lap()
          ..dns.systemMs = lap()
          ..dns.systemAddresses.addAll(addresses.map((a) => a.address));
        _event(
          hop,
          TraceLayer.dns,
          '←',
          '系统解析结果 ${hop.dns.systemAddresses.join('、')}（${ms(hop.dnsMs!)}）',
        );
      }

      hop.stage = 'TCP 连接';
      final ordered = [
        ...addresses.where((a) => a.type == InternetAddressType.IPv4),
        ...addresses.where((a) => a.type != InternetAddressType.IPv4),
      ];
      Socket? socket;
      for (final address in ordered.take(4)) {
        final start = _now;
        final target = address.type == InternetAddressType.IPv6
            ? '[${address.address}]:${hop.port}'
            : '${address.address}:${hop.port}';
        _event(hop, TraceLayer.tcp, '→', '连接 $target（SYN）');
        try {
          socket = await Socket.connect(address, hop.port, timeout: timeout);
          hop.connects.add((
            address: address.address,
            ms: _now - start,
            error: null,
          ));
          hop.remoteAddress = address.address;
          _socket = socket;
          _check();
          break;
        } on _Stopped {
          rethrow;
        } catch (e) {
          _check();
          hop.connects.add((
            address: address.address,
            ms: _now - start,
            error: describeError(e),
          ));
          _event(
            hop,
            TraceLayer.error,
            '·',
            '连接 $target 失败：${describeError(e)}',
          );
        }
      }
      if (socket == null) {
        final reason = hop.connects.lastOrNull?.error;
        if (hop.pinned != null && reason != null) {
          throw SocketException(reason);
        }
        throw const SocketException('全部地址连接失败');
      }
      _socket = socket;
      hop.connectMs = lap();
      hop.local = '本机端口 ${socket.port}';
      _event(
        hop,
        TraceLayer.tcp,
        '←',
        '连接已建立 ${hop.remote}，${hop.local}（${ms(hop.connects.last.ms)}）',
      );

      if (hop.secure) {
        hop.stage = 'TLS 握手';
        final tls = hop.tls = TraceTls()
          ..sni = literal == null ? uri.host : null;
        _event(
          hop,
          TraceLayer.tls,
          '→',
          'ClientHello${tls.sni == null ? '' : ' · SNI ${tls.sni}'} · ALPN http/1.1',
        );
        final start = _now;
        final secured = await SecureSocket.secure(
          socket,
          host: uri.host,
          supportedProtocols: const ['http/1.1'],
          onBadCertificate: (_) {
            tls.certificateError = '证书未通过系统校验';
            return true;
          },
        ).timeout(timeout);
        _check();
        socket = secured;
        _socket = secured;
        tls
          ..handshakeMs = _now - start
          ..alpn = secured.selectedProtocol
          ..certificate = secured.peerCertificate;
        hop.tlsMs = lap();
        final cert = tls.certificate;
        _event(
          hop,
          TraceLayer.tls,
          '←',
          '握手完成 · ALPN ${tls.alpn ?? '未协商'}'
              '${cert == null ? '' : ' · 证书 ${commonName(cert.subject)}'}（${ms(tls.handshakeMs!)}）',
        );
        if (tls.certificateError != null) {
          _event(hop, TraceLayer.error, '·', tls.certificateError!);
          if (!allowBadCertificate) {
            throw const HandshakeException('证书未通过系统校验，未发送 HTTP 请求');
          }
        }
      }

      hop.stage = '发送请求';
      final body = Uint8List.fromList(hop.request.bytes);
      final head = Uint8List.fromList(
        utf8.encode(hop.request.wireHeaders(body.length)),
      );
      hop
        ..requestHead = head
        ..requestBody = body;
      socket.add(head);
      if (body.isNotEmpty) socket.add(body);
      await socket.flush().timeout(timeout);
      hop.sentMs = lap();
      final path = uri.path.isEmpty ? '/' : uri.path;
      _event(
        hop,
        TraceLayer.http,
        '→',
        '${hop.request.method} $path${uri.hasQuery ? '?${uri.query}' : ''} HTTP/1.1'
            '${body.isEmpty ? '' : ' · 正文 ${body.length} B'}',
        bytes: head.length + body.length,
        data: [...head, ...body],
      );

      hop.stage = '等待响应';
      final parser = _ResponseParser(
        hop,
        hop.pinned == null ? maxBody : min(maxBody, compareMaxBody),
      );
      var complete = false;
      await for (final chunk in socket.timeout(timeout)) {
        _check();
        final at = lap();
        hop.wireBytes += chunk.length;
        if (hop.firstByteMs == null) {
          hop
            ..firstByteMs = at
            ..stage = '接收响应';
        }
        final hadHead = hop.statusLine != null;
        complete = parser.add(chunk);
        if (!hadHead && hop.statusLine != null) hop.headersMs = at;
        _event(
          hop,
          TraceLayer.http,
          '←',
          !hadHead && hop.statusLine != null
              ? '${hop.statusLine} · 响应头 ${hop.headerBytes} B'
              : hop.statusLine == null
              ? '响应数据 ${chunk.length} B（响应头未结束）'
              : '响应正文 ${chunk.length} B',
          bytes: chunk.length,
          data: chunk,
        );
        if (complete) break;
      }
      if (!complete) {
        hop.closedByServer = true;
        parser.finishOnClose();
      }
      hop
        ..body = parser.body
        ..totalMs = lap()
        ..stage = hop.capped ? '达到读取上限' : '完成';
      _event(
        hop,
        TraceLayer.tcp,
        '·',
        hop.closedByServer ? '服务器关闭连接（FIN）' : '读取完成，本机关闭连接',
      );
    } on _Stopped {
      hop.error = '已停止';
    } catch (e) {
      hop.error = describeError(e);
      if (!_cancelled) {
        _event(hop, TraceLayer.error, '·', '${hop.stage}失败：${hop.error}');
      } else {
        hop.error = '已停止';
      }
    } finally {
      _socket?.destroy();
      _socket = null;
      hop.totalMs ??= lap();
    }
    if (detail != null && !_cancelled) await detail;
    if (_cancelled) return;
    hop.cdn = CdnDetector.detect(hop.headers, cnames: hop.dns.cnames);
    if (hop.cdn!.vendor != null) {
      _event(hop, TraceLayer.info, '·', '识别到 ${hop.cdn!.summary}');
    }
    if (tlsProbe && hop.secure && hop.remoteAddress != null && !_cancelled) {
      // 额外的 TLS 探测不计入追踪耗时。
      _clock.stop();
      try {
        await _probeTls(hop);
      } finally {
        _clock.start();
      }
    }
  }

  Future<void> _dnsDetail(ChainHop hop) async {
    final host = hop.uri.host;
    try {
      _servers ??= dnsServer != null
          ? [dnsServer!]
          : await NetSystem.dnsServers(
              processes: _dnsCommands,
              timeout: timeout,
            );
      if (_cancelled) return;
      final server =
          _servers!
              .where(
                (s) =>
                    InternetAddress.tryParse(s)?.type ==
                    InternetAddressType.IPv4,
              )
              .firstOrNull ??
          _servers!
              .where((s) => InternetAddress.tryParse(s) != null)
              .firstOrNull;
      if (server == null) {
        hop.dns.queryError = '未找到可直接查询的 DNS 服务器';
        return;
      }
      hop.dns.server = server;
      _event(hop, TraceLayer.dns, '→', '查询 A / AAAA $host → DNS $server');
      final start = _now;
      // 分别保存两种记录的结果，单侧超时也保留另一侧已经收到的响应。
      Future<DnsResponse?> query(DnsType type) async {
        try {
          final response = await _extra(
            (a) => DnsClient.query(
              host,
              type,
              server,
              timeout: timeout,
              attempt: a,
            ),
          );
          hop.dns.results.add('${type.label} · ${response.rcodeLabel}');
          return response;
        } catch (error) {
          hop.dns.results.add('${type.label} 查询失败 · ${describeError(error)}');
          return null;
        }
      }

      final results = await Future.wait([
        query(DnsType.a),
        query(DnsType.aaaa),
      ]);
      hop.dns.queryMs = _now - start;
      for (final r in results.nonNulls) {
        for (final record in r.answers) {
          if (record.type == DnsType.cname.code &&
              !hop.dns.cnames.contains(record.data)) {
            hop.dns.cnames.add(record.data);
          }
          if (record.type == DnsType.cname.code ||
              record.type == DnsType.a.code ||
              record.type == DnsType.aaaa.code) {
            if (!hop.dns.records.any(
              (x) => x.type == record.type && x.data == record.data,
            )) {
              hop.dns.records.add(record);
            }
          }
        }
      }
      hop.dns.results.sort();
      final chain = hop.dns.cnames.isEmpty
          ? ''
          : 'CNAME ${[host, ...hop.dns.cnames].join(' → ')}；';
      final ips = hop.dns.records
          .where((r) => r.type != DnsType.cname.code)
          .map((r) => '${r.data}（TTL ${r.ttl}s）')
          .join('、');
      _event(
        hop,
        TraceLayer.dns,
        '←',
        '${hop.dns.results.join('，')} · $chain${ips.isEmpty ? '无可用地址记录' : ips}（${hop.dns.queryMs!.toStringAsFixed(1)} ms）',
      );
    } catch (e) {
      hop.dns.queryError = describeError(e);
      _event(
        hop,
        TraceLayer.dns,
        '·',
        '直接查询 DNS 失败：${hop.dns.queryError}（不影响系统解析）',
      );
    }
  }

  Future<void> _probeTls(ChainHop hop) async {
    final tls = hop.tls ??= TraceTls();
    final address = InternetAddress(hop.remoteAddress!);
    final host = hop.uri.host;
    try {
      final results = await Future.wait([
        _extra(
          (a) => TlsHelloProbe.run(
            host,
            address,
            hop.port,
            timeout: timeout,
            attempt: a,
          ),
        ),
        _extra(
          (a) => TlsHelloProbe.alpn(
            host,
            address,
            hop.port,
            timeout: timeout,
            attempt: a,
          ),
        ).then<String?>((v) => v, onError: (_) => null),
      ]);
      tls
        ..hello = results[0] as TlsHello
        ..serverAlpn = results[1] as String?;
      final hello = tls.hello!;
      _event(
        hop,
        TraceLayer.tls,
        '·',
        hello.alert ??
            'TLS 参数探测（额外握手）：${hello.version} · ${hello.cipher}'
                '${hello.retry ? ' · 服务器要求换密钥组（HelloRetryRequest）' : ''}'
                ' · ${tls.serverAlpn == 'h2' ? '服务器支持 HTTP/2' : '服务器未选择 HTTP/2'}',
      );
    } catch (e) {
      tls.probeError = describeError(e);
      _event(hop, TraceLayer.tls, '·', 'TLS 参数探测失败：${tls.probeError}');
    }
  }

  static const _sensitive = {'authorization', 'cookie'};

  ProbeRequest? _next(ChainHop hop) {
    if (!followRedirects) return null;
    final code = hop.status;
    if (code == null || ![301, 302, 303, 307, 308].contains(code)) return null;
    final location = hop.header('location')?.trim();
    if (location == null || location.isEmpty) {
      trace.stopped = '重定向缺少 Location';
      return null;
    }
    final Uri next;
    try {
      next = hop.uri.resolve(location).removeFragment();
    } on FormatException {
      trace.stopped = 'Location 不是有效地址：$location';
      return null;
    }
    hop.redirect = next;
    if (!['http', 'https'].contains(next.scheme) ||
        next.host.isEmpty ||
        next.userInfo.isNotEmpty) {
      trace.stopped = '不支持的跳转目标：$next';
      return null;
    }
    final cross = next.origin != hop.uri.origin;
    if (cross && !crossOrigin) {
      trace.stopped = '跳转到其他源 ${next.origin}，已按设置停止';
      return null;
    }
    var method = hop.request.method;
    var body = hop.request.body;
    if (code == 303 && method != 'HEAD' ||
        (code == 301 || code == 302) && method == 'POST') {
      method = 'GET';
      body = '';
    }
    if (trace.hops.any((h) => h.uri == next && h.request.method == method)) {
      trace.stopped = '检测到循环跳转，已停止';
      return null;
    }
    if (trace.hops.length > maxRedirects) {
      trace.stopped = '已达到 $maxRedirects 次跳转上限';
      return null;
    }
    final kept = hop.request.headers
        .where((h) => !cross || !_sensitive.contains(h.name.toLowerCase()))
        .where(
          (h) =>
              method == hop.request.method ||
              h.name.toLowerCase() != 'content-type',
        )
        .toList();
    final headers = kept.map((h) => '${h.name}: ${h.value}').join('\n');
    final dropped = hop.request.headers.length - kept.length;
    final notes = [
      '$code 跳转到 $next',
      if (cross) '跨源',
      if (hop.uri.scheme == 'https' && next.scheme == 'http')
        '从 HTTPS 降级为 HTTP',
      if (method != hop.request.method) '方法改为 $method',
      if (dropped > 0)
        '已移除 $dropped 个请求头（跨源不发送认证和 Cookie，改为 GET 时去掉 Content-Type）',
    ];
    _event(hop, TraceLayer.info, '·', notes.join(' · '));
    try {
      return ProbeRequest(
        next.toString(),
        method: method,
        headers: headers,
        body: body,
      );
    } on FormatException catch (e) {
      trace.stopped = '无法构造跳转请求：${e.message}';
      return null;
    }
  }

  /// 二期：对链路中每个服务器地址追踪网络节点并查询归属地。
  Future<void> traceRoutes({
    bool tcp = true,
    bool online = false,
    RouteProbeOptions options = const RouteProbeOptions(),
  }) async {
    if (_cancelled) return;
    trace.routes.addAll(trace.routeTargets(tcp: tcp));
    _routes = NetProcesses();
    await Future.wait([
      for (final route in trace.routes.values) _traceOne(route, options),
    ]);
    if (online && !_cancelled) {
      final all = {
        for (final r in trace.routes.values)
          for (final h in r.hops) ?h.address,
      };
      try {
        final found = await IpGeoLookup.online(all);
        for (final route in trace.routes.values) {
          for (final (i, node) in route.hops.indexed) {
            final geo = node.geo;
            if (geo == null || node.address == null) continue;
            route.hops[i] = RouteNode(
              node.hop,
              node.address,
              node.minMs,
              IpGeoLookup.merge(geo, found[node.address]),
              notice: node.notice,
              probe: node.probe,
            );
          }
        }
      } catch (e) {
        for (final route in trace.routes.values) {
          route.error ??= '在线位置查询失败：${describeError(e)}';
        }
      }
    }
    onUpdate?.call();
  }

  Future<void> _traceOne(ServerRoute route, RouteProbeOptions options) async {
    route.probeOptions = options;
    onUpdate?.call();
    try {
      await for (final hop in NetSystem.traceroute(
        route.address,
        tcpPort: route.tcp ? route.port : null,
        options: options,
        processes: _routes,
      )) {
        if (_cancelled) break;
        final geo = hop.address == null
            ? null
            : await IpGeoLookup.offline(hop.address!);
        route.hops.add(
          RouteNode(
            hop.hop,
            hop.address,
            hop.times.isEmpty ? null : hop.times.reduce(min),
            geo,
            notice: hop.notice,
            probe: hop,
          ),
        );
        onUpdate?.call();
        if (route.reached) break;
      }
      // 尾部无响应是判断最后可见范围的证据，保留每一跳。
    } catch (e) {
      if (!_cancelled) route.error = describeError(e);
    } finally {
      route.stopped = _cancelled && !route.reached;
      route.running = false;
      onUpdate?.call();
    }
  }
}

/// 解析 HTTP/1.1 响应：中间响应、Content-Length、chunked 和以关闭为结束的正文。
class _ResponseParser {
  _ResponseParser(this.hop, this.maxBody);

  final ChainHop hop;
  final int maxBody;
  final _head = BytesBuilder(copy: false);
  final _body = BytesBuilder(copy: false);
  _Chunked? _chunked;
  int? _length;
  bool _noBody = false;
  bool _headDone = false;

  Uint8List get body => _body.toBytes();

  /// 返回 true 表示响应已完整。
  bool add(List<int> chunk) {
    List<int> rest = chunk;
    if (!_headDone) {
      _head.add(chunk);
      while (true) {
        final bytes = _head.toBytes();
        final end = _indexOf(bytes, const [13, 10, 13, 10]);
        if (hop.headerBytes + (end < 0 ? bytes.length : end + 4) > 65536) {
          throw const FormatException('响应头超过 64 KiB');
        }
        if (end < 0) return false;
        hop.headerBytes += end + 4;
        final lines = latin1.decode(bytes.sublist(0, end)).split('\r\n');
        rest = bytes.sublist(end + 4);
        _head.clear();
        final code = int.tryParse(
          lines.first.split(' ').elementAtOrNull(1) ?? '',
        );
        if (code != null && code >= 100 && code < 200 && code != 101) {
          hop.interim.add(lines.first);
          _head.add(rest);
          continue;
        }
        hop
          ..statusLine = lines.first
          ..status = code;
        for (final line in lines.skip(1)) {
          final colon = line.indexOf(':');
          if (colon > 0) {
            hop.headers.add((
              line.substring(0, colon).trim(),
              line.substring(colon + 1).trim(),
            ));
          }
        }
        _headDone = true;
        _noBody =
            hop.request.method == 'HEAD' ||
            code == 204 ||
            code == 304 ||
            code == 101;
        final transfer = hop.header('transfer-encoding')?.toLowerCase();
        if (transfer != null && transfer.trim().endsWith('chunked')) {
          _chunked = _Chunked();
        } else if (transfer == null) {
          _length = int.tryParse(hop.header('content-length') ?? '');
        }
        break;
      }
    }
    if (_noBody) return true;
    final data = _chunked?.add(rest) ?? rest;
    final room = maxBody - _body.length;
    if (data.length > room) {
      _body.add(data.sublist(0, room));
      hop.capped = true;
      return true;
    }
    _body.add(data);
    if (_chunked != null) return _chunked!.done;
    if (_length != null) return _body.length >= _length!;
    return false;
  }

  void finishOnClose() {
    if (!_headDone) throw const HttpException('连接关闭，未收到完整的 HTTP 响应头');
    if (_noBody || hop.capped) return;
    if (_chunked != null && !_chunked!.done) {
      throw const HttpException('分块响应体提前中断');
    }
    if (_length != null && _body.length < _length!) {
      throw HttpException('响应体提前中断：收到 ${_body.length} / $_length 字节');
    }
  }

  static int _indexOf(Uint8List data, List<int> pattern) {
    outer:
    for (var i = 0; i <= data.length - pattern.length; i++) {
      for (var j = 0; j < pattern.length; j++) {
        if (data[i + j] != pattern[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}

class _Chunked {
  final _raw = <int>[];
  var _pos = 0;

  /// null：读取长度行；>0：读取数据；0：等待数据后的 CRLF。
  int? _left;
  bool _trailers = false;
  bool done = false;

  List<int> add(List<int> chunk) {
    _raw.addAll(chunk);
    final out = <int>[];
    while (!done) {
      if (_left == null) {
        var nl = -1;
        for (var i = _pos; i + 1 < _raw.length; i++) {
          if (_raw[i] == 13 && _raw[i + 1] == 10) {
            nl = i;
            break;
          }
        }
        if (nl < 0) break;
        final line = latin1.decode(_raw.sublist(_pos, nl));
        _pos = nl + 2;
        if (_trailers) {
          if (line.isEmpty) done = true;
          continue;
        }
        final size = int.tryParse(line.split(';').first.trim(), radix: 16);
        if (size == null || size < 0) throw const HttpException('无效的分块长度');
        if (size == 0) {
          _trailers = true;
        } else {
          _left = size;
        }
      } else if (_left! > 0) {
        final take = min(_left!, _raw.length - _pos);
        if (take == 0) break;
        out.addAll(_raw.sublist(_pos, _pos + take));
        _pos += take;
        _left = _left! - take;
      } else {
        if (_raw.length - _pos < 2) break;
        _pos += 2;
        _left = null;
      }
    }
    if (_pos > 65536) {
      _raw.removeRange(0, _pos);
      _pos = 0;
    }
    return out;
  }
}

String describeError(Object e) => switch (e) {
  TimeoutException() => '超时',
  SocketException(:final message, :final osError) => [
    if (message.isNotEmpty) message,
    if (osError != null) osError.message,
  ].join('：'),
  HandshakeException(:final message) => 'TLS 握手失败：$message',
  HttpException(:final message) => message,
  FormatException(:final message) => message,
  _ => '$e',
};

String commonName(String subject) =>
    RegExp(r'CN=([^,/]+)').firstMatch(subject)?.group(1)?.trim() ?? subject;

String? proxyEnvironment(Map<String, String> env, {String? scheme}) {
  for (final key in const [
    'HTTPS_PROXY',
    'https_proxy',
    'HTTP_PROXY',
    'http_proxy',
    'ALL_PROXY',
    'all_proxy',
  ]) {
    if (scheme != null &&
        !key.toLowerCase().startsWith('${scheme}_') &&
        key.toLowerCase() != 'all_proxy') {
      continue;
    }
    final value = env[key];
    if (value != null && value.isNotEmpty) return '环境变量 $key=$value';
  }
  return null;
}

/// 请求追踪只提示代理。连接对比需用户主动选择才使用代理。
Future<String?> systemProxy({String? scheme}) async {
  final value = proxyEnvironment(Platform.environment, scheme: scheme);
  if (value != null) return value;
  try {
    if (Platform.isMacOS) {
      final result = await Process.run('scutil', [
        '--proxy',
      ]).timeout(const Duration(seconds: 2));
      final text = result.stdout as String;
      String? v(String key) =>
          RegExp('$key : (\\S+)').firstMatch(text)?.group(1);
      final parts = [
        if (v('HTTPSEnable') == '1')
          'HTTPS ${v('HTTPSProxy')}:${v('HTTPSPort')}',
        if (v('HTTPEnable') == '1') 'HTTP ${v('HTTPProxy')}:${v('HTTPPort')}',
        if (v('SOCKSEnable') == '1')
          'SOCKS ${v('SOCKSProxy')}:${v('SOCKSPort')}',
        if (v('ProxyAutoConfigEnable') == '1')
          'PAC ${v('ProxyAutoConfigURLString')}',
      ];
      return parts.isEmpty ? null : '系统代理 ${parts.join('，')}';
    }
    if (Platform.isWindows) {
      final result = await Process.run('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
      ]).timeout(const Duration(seconds: 2));
      final text = result.stdout as String;
      String? v(String key) =>
          RegExp('$key\\s+REG_\\w+\\s+(.+)').firstMatch(text)?.group(1)?.trim();
      final parts = [
        if (v('ProxyEnable') == '0x1') '代理 ${v('ProxyServer')}',
        if (v('AutoConfigURL') case final pac?) 'PAC $pac',
      ];
      return parts.isEmpty ? null : '系统代理 ${parts.join('，')}';
    }
  } catch (_) {}
  return null;
}

/// HAR 1.2，可导入浏览器开发者工具或 Charles 查看。
String traceToHar(RequestTrace trace) {
  List<Map<String, String>> pairs(Iterable<(String, String)> items) => [
    for (final (k, v) in items) {'name': k, 'value': v},
  ];
  double t(double? end, double? start) =>
      end == null || start == null ? -1 : max(0, end - start);
  final entries = <Map<String, dynamic>>[];
  for (final hop in trace.allHops) {
    final req = hop.request;
    final head = utf8
        .decode(hop.requestHead, allowMalformed: true)
        .split('\r\n');
    final reqHeaders = [
      for (final line in head.skip(1))
        if (line.contains(':'))
          (
            line.substring(0, line.indexOf(':')),
            line.substring(line.indexOf(':') + 1).trim(),
          ),
    ];
    final decoded = hop.decodedBody;
    final mime = hop.header('content-type') ?? '';
    final textual = RegExp(
      r'text|json|xml|javascript|html|x-www-form',
      caseSensitive: false,
    ).hasMatch(mime);
    final statusParts = (hop.statusLine ?? '').split(' ');
    final connectEnd = hop.connectMs;
    entries.add({
      'startedDateTime': trace.startedAt
          .add(Duration(microseconds: (hop.startMs * 1000).round()))
          .toUtc()
          .toIso8601String(),
      'time': hop.totalMs ?? 0,
      'request': {
        'method': req.method,
        'url': req.uri.toString(),
        'httpVersion': 'HTTP/1.1',
        'cookies': <Object>[],
        'headers': pairs(reqHeaders),
        'queryString': pairs(
          req.uri.queryParametersAll.entries.expand(
            (e) => e.value.map((v) => (e.key, v)),
          ),
        ),
        'headersSize': hop.requestHead.length,
        'bodySize': hop.requestBody.length,
        if (hop.requestBody.isNotEmpty)
          'postData': {
            'mimeType':
                req.headers
                    .where((h) => h.name.toLowerCase() == 'content-type')
                    .firstOrNull
                    ?.value ??
                '',
            'text': utf8.decode(hop.requestBody, allowMalformed: true),
          },
      },
      'response': {
        'status': hop.status ?? 0,
        'statusText': statusParts.length > 2
            ? statusParts.sublist(2).join(' ')
            : '',
        'httpVersion': statusParts.firstOrNull ?? 'HTTP/1.1',
        'cookies': <Object>[],
        'headers': pairs(hop.headers),
        'content': {
          'size': decoded.bytes.length,
          'mimeType': mime,
          if (decoded.bytes.isNotEmpty)
            ...textual
                ? {'text': utf8.decode(decoded.bytes, allowMalformed: true)}
                : {'text': base64.encode(decoded.bytes), 'encoding': 'base64'},
        },
        'redirectURL': hop.redirect?.toString() ?? '',
        'headersSize': hop.headerBytes,
        'bodySize': hop.body.length,
        if (hop.error != null) '_error': hop.error,
      },
      'cache': <String, Object>{},
      'timings': {
        'blocked': -1,
        'dns': t(hop.dnsMs, 0),
        'connect': t(connectEnd, hop.dnsMs),
        'ssl': hop.secure ? t(hop.tlsMs, connectEnd) : -1,
        'send': t(hop.sentMs, hop.tlsMs ?? connectEnd),
        'wait': t(hop.firstByteMs, hop.sentMs),
        'receive': t(hop.totalMs, hop.firstByteMs),
      },
      if (hop.remoteAddress != null) 'serverIPAddress': hop.remoteAddress,
      if (hop.local != null) 'connection': hop.local,
      if (hop.pinned != null) 'comment': '多 IP 对比：直连 ${hop.pinned}',
    });
  }
  return const JsonEncoder.withIndent('  ').convert({
    'log': {
      'version': '1.2',
      'creator': {'name': 'FlutterAppConsole 请求链路追踪', 'version': '1.0'},
      'pages': <Object>[],
      'entries': entries,
    },
  });
}

/// 纯文本报告，便于粘贴到工单。
String traceReport(RequestTrace trace) {
  String ms(double? v) => v == null ? '—' : '${v.toStringAsFixed(1)} ms';
  final b = StringBuffer()
    ..writeln('请求链路追踪：${trace.request.method} ${trace.request.uri}')
    ..writeln('开始时间：${trace.startedAt}')
    ..writeln('总耗时：${ms(trace.totalMs)} · ${trace.hops.length} 个请求');
  if (trace.proxy != null) b.writeln('注意：检测到${trace.proxy}，本工具直连目标，未经过代理');
  if (trace.stopped != null) b.writeln('跳转结束原因：${trace.stopped}');
  for (final hop in trace.hops) {
    b
      ..writeln()
      ..writeln('[${hop.index + 1}] ${hop.request.method} ${hop.uri}')
      ..writeln('  结果：${hop.error ?? hop.statusLine ?? '—'}');
    if (hop.dns.systemAddresses.isNotEmpty) {
      b.writeln(
        '  DNS：${hop.dns.systemAddresses.join('、')}（${ms(hop.dnsMs)}）'
        '${hop.dns.cnames.isEmpty ? '' : ' · CNAME ${hop.dns.cnames.join(' → ')}'}',
      );
    }
    for (final c in hop.connects) {
      b.writeln(
        '  TCP：${c.address} ${c.error == null ? '已连接' : '失败 ${c.error}'}（${ms(c.ms)}）',
      );
    }
    if (hop.tls case final tls?) {
      b.writeln(
        '  TLS：${ms(tls.handshakeMs)} · ALPN ${tls.alpn ?? '—'}'
        '${tls.hello?.version == null ? '' : ' · ${tls.hello!.version} · ${tls.hello!.cipher}'}'
        '${tls.certificate == null ? '' : ' · 证书 ${commonName(tls.certificate!.subject)}，签发者 ${commonName(tls.certificate!.issuer)}，到期 ${tls.certificate!.endValidity}'}'
        '${tls.certificateError == null ? '' : ' · ${tls.certificateError}'}',
      );
    }
    b.writeln(
      '  阶段：DNS ${ms(hop.dnsMs)} · 连接 ${ms(hop.connectMs)} · TLS ${ms(hop.tlsMs)}'
      ' · 发送 ${ms(hop.sentMs)} · 首字节 ${ms(hop.firstByteMs)} · 完成 ${ms(hop.totalMs)}（均为本请求内累计）',
    );
    if (hop.cdn case final cdn? when !cdn.isEmpty) {
      b.writeln('  CDN / 代理：${cdn.summary}');
    }
    for (final d in hopDetails(hop, trace)) {
      b.writeln('  ${d.group} · ${d.label}：${d.value}');
    }
    for (final (k, v) in hop.headers) {
      b.writeln('    $k: $v');
    }
  }
  if (trace.compareNote != null) b.writeln('\n多 IP 对比：${trace.compareNote}');
  for (final index in {...trace.compareTargets.keys, ...trace.variants.keys}) {
    final list = trace.variants[index] ?? const <ChainHop>[];
    final targets = trace.compareTargets[index];
    final main = trace.hops[index];
    b
      ..writeln()
      ..writeln(
        '多 IP 对比 [${index + 1}] ${main.uri.host}（${targets?.length ?? list.length} 个地址）',
      )
      ..writeln('  ${compareSummary(main, list, trace)}');
    for (final v in list) {
      final geo = trace.serverGeo[v.pinned];
      b.writeln(
        '  ${v.pinned!.padRight(16)} ${v.error ?? v.statusLine ?? '—'} · 连接 ${ms(v.connects.lastOrNull?.ms)}'
        ' · TLS ${ms(v.tls?.handshakeMs)} · 首字节 ${ms(v.firstByteMs)} · 完成 ${ms(v.totalMs)}'
        '${v.cdn?.layers.firstOrNull?.pop == null ? '' : ' · 节点 ${v.cdn!.layers.first.pop}'}'
        '${geo == null || !geo.located ? '' : ' · ${geo.place} ${geo.isp}'}',
      );
      for (final d in accessDiagnosis(v, trace)) {
        b.writeln('    ${d.label}：${d.value}');
      }
    }
    if (targets != null) {
      for (final ip in targets.skip(list.length)) {
        b.writeln('  $ip · ${trace.compareStopped ? '未执行' : '等待中'}');
      }
    }
  }
  for (final h in trace.endpointsWithoutRoutes) {
    b.writeln(h.endpointRecord);
  }
  if (trace.routes.isNotEmpty) {
    b
      ..writeln()
      ..writeln('节点路径');
    for (final route in trace.routes.values) {
      b.writeln(
        '  → ${route.address}（${route.protocol}）：${route.observation}\n    ${route.analysis.summary}',
      );
      if (route.probeOptions != null) {
        b.writeln('    ${route.probeOptions!.label}');
      }
      for (final node in route.hops) {
        b.writeln(
          '    ${node.hop}  ${node.address ?? '*'}  ${ms(node.minMs)}  ${node.geo?.place ?? ''} ${node.geo?.isp ?? ''} ${route.nodeLabel(node)}',
        );
        if (node.probe != null) b.writeln('      ${node.probe!.detail}');
      }
      if (route.error != null) b.writeln('    ${route.error}');
      for (final h in route.endpoints(trace)) {
        b.writeln('    ${route.endpointRecord(h)}');
      }
    }
  }
  b
    ..writeln()
    ..writeln('事件（${trace.events.length} 条）');
  for (final e in trace.events) {
    b.writeln(
      '  ${e.ms.toStringAsFixed(1).padLeft(9)} ms  ${e.label}  ${e.layer.label.padRight(4)} ${e.direction} ${e.summary}',
    );
  }
  return b.toString();
}

typedef TraceDetail = ({
  String group,
  String label,
  String value,
  String? tone,
});

/// 正文摘要（解码后 SHA-256 前 12 位），用于对比不同地址返回的内容。
String? bodyDigest(ChainHop h) {
  if (h.statusLine == null || h.capped) return null;
  return sha256.convert(h.decodedBody.bytes).toString().substring(0, 12);
}

String _ms(double? v) => v == null ? '—' : '${v.toStringAsFixed(1)} ms';

String _bytes(int n) => n < 1024
    ? '$n B'
    : n < 1024 * 1024
    ? '${(n / 1024).toStringAsFixed(1)} KiB'
    : '${(n / 1024 / 1024).toStringAsFixed(2)} MiB';

/// 单个请求的网络细节：连接、时延分解、传输、HTTP、缓存与安全。
List<TraceDetail> hopDetails(ChainHop h, RequestTrace trace) {
  final out = accessDiagnosis(h, trace);
  final hasDiagnosis = out.isNotEmpty;
  void add(String group, String label, String? value, [String? tone]) {
    if (value == null || value.isEmpty) return;
    out.add((group: group, label: label, value: value, tone: tone));
  }

  const conn = '连接', time = '时延分解', io = '传输', http = 'HTTP';
  const cache = '缓存', sec = '安全';
  final address = h.remoteAddress;
  add(
    conn,
    '服务器',
    address == null ? null : '${h.remote} · ${h.isIpv6 ? 'IPv6' : 'IPv4'}',
  );
  if (trace.serverGeo[address] case final geo?) {
    add(
      conn,
      '服务器归属地',
      geo.scope != IpScope.public
          ? geo.scope.label
          : geo.located
          ? [geo.place, geo.isp, geo.asn].where((s) => s.isNotEmpty).join(' · ')
          : '未知（未安装离线 IP 库或无记录）',
    );
  }
  if (h.pinned != null) {
    add(conn, '地址来源', '多 IP 对比，直连 ${h.pinned}');
  } else if (h.dns.systemAddresses.length > 1 && address != null) {
    final i = h.dns.systemAddresses.indexOf(address);
    add(
      conn,
      '地址来源',
      '系统解析 ${h.dns.systemAddresses.length} 个地址，使用第 ${i + 1} 个',
    );
  }
  final failed = h.connects.where((c) => c.error != null).length;
  if (h.connects.length > 1 || failed > 0) {
    add(
      conn,
      '连接尝试',
      '${h.connects.length} 次，失败 $failed 次',
      failed > 0 ? 'warn' : null,
    );
  }
  add(conn, '本机', h.local);
  if (!hasDiagnosis) {
    for (final route in trace.routesFor(h)) {
      add(
        conn,
        '节点路径',
        '${route.address} · ${route.observationFor(h)}',
        route.reached || route.connectedTo(h) ? null : 'warn',
      );
    }
  }

  final rtt = h.connects.where((c) => c.error == null).lastOrNull?.ms;
  add(time, 'DNS 解析', h.pinned != null ? '跳过（直连）' : _ms(h.dnsMs));
  add(time, 'TCP 握手', rtt == null ? null : '${_ms(rtt)} · 约等于 1 个网络往返（RTT）');
  if (h.tls?.handshakeMs case final tls?) {
    final trips = rtt == null || rtt < 0.5 ? null : tls / rtt;
    add(
      time,
      'TLS 握手',
      '${_ms(tls)}${trips == null ? '' : ' · 约 ${trips.toStringAsFixed(1)} 个往返'}'
          '（TLS 1.3 约 1 个，TLS 1.2 约 2 个）',
      trips != null && trips > 3 ? 'warn' : null,
    );
  }
  final ready = h.tlsMs ?? h.connectMs;
  if (h.sentMs != null && ready != null) {
    add(time, '发送请求', _ms(h.sentMs! - ready));
  }
  if (h.firstByteMs != null && h.sentMs != null) {
    final wait = h.firstByteMs! - h.sentMs!;
    add(time, '等待首字节', _ms(wait));
    if (rtt != null) {
      final server = max(0.0, wait - rtt);
      add(
        time,
        '服务器处理（估算）',
        '${_ms(server)} · 等待首字节减去 1 个往返',
        server > 1000
            ? 'error'
            : server > 300
            ? 'warn'
            : null,
      );
    }
  }
  if (h.totalMs != null && h.firstByteMs != null) {
    add(time, '内容下载', _ms(h.totalMs! - h.firstByteMs!));
  }
  add(time, '本请求合计', _ms(h.totalMs));

  if (h.requestHead.isNotEmpty) {
    add(
      io,
      '请求大小',
      '${_bytes(h.requestHead.length + h.requestBody.length)}'
          '（请求头 ${_bytes(h.requestHead.length)}）',
    );
  }
  if (h.wireBytes > 0) {
    add(io, '响应线上', '${_bytes(h.wireBytes)}（响应头 ${_bytes(h.headerBytes)}）');
    final decoded = h.decodedBody;
    final encoding = h.header('content-encoding');
    add(
      io,
      '响应正文',
      '${_bytes(h.body.length)}'
          '${encoding == null ? '' : ' · $encoding'}'
          '${decoded.bytes.length != h.body.length && decoded.bytes.isNotEmpty ? ' · 解压后 ${_bytes(decoded.bytes.length)}，压缩率 ${(100 - h.body.length * 100 / decoded.bytes.length).toStringAsFixed(0)}%' : ''}'
          '${h.capped ? ' · 已达读取上限' : ''}',
    );
    final reads = trace.events
        .where(
          (e) =>
              e.label == h.label &&
              e.direction == '←' &&
              e.layer == TraceLayer.http,
        )
        .length;
    add(io, '分段到达', '$reads 次读取');
    final receive = (h.totalMs ?? 0) - (h.firstByteMs ?? 0);
    if (h.body.length >= 16 * 1024 && receive > 5) {
      add(
        io,
        '下载速度',
        '${_bytes((h.body.length * 1000 / receive).round())}/s'
            '（${(h.body.length * 8 / receive / 1000).toStringAsFixed(1)} Mbps）',
      );
    }
    add(io, '连接结束', h.closedByServer ? '服务器关闭连接' : '读取完成后本机关闭');
  }
  if (h.digest case final digest?) add(io, '正文摘要', 'SHA-256 $digest…');

  add(http, '状态', h.statusLine);
  for (final line in h.interim) {
    add(http, '中间响应', line);
  }
  if (h.statusLine != null) {
    final te = h.header('transfer-encoding');
    final cl = h.header('content-length');
    add(
      http,
      '长度方式',
      te != null
          ? '分块传输（$te）'
          : cl != null
          ? 'Content-Length $cl'
          : '读到连接关闭为止',
    );
  }
  add(http, '内容类型', h.header('content-type'));
  add(
    http,
    '服务器软件',
    [?h.header('server'), ?h.header('x-powered-by')].join(' · '),
  );
  add(http, '代理链', h.header('via'));
  if (h.tls?.serverAlpn != null) {
    add(http, 'HTTP/2', h.tls!.serverAlpn == 'h2' ? '支持（浏览器通常使用 h2）' : '不支持');
  }
  final altSvc = h.header('alt-svc');
  if (altSvc != null) {
    add(
      http,
      'HTTP/3',
      altSvc.contains('h3') ? '服务器宣告支持（Alt-Svc: $altSvc）' : 'Alt-Svc: $altSvc',
    );
  }
  if (h.redirect != null) add(http, '跳转到', h.redirect.toString());

  add(cache, 'Cache-Control', h.header('cache-control'));
  add(
    cache,
    '已缓存时长',
    h.header('age') == null ? null : '${h.header('age')} 秒（Age）',
  );
  add(cache, 'ETag', h.header('etag'));
  add(cache, 'Last-Modified', h.header('last-modified'));
  add(cache, 'Expires', h.header('expires'));
  add(cache, 'Vary', h.header('vary'));
  final hits = [
    for (final l in h.cdn?.layers ?? const <CdnLayer>[])
      if (l.cache != null) '${l.name} ${l.cache}',
  ];
  add(
    cache,
    'CDN 缓存',
    hits.join('，'),
    hits.any((s) => s.contains('MISS')) ? 'warn' : null,
  );

  if (!h.secure && h.statusLine != null) {
    add(sec, '传输', '明文 HTTP，内容可被沿途查看或篡改', 'warn');
  }
  if (h.tls case final tls?) {
    if (tls.hello?.version case final v?) {
      add(
        sec,
        'TLS',
        '$v · ${tls.hello!.cipher}',
        v == 'TLS 1.3' || v == 'TLS 1.2' ? null : 'error',
      );
    }
    add(
      sec,
      '证书校验',
      tls.certificateError ?? '通过系统校验',
      tls.certificateError == null ? 'ok' : 'error',
    );
    if (tls.certificate case final cert?) {
      final days = cert.endValidity.difference(DateTime.now()).inDays;
      add(
        sec,
        '证书',
        '${commonName(cert.subject)} · 签发者 ${commonName(cert.issuer)} · 剩余 $days 天',
        days < 0
            ? 'error'
            : days < 30
            ? 'warn'
            : null,
      );
    }
  }
  if (h.secure && h.statusLine != null) {
    final hsts = h.header('strict-transport-security');
    final age = int.tryParse(
      RegExp(r'max-age=(\d+)').firstMatch(hsts ?? '')?.group(1) ?? '',
    );
    add(
      sec,
      'HSTS',
      hsts == null
          ? '未设置'
          : '${age == null ? hsts : '${age ~/ 86400} 天'}'
                '${hsts.toLowerCase().contains('includesubdomains') ? ' · 含子域名' : ''}'
                '${hsts.toLowerCase().contains('preload') ? ' · preload' : ''}',
      hsts == null ? 'warn' : null,
    );
  }
  final cookies = [
    for (final (k, v) in h.headers)
      if (k.toLowerCase() == 'set-cookie') v.toLowerCase(),
  ];
  if (cookies.isNotEmpty) {
    final insecure = cookies.where((c) => !c.contains('secure')).length;
    final script = cookies.where((c) => !c.contains('httponly')).length;
    add(
      sec,
      'Set-Cookie',
      '${cookies.length} 个${h.secure && insecure > 0 ? ' · $insecure 个未设 Secure' : ''}'
          '${script > 0 ? ' · $script 个未设 HttpOnly（脚本可读）' : ''}',
      h.secure && insecure > 0 ? 'warn' : null,
    );
  }
  final headersSet = [
    if (h.header('content-security-policy') != null) 'CSP',
    if (h.header('x-frame-options') != null) 'X-Frame-Options',
    if (h.header('x-content-type-options') != null) 'X-Content-Type-Options',
    if (h.header('referrer-policy') != null) 'Referrer-Policy',
  ];
  if (h.statusLine != null) {
    add(sec, '安全响应头', headersSet.isEmpty ? '均未设置' : headersSet.join('、'));
  }
  return out;
}

/// 多 IP 对比的一句话结论。
String compareSummary(ChainHop main, List<ChainHop> list, RequestTrace trace) {
  final targets = trace.compareTargets[main.index]?.length ?? list.length;
  final pending = targets - list.length;
  final running = list
      .where((v) => v.totalMs == null && v.error == null)
      .length;
  final stopped = list.where((v) => v.wasStopped).length;
  final failed = list.where((v) => v.error != null && !v.wasStopped).length;
  final responses = list.where((v) => v.hasResponse).toList();
  final httpErrors = responses.where((v) => !v.comparable).length;
  final ok = responses.where((v) => v.comparable).toList()
    ..sort((a, b) => a.totalMs!.compareTo(b.totalMs!));
  final parts = <String>[
    if (pending > 0) '$pending 个${trace.compareStopped ? '未执行' : '等待中'}',
    if (running > 0) '$running 个请求中',
    if (stopped > 0) '$stopped 个已停止',
    if (failed > 0) '$failed 个请求失败',
    if (httpErrors > 0) '$httpErrors 个 HTTP 错误',
  ];
  if (ok.length > 1) {
    final fast = ok.first, slow = ok.last;
    final ratio = fast.totalMs! > 0
        ? '，约为最快的 ${(slow.totalMs! / fast.totalMs!).toStringAsFixed(1)} 倍'
        : '';
    parts.add(
      '最快 ${fast.pinned}（${_ms(fast.totalMs)}，首字节 ${_ms(fast.firstByteMs)}）',
    );
    parts.add('最慢 ${slow.pinned}（${_ms(slow.totalMs)}$ratio）');
  }
  final statuses = {for (final v in responses) v.status};
  if (responses.length > 1) {
    parts.add(
      statuses.length == 1
          ? '状态码一致 ${statuses.first}'
          : '状态码不一致：${statuses.join('、')}',
    );
  } else if (responses.isNotEmpty) {
    parts.add('1 个已响应 HTTP ${statuses.first}');
  }
  final certs = {
    for (final v in ok)
      if (v.tls?.certificate case final c?) c.sha1.join(','),
  };
  if (certs.length > 1) parts.add('证书不一致（${certs.length} 种）');
  final pops = {for (final v in ok) ?v.cdn?.layers.firstOrNull?.pop};
  if (pops.isNotEmpty) parts.add('CDN 节点：${pops.join('、')}');
  final digests = {for (final v in ok) ?v.digest};
  if (digests.length > 1) {
    parts.add('正文不完全相同（动态页面每次内容不同属正常）');
  } else if (digests.length == 1 &&
      ok.length > 1 &&
      ok.every((v) => v.digest != null)) {
    parts.add('正文一致');
  }
  return parts.join('；');
}

/// 多次追踪中的一轮。完成后计算摘要，较早轮次可丢弃 [trace] 只保留摘要。
class TraceRound {
  TraceRound(this.index, this.startedAt, this.trace);
  final int index;
  final DateTime startedAt;
  RequestTrace? trace;

  bool done = false;
  int requests = 0;
  int? status;
  String? error, stopped, address, pop;
  double? totalMs;

  /// 跳转链各请求同一阶段的耗时之和。
  final phases = <String, double>{};

  static const phaseNames = ['DNS', '连接', 'TLS', '发送', '等待首字节', '接收'];

  bool get ok =>
      done &&
      error == null &&
      stopped == null &&
      (status ?? 0) > 0 &&
      status! < 400;

  void finish() {
    final t = trace!;
    done = true;
    requests = t.hops.length;
    final last = t.last;
    status = last?.status;
    error = last?.error ?? (t.hops.isEmpty ? '未发出请求' : null);
    stopped = t.stopped;
    address = last?.remoteAddress;
    pop = last?.cdn?.layers.firstOrNull?.pop ?? last?.cdn?.vendor;
    totalMs = t.totalMs;
    phases.clear();
    for (final h in t.hops) {
      for (final (name, start, end) in h.measuredPhases) {
        phases[name] = (phases[name] ?? 0) + (end - start);
      }
    }
  }

  String get statusText => !done
      ? '进行中'
      : error != null
      ? '失败'
      : status?.toString() ?? '—';
}

/// 只有首轮带有节点路径。清理旧摘要时保留它和用户正在查看的轮次。
class TraceRoundLog {
  static const limit = 5000;
  final rows = <TraceRound>[];
  int _evicted = 0, _evictedOk = 0;
  int get count => _evicted + rows.length;
  int get successes => _evictedOk + rows.where((r) => r.ok).length;

  void add(TraceRound round, {TraceRound? viewing}) {
    rows.add(round);
    if (rows.length > limit) {
      final removed = rows.removeAt(identical(rows[1], viewing) ? 2 : 1);
      _evicted++;
      if (removed.ok) _evictedOk++;
    }
  }

  List<String> summary() => [
    if (_evicted > 0)
      '累计 $count 轮 · 成功 $successes 轮。以下统计基于保留的 ${rows.length} 轮记录。',
    ...roundsSummary(rows),
  ];

  void clear() {
    rows.clear();
    _evicted = 0;
    _evictedOk = 0;
  }
}

double? _percentile(List<double> sorted, double p) => sorted.isEmpty
    ? null
    : sorted[((sorted.length * p).ceil() - 1).clamp(0, sorted.length - 1)];

String _counts(Iterable<String> values) {
  final counts = <String, int>{};
  for (final v in values) {
    counts[v] = (counts[v] ?? 0) + 1;
  }
  final sorted = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return sorted.map((e) => '${e.key} × ${e.value}').join('，');
}

/// 多次追踪的统计，每行一项。只统计已完成的轮次。
List<String> roundsSummary(List<TraceRound> rounds) {
  final done = [
    for (final r in rounds)
      if (r.done) r,
  ];
  if (done.isEmpty) return const ['暂无完成的轮次'];
  final ok = done.where((r) => r.ok).length;
  final totals = [
    for (final r in done)
      if (r.error == null) ?r.totalMs,
  ]..sort();
  final lines = <String>[
    '完成 ${done.length} 轮，成功 $ok 轮（${(ok * 100 / done.length).toStringAsFixed(1)}%）'
        '${done.length > ok ? '，失败或异常 ${done.length - ok} 轮' : ''}',
  ];
  if (totals.isNotEmpty) {
    final avg = totals.reduce((a, b) => a + b) / totals.length;
    final sd = sqrt(
      totals.map((v) => (v - avg) * (v - avg)).reduce((a, b) => a + b) /
          totals.length,
    );
    lines.add(
      '合计耗时 最低 ${_ms(totals.first)} · 平均 ${_ms(avg)} · '
      'P95 ${_ms(_percentile(totals, 0.95))} · 最高 ${_ms(totals.last)} · 标准差 ${_ms(sd)}',
    );
    final phaseAvg = <String>[
      for (final name in TraceRound.phaseNames)
        if ([
              for (final r in done)
                if (r.error == null) ?r.phases[name],
            ]
            case final values when values.isNotEmpty)
          '$name ${_ms(values.reduce((a, b) => a + b) / values.length)}',
    ];
    if (phaseAvg.isNotEmpty) lines.add('各阶段平均 ${phaseAvg.join(' · ')}');
    final slowest = done
        .where((r) => r.totalMs != null && r.error == null)
        .reduce((a, b) => a.totalMs! >= b.totalMs! ? a : b);
    if (totals.length > 1 && slowest.phases.isNotEmpty) {
      final phase = slowest.phases.entries.reduce(
        (a, b) => a.value >= b.value ? a : b,
      );
      lines.add(
        '最慢第 ${slowest.index + 1} 轮 ${_ms(slowest.totalMs)}，主要耗在${phase.key}（${_ms(phase.value)}）',
      );
    }
  }
  final statuses = [for (final r in done) r.statusText];
  if (statuses.toSet().length > 1 || statuses.first != '200') {
    lines.add('状态 ${_counts(statuses)}');
  }
  final addresses = [for (final r in done) ?r.address];
  if (addresses.isNotEmpty) {
    lines.add(
      addresses.toSet().length == 1
          ? '服务器地址始终为 ${addresses.first}'
          : '服务器地址变化 ${addresses.toSet().length} 种：${_counts(addresses)}',
    );
  }
  final pops = [for (final r in done) ?r.pop];
  if (pops.toSet().length > 1) lines.add('CDN 节点 ${_counts(pops)}');
  final errors = [for (final r in done) ?r.error];
  if (errors.isNotEmpty) lines.add('错误 ${_counts(errors)}');
  final requests = {for (final r in done) r.requests};
  if (requests.length > 1) {
    lines.add('跳转链长度不一致：${requests.join('、')} 个请求');
  }
  return lines;
}

/// 每轮一行的制表符分隔文本，便于粘贴到表格软件。
String roundsTsv(List<TraceRound> rounds) => [
  [
    '轮次',
    '开始时间',
    '状态',
    '地址',
    '请求数',
    ...TraceRound.phaseNames,
    '合计',
    '说明',
  ].join('\t'),
  for (final r in rounds)
    [
      '${r.index + 1}',
      r.startedAt.toLocal().toIso8601String().substring(0, 23),
      r.statusText,
      r.address ?? '',
      '${r.requests}',
      for (final name in TraceRound.phaseNames)
        r.phases[name]?.toStringAsFixed(1) ?? '',
      r.totalMs?.toStringAsFixed(1) ?? '',
      [?r.error, ?r.stopped, ?r.pop].join('；'),
    ].join('\t'),
].join('\n');
