import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../shared/diagnostics/observations.dart';
import '../core/net_parsers.dart';
import '../core/net_system.dart';

/// 仅接收显式代理地址。PAC 脚本和带凭据的 URL 不作为命令行参数。
String? proxyAddress(String text, String scheme) {
  String? candidate;
  if (text.startsWith('环境变量 ')) {
    final key = text.split('=').first.toLowerCase();
    if (!key.endsWith(' ${scheme}_proxy') && !key.endsWith(' all_proxy')) {
      return null;
    }
    candidate = text.substring(text.indexOf('=') + 1);
  } else if (text.startsWith('系统代理 ')) {
    candidate = RegExp(
      '(?:^|[ ，])${scheme.toUpperCase()} ([^ ，]+)',
    ).firstMatch(text)?.group(1);
    if (candidate == null) {
      final windows = RegExp('系统代理 代理 ([^ ，]+)').firstMatch(text)?.group(1);
      if (windows != null) {
        candidate = windows.contains('=')
            ? windows
                  .split(';')
                  .where((v) => v.startsWith('$scheme='))
                  .firstOrNull
                  ?.split('=')
                  .last
            : windows;
      }
    }
  } else {
    candidate = text.trim();
  }
  if (candidate == null || candidate.isEmpty) return null;
  final uri = Uri.tryParse(
    candidate.contains('://') ? candidate : 'http://$candidate',
  );
  if (uri == null ||
      !['http', 'https', 'socks5', 'socks5h'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.port < 1 ||
      uri.port > 65535) {
    return null;
  }
  return uri.toString();
}

Future<List<Observation>> compareConnections(
  Uri uri,
  NetProcesses proc, {
  required String? proxy,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final curl = Platform.isWindows ? 'curl.exe' : '/usr/bin/curl';
  final version = await NetSystem.run(curl, [
    '-q',
    '--version',
  ], processes: proc);
  final versionText = version.stdout as String;
  final h2 = RegExp(r'\bHTTP2\b').hasMatch(versionText);
  final versionMatch = RegExp(r'curl (\d+)\.(\d+)').firstMatch(versionText);
  final major = int.tryParse(versionMatch?[1] ?? '') ?? 0;
  final minor = int.tryParse(versionMatch?[2] ?? '') ?? 0;
  // 较旧的系统 curl 没有单次退出码，进程退出码仅代表最后一个请求。
  final perTransfer = major > 7 || (major == 7 && minor >= 75);
  final exitField = perTransfer ? '|%{exitcode}' : '';
  final out = <Observation>[];
  final sink = Platform.isWindows ? 'NUL' : '/dev/null';
  if (proxy != null && proxyAddress(proxy, uri.scheme) == null) {
    throw const FormatException('代理格式无效');
  }
  for (final path in <String?>[null, ?proxy]) {
    for (final useH2 in [false, if (uri.scheme == 'https') true]) {
      if (proc.stopped) return out;
      final name =
          '${path == null ? "直连" : "代理"} · ${useH2 ? "请求 HTTP/2" : "HTTP/1.1"}';
      if (useH2 && !h2) {
        out.add(
          Observation(
            DateTime.now(),
            name,
            '本机 curl 不支持 HTTP/2',
            warn: true,
            facts: const {'采样状态': '未执行'},
          ),
        );
        continue;
      }
      final result = await NetSystem.run(
        curl,
        [
          '-q',
          '--silent',
          '--show-error',
          '--globoff',
          '--head',
          '--max-time',
          (timeout.inMilliseconds / 1000).toStringAsFixed(3),
          '--noproxy',
          path == null ? '*' : 'invalid.invalid',
          if (path != null) ...['--proxy', path],
          useH2 ? '--http2' : '--http1.1',
          '--write-out',
          r'%{http_code}|%{http_version}|%{num_connects}|%{remote_ip}|%{time_namelookup}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{time_total}'
              '$exitField\n',
          for (var i = 0; i < 2; i++) ...[
            '--output',
            sink,
            '--url',
            uri.toString(),
          ],
        ],
        processes: proc,
        timeout: timeout * 2 + const Duration(seconds: 3),
      );
      if (proc.stopped) return out;
      final lines = const LineSplitter().convert(result.stdout as String);
      for (var i = 0; i < 2; i++) {
        final parts = lines.elementAtOrNull(i)?.split('|');
        final source = '$name · ${i == 0 ? "首次" : "再次"}';
        final code = int.tryParse(parts?.first ?? '') ?? 0;
        final exit = perTransfer
            ? int.tryParse(parts?.elementAtOrNull(9) ?? '')
            : (i == 1 ? result.exitCode : 0);
        if (parts == null ||
            parts.length != (perTransfer ? 10 : 9) ||
            code < 100 ||
            code > 599 ||
            exit != 0 ||
            parts
                .skip(4)
                .take(5)
                .any((v) => double.tryParse(v)?.isFinite != true)) {
          out.add(
            Observation(
              DateTime.now(),
              source,
              exit == 28 ? '请求超时' : '请求失败',
              failed: true,
              facts: {
                '请求超时': '${timeout.inMilliseconds} ms',
                if (exit == 28) '异常阶段': '请求超时',
              },
              detail: [
                'HEAD $uri',
                if (code >= 100) 'HTTP $code',
                if (exit != null && exit != 0) 'curl $exit',
                if (result.stderr.toString().isNotEmpty)
                  result.stderr.toString().trim(),
              ].join('\n'),
            ),
          );
          continue;
        }
        final reused = parts[2] == '0';
        double ms(int i) => double.parse(parts[i]) * 1000;
        final status = 'HTTP ${parts[0]}';
        final fallback = useH2 && !parts[1].startsWith('2');
        out.add(
          Observation(
            DateTime.now(),
            source,
            status,
            failed: code >= 400,
            warn: fallback,
            metrics: {
              if (!reused) ...{
                'DNS ms': ms(4),
                if (ms(5) >= ms(4)) 'TCP ms': ms(5) - ms(4),
                if (ms(6) > ms(5)) 'TLS ms': ms(6) - ms(5),
              },
              'TTFB ms': ms(7),
              '总耗时 ms': ms(8),
            },
            facts: {
              '请求超时': '${timeout.inMilliseconds} ms',
              '协议': parts[1],
              '连接': reused ? '复用' : '新建',
              '对端 IP': parts[3],
            },
            detail: 'HEAD $uri${fallback ? " · 未协商到 HTTP/2" : ""}',
          ),
        );
      }
    }
  }
  return out;
}

/// true 为实际回包，false 为明确的分片要求，null 为没有足够证据。
Future<(int?, bool)> estimateMtu(Future<bool?> Function(int) probe) async {
  if (await probe(576) != true) return (null, false);
  final upper = await probe(1500);
  if (upper == true) return (1500, false);
  if (upper == null) return (576, false);
  int low = 576, high = 1500;
  while (high - low > 1) {
    final mid = (low + high) ~/ 2;
    final ok = await probe(mid);
    if (ok == null) return (low, false);
    if (ok) {
      low = mid;
    } else {
      high = mid;
    }
  }
  return (low, true);
}

Future<List<Observation>> mtuCheck(
  String host,
  NetProcesses proc, {
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  final ip = (await InternetAddress.lookup(
    host,
    type: InternetAddressType.IPv4,
  ).timeout(timeout)).first.address;
  final rows = <Observation>[];
  final result = await estimateMtu((size) async {
    if (proc.stopped) return null;
    final payload = '${size - 28}';
    final wait = timeout.inMilliseconds.toString();
    final r = await NetSystem.run(
      Platform.isWindows ? 'ping.exe' : '/sbin/ping',
      Platform.isWindows
          ? ['-4', '-n', '1', '-w', wait, '-f', '-l', payload, ip]
          : ['-n', '-c', '1', '-W', wait, '-D', '-s', payload, ip],
      processes: proc,
      timeout: timeout,
    );
    final text = '${r.stdout}\n${r.stderr}';
    final reply = const LineSplitter()
        .convert(text)
        .map(NetParsers.pingReply)
        .whereType<Object>()
        .isNotEmpty;
    final fragment = RegExp(
      r'fragmentation needed|needs to be fragmented|frag needed|message too long|需要.{0,8}分[片包段]|packet too big',
      caseSensitive: false,
    ).hasMatch(text);
    rows.add(
      Observation(
        DateTime.now(),
        ip,
        reply
            ? '收到回包'
            : fragment
            ? '需要分片'
            : r.exitCode == -1
            ? '探测超时'
            : '未取得有效回包',
        warn: !reply,
        metrics: {'IP 包 B': size.toDouble()},
        facts: {'单次超时': '$wait ms'},
        detail: text,
      ),
    );
    return reply
        ? true
        : fragment
        ? false
        : null;
  });
  rows.add(
    Observation(
      DateTime.now(),
      ip,
      result.$1 == null
          ? '无法判断，请确认目标允许 ICMP'
          : result.$2
          ? '路径 MTU 估计 ${result.$1} B'
          : '已验证至少 ${result.$1} B，未确认上限',
      warn: result.$1 == null || (!result.$2 && result.$1 != 1500),
    ),
  );
  return rows;
}

typedef Counters = Map<String, (int, int)>;
Counters macCounters(String text) {
  final map = <String, (int, int)>{};
  for (final line in const LineSplitter().convert(text)) {
    final v = line.trim().split(RegExp(r'\s+'));
    if (v.length < 10 || !v[2].startsWith('<Link#')) continue;
    final rx = int.tryParse(v[v.length - 5]),
        tx = int.tryParse(v[v.length - 2]);
    if (rx != null && tx != null) map[v.first] = (rx, tx);
  }
  return map;
}

Counters winCounters(String text) {
  final decoded = jsonDecode(text.trim());
  return {
    for (final row in decoded is List ? decoded : [decoded])
      if (row case {
        'Name': String name,
        'ReceivedBytes': int rx,
        'SentBytes': int tx,
      })
        name: (rx, tx),
  };
}

Counters processCounters(String text) {
  final map = <String, (int, int)>{};
  for (final line in const LineSplitter().convert(text)) {
    final v = line.split(',');
    if (v.length < 4 || v.first.isEmpty) continue;
    final rx = int.tryParse(v[v.length - 3]),
        tx = int.tryParse(v[v.length - 2]);
    if (rx != null && tx != null) {
      map['进程 · ${v.take(v.length - 3).join(",")}'] = (rx, tx);
    }
  }
  return map;
}

Future<Counters> readCounters(
  NetProcesses proc,
  bool processes, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final r = await NetSystem.run(
    Platform.isWindows ? 'powershell.exe' : '/usr/sbin/netstat',
    Platform.isWindows
        ? [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'Get-NetAdapterStatistics | Select-Object Name,ReceivedBytes,SentBytes | ConvertTo-Json -Compress',
          ]
        : ['-ibn'],
    processes: proc,
    timeout: timeout,
  );
  if (r.exitCode == -1) throw TimeoutException('读取网卡计数器超时', timeout);
  if (r.exitCode != 0) throw StateError('无法读取网卡计数器 ${r.stderr}');
  final map = Platform.isWindows
      ? winCounters(r.stdout)
      : macCounters(r.stdout);
  if (map.isEmpty) throw StateError('未读取到网卡字节计数');
  if (processes && !proc.stopped && Platform.isMacOS) {
    final result = await NetSystem.run(
      '/usr/bin/nettop',
      ['-P', '-x', '-L', '1', '-J', 'bytes_in,bytes_out'],
      processes: proc,
      timeout: timeout,
    );
    if (result.exitCode == 0) map.addAll(processCounters(result.stdout));
  }
  return map;
}

Map<String, (double, double)> trafficRates(
  Counters a,
  Counters b,
  double seconds, {
  Counters? totals,
}) {
  final out = <String, (double, double)>{};
  if (seconds <= 0) return out;
  for (final e in b.entries) {
    final before = a[e.key];
    if (before == null) continue;
    final rx = e.value.$1 - before.$1, tx = e.value.$2 - before.$2;
    if (rx < 0 || tx < 0) continue;
    out[e.key] = (rx / seconds, tx / seconds);
    // 先累计所有连续采样的字节数，Top 15 只影响展示。
    if (totals != null) {
      final prior = totals[e.key] ?? (0, 0);
      totals[e.key] = (prior.$1 + rx, prior.$2 + tx);
    }
  }
  totals?.removeWhere((name, _) => !out.containsKey(name));
  return out;
}

Map<String, double> wifiMetrics(String text) {
  final map = <String, double>{};
  final noise = RegExp(
    r'(-?\d+)\s*dBm\s*/\s*(-?\d+)\s*dBm',
    caseSensitive: false,
  ).firstMatch(text);
  if (noise != null) {
    final signal = double.parse(noise[1]!);
    map['RSSI dBm'] = signal;
    map['信噪比 dB'] = signal - double.parse(noise[2]!);
  }
  for (final e in {
    '信号 %': r'(?:signal|信号)\s*[:：]\s*(\d+)%',
    '信道': r'(?:channel|信道)\s*[:：]\s*(\d+)',
    '发送 Mbps': r'(?:Transmit Rate|传输速率|发送速率)[^:\n：]*[:：]\s*([\d.]+)',
    '接收 Mbps': r'(?:Receive rate|接收速率)[^:\n：]*[:：]\s*([\d.]+)',
  }.entries) {
    final match = RegExp(e.value, caseSensitive: false).firstMatch(text);
    if (match != null) {
      final v = double.tryParse(match[1]!);
      if (v != null) map[e.key] = v;
    }
  }
  return map;
}
