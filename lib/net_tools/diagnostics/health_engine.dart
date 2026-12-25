import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../core/net_probes.dart';
import '../core/net_system.dart';
import '../core/probe_attempt.dart';
import '../http/http_chain.dart';
import '../trace/req_trace.dart';

List<Uri> parseTargets(String input) {
  final targets = <Uri>{};
  for (final line in const LineSplitter().convert(input)) {
    final text = line.trim();
    if (text.isEmpty) continue;
    final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.host.startsWith('-') ||
        RegExp(r'[\s/\\]').hasMatch(uri.host) ||
        uri.hasFragment ||
        !['http', 'https', 'ping', 'tcp', 'ws', 'wss'].contains(uri.scheme) ||
        (uri.scheme == 'tcp' && !uri.hasPort) ||
        (uri.scheme == 'ping' && uri.hasPort) ||
        (uri.hasPort && (uri.port < 1 || uri.port > 65535)) ||
        (['ping', 'tcp'].contains(uri.scheme) &&
            (uri.path.isNotEmpty || uri.hasQuery))) {
      throw FormatException('请检查第 ${targets.length + 1} 个地址和端口');
    }
    if (!targets.add(uri)) throw const FormatException('目标重复，请检查列表');
  }
  if (targets.isEmpty || targets.length > 12) {
    throw const FormatException('请填写 1 至 12 个监测目标');
  }
  return targets.toList();
}

class HealthRun {
  final commands = NetProcesses();
  final pending = <ProbeAttempt>{};
  bool stopped = false;
  void stop() {
    stopped = true;
    commands.stop();
    for (final p in pending.toList()) {
      p.cancel();
    }
  }

  Future<String> local() async {
    final info = await Future.wait<String>([
      NetworkInterface.list()
          .then(
            (list) => list
                .map(
                  (c) =>
                      '${c.name}  ${c.addresses.map((a) => a.address).join(", ")}',
                )
                .join('\n'),
          )
          .catchError((_) => '无法读取网卡'),
      NetSystem.defaultGateway(
        processes: commands,
      ).then((v) => '网关  ${v ?? "未获取"}').catchError((_) => '网关未获取'),
      NetSystem.dnsServers(processes: commands)
          .then((v) => 'DNS  ${v.isEmpty ? "未获取" : v.join(", ")}')
          .catchError((_) => 'DNS 未获取'),
      systemProxy()
          .then((v) => v == null ? '未发现代理配置' : '检测到代理配置，体检使用直连')
          .catchError((_) => '无法读取代理'),
    ]);
    return info.join('\n');
  }

  Future<List<Observation>> check(
    List<Uri> targets,
    Duration timeout, {
    required bool dual,
  }) async {
    final results = await Future.wait([
      for (final uri in targets) _check(uri, timeout, dual),
    ]);
    return results.expand((r) => r).toList();
  }

  Future<List<Observation>> _check(Uri uri, Duration timeout, bool dual) async {
    final start = DateTime.now();
    if (uri.scheme == 'ws' || uri.scheme == 'wss') {
      final a = ProbeAttempt();
      pending.add(a);
      final clock = Stopwatch()..start();
      final client = HttpClient()
        ..connectionTimeout = timeout
        ..findProxy = (_) => 'DIRECT';
      try {
        a.attach(() => client.close(force: true));
        await a.run(timeout, () async {
          final socket = await WebSocket.connect(
            uri.toString(),
            customClient: client,
          );
          clock.stop();
          socket.listen((_) {}, onError: (Object _) {});
          unawaited(
            socket
                .close(WebSocketStatus.normalClosure)
                .catchError((Object _) {}),
          );
        });
        return [
          Observation(
            start,
            '$uri',
            '握手成功',
            metrics: {'握手总耗时 ms': clock.elapsedMicroseconds / 1000},
            detail: 'WebSocket 使用系统选址，完成升级后正常关闭，未发送应用消息。',
          ),
        ];
      } catch (e) {
        return [
          Observation(
            start,
            '$uri',
            '握手失败',
            failed: true,
            facts: const {'异常阶段': 'WebSocket'},
            detail: '$e',
          ),
        ];
      } finally {
        pending.remove(a);
        client.close(force: true);
      }
    }
    if (uri.scheme == 'ping') {
      final p = await NetSystem.pingOnce(
        uri.host,
        timeout: timeout,
        processes: commands,
      );
      return [
        Observation(
          start,
          '$uri',
          p.ok ? '已响应' : p.line,
          failed: !p.ok,
          metrics: {'往返耗时 ms': ?p.ms, 'DNS ms': ?p.resolutionMs},
          facts: {
            '目标 IP': ?p.targetIp,
            if (p.resolutionMs != null) 'DNS': p.resolutionFailed ? '失败' : '成功',
            if (!p.resolutionFailed && !p.commandFailed)
              'Ping': p.ok ? '成功' : '失败',
            if (!p.ok)
              '异常阶段': p.resolutionFailed
                  ? 'DNS'
                  : p.commandFailed
                  ? '本机命令'
                  : 'ICMP',
          },
          detail: p.output ?? p.line,
        ),
      ];
    }
    final dns = Stopwatch()..start();
    final literal = InternetAddress.tryParse(uri.host);
    late List<InternetAddress> all;
    try {
      all = literal != null
          ? [literal]
          : await InternetAddress.lookup(uri.host).timeout(timeout);
      if (all.isEmpty) throw const SocketException('没有可用地址');
    } catch (e) {
      return [
        Observation(
          start,
          '$uri',
          '解析失败',
          failed: true,
          facts: const {'DNS': '失败', '异常阶段': 'DNS'},
          detail: '$e',
        ),
      ];
    }
    if (stopped) return [];
    final dnsMs = literal == null ? dns.elapsedMicroseconds / 1000 : 0.0;
    final v4 = all.where((a) => a.type == InternetAddressType.IPv4).firstOrNull;
    final v6 = all.where((a) => a.type == InternetAddressType.IPv6).firstOrNull;
    final split = dual && literal == null;
    final choices = split ? [?v4, ?v6] : [v4 ?? all.first];
    return Future.wait([
      for (final address in choices)
        _service(uri, start, address, all, timeout, dnsMs, split),
    ]);
  }

  Future<Observation> _service(
    Uri uri,
    DateTime start,
    InternetAddress ip,
    List<InternetAddress> all,
    Duration timeout,
    double dnsMs,
    bool split,
  ) async {
    final family = ip.type == InternetAddressType.IPv4 ? 'IPv4' : 'IPv6';
    final label = split ? '$uri · $family' : '$uri';
    final a = ProbeAttempt();
    pending.add(a);
    final literal = InternetAddress.tryParse(uri.host) != null;
    final facts = {
      '目标 IP': ip.address,
      '协议族': family,
      if (split) '监测目标': uri.toString(),
      '地址集': (all.map((v) => v.address).toSet().toList()..sort()).join('\n'),
      if (!literal) 'DNS': '成功',
    };
    final metrics = <String, double>{if (!literal) 'DNS ms': dnsMs};
    HttpTiming? timing;
    final tcp = uri.scheme == 'tcp';
    final clock = Stopwatch()..start();
    String status = '已连接', detail = '';
    var failed = false;
    try {
      final remaining =
          timeout - Duration(microseconds: (dnsMs * 1000).round());
      if (remaining <= Duration.zero) throw TimeoutException('解析后超时');
      await a.run(remaining, () async {
        if (tcp) {
          final socket = await Socket.connect(ip, uri.port, timeout: remaining);
          a.attach(socket.destroy);
          metrics['TCP ms'] = clock.elapsedMicroseconds / 1000;
          metrics['总耗时 ms'] = dnsMs + metrics['TCP ms']!;
          return;
        }
        final t = await HttpProbe.run(
          uri,
          method: 'HEAD',
          timeout: remaining,
          attempt: a,
          requireTrustedCertificate: true,
          selectedAddress: ip,
          onProgress: (v) => timing = v,
        );
        if (t.certificateError != null) {
          throw HandshakeException(t.certificateError!);
        }
        final code = int.tryParse(
          t.statusLine?.split(' ').elementAtOrNull(1) ?? '',
        );
        if (code == null) throw const FormatException('未收到有效 HTTP 状态');
        status = 'HTTP $code';
        failed = code >= 400;
        facts['HTTP 2xx'] = code >= 200 && code < 300 ? '成功' : '失败';
        if (failed) facts['异常阶段'] = 'HTTP ${code ~/ 100}xx';
      });
    } catch (e) {
      failed = true;
      status = e is TimeoutException ? '超时' : '失败';
      detail = '$e';
      facts['异常阶段'] = timing?.certificateError != null
          ? '证书校验'
          : timing?.stage ?? 'TCP 连接';
    } finally {
      pending.remove(a);
    }
    final t = timing;
    final bars = <(String, double, double)>[];
    if (!literal) bars.add(('DNS', 0, dnsMs));
    facts['TCP'] = (tcp ? !failed : t?.connectMs != null) ? '成功' : '失败';
    if (!tcp) facts['HTTP 响应'] = t?.statusLine == null ? '失败' : '成功';
    if (t != null) {
      if (uri.scheme == 'https' && t.connectMs != null) {
        facts['TLS'] = t.tlsMs == null ? '失败' : '成功';
      }
      if (t.certificate case final cert?) {
        facts['到期时间'] = trendStamp(cert.endValidity);
        facts['颁发机构'] = cert.issuer;
      }
      for (final (key, x, w) in httpBars(t, uri.scheme == 'https')) {
        if (key == 'DNS') continue;
        bars.add((key, x + dnsMs, w));
        metrics['$key ms'] = w;
      }
      if (t.totalMs != null && t.statusLine != null) {
        metrics['总耗时 ms'] = t.totalMs! + dnsMs;
      }
    } else if (tcp && !failed) {
      bars.add(('TCP', dnsMs, metrics['TCP ms']!));
    }
    return Observation(
      start,
      label,
      status,
      failed: failed,
      metrics: metrics,
      facts: facts,
      bars: bars,
      detail: [
        if (!tcp) 'HEAD $uri',
        ?t?.statusLine,
        if (detail.isNotEmpty) detail,
      ].join('\n'),
    );
  }
}

class HealthLedger {
  HealthLedger(this.threshold);
  final int threshold;
  final rows = <Observation>[], alerts = <String>[];
  final _misses = <String, int>{};
  final _lostAt = <String, DateTime>{};
  int rounds = 0;
  String conclusion = '';
  int _segment = 0;
  void gap() {
    _segment++;
    _misses.clear();
    _lostAt.clear();
    alerts.add('${trendStamp(DateTime.now())} · 采样间隔过长，已重置连续失败计数');
  }

  void add(List<Observation> batch) {
    if (batch.isEmpty) return;
    rounds++;
    final present = batch.map((r) => r.source).toSet();
    for (final r in batch) {
      final target = r.facts['监测目标'];
      if (target == null || r.facts['DNS'] != '成功') continue;
      final last = _misses.remove(target) ?? 0;
      final start = _lostAt.remove(target);
      if (last >= threshold && start != null) {
        alerts.add(
          '${trendStamp(r.at)}  $target · 解析恢复 · 持续 ${spanLabel(r.at.difference(start))}',
        );
      }
    }
    _misses.removeWhere((name, _) => !present.contains(name));
    _lostAt.removeWhere((name, _) => !present.contains(name));
    for (final r in batch) {
      final n = r.source;
      final last = _misses[n] ?? 0;
      final count = r.failed ? last + 1 : 0;
      _misses[n] = count;
      if (count == 1) _lostAt[n] = r.at;
      if (count == threshold) {
        alerts.add(
          '${trendStamp(r.at)}  $n · 连续 $count 次失败 · ${r.facts["异常阶段"] ?? r.status}',
        );
      }
      if (!r.failed && last >= threshold) {
        alerts.add(
          '${trendStamp(r.at)}  $n · 恢复 · 持续 ${spanLabel(r.at.difference(_lostAt[n]!))}',
        );
      }
    }
    if (alerts.length > 500) alerts.removeRange(0, alerts.length - 500);
    rows.addAll(
      _segment == 0 ? batch : batch.map((r) => r.inSegment('$_segment')),
    );
    if (rows.length > 10000) rows.removeRange(0, rows.length - 10000);
    final bad = batch.where((e) => e.failed).toList();
    final ok = batch.length - bad.length;
    final dns = bad.where((r) => r.facts['异常阶段'] == 'DNS').length;
    conclusion = [
      '第 $rounds 轮 · 已通过 $ok/${batch.length}',
      if (bad.length > 1 && dns == bad.length)
        '多项同时解析失败，请核对本机 DNS 和网络接入'
      else if (bad.isNotEmpty && ok > 0)
        '同轮仍有目标可达，优先核对异常服务和对应地址'
      else if (bad.length > 1)
        '多项同时失败，建议对照网关和本机网络状态',
      if (bad.isNotEmpty) diagnosis(SeriesAnalysis(bad)),
    ].join('\n');
  }

  String get report => [
    conclusion,
    rates(rows),
    ...alerts,
    ...rows.map(
      (r) =>
          '${trendStamp(r.at)}  ${r.source}  ${r.status}  ${r.facts["目标 IP"] ?? "—"}  ${r.facts["异常阶段"] ?? ""}',
    ),
  ].join('\n');
}
