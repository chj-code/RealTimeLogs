import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_process_registry.dart';
import 'net_parsers.dart';

/// 仅管理本轮启动的系统命令。停止期间刚启动成功的进程也一并结束。
class NetProcesses {
  final _children = <Process>{};
  final _onStop = <void Function()>{};
  bool _stopped = false;
  void _track(Process child) {
    if (_stopped) {
      child.kill();
      return;
    }
    _children.add(child);
    child.exitCode.then((_) => _children.remove(child));
  }

  void stop() {
    _stopped = true;
    for (final child in _children) {
      child.kill();
    }
    _children.clear();
    for (final callback in _onStop.toList()) {
      callback();
    }
    _onStop.clear();
  }
}

class PingResult {
  const PingResult(this.ms, this.ttl, this.line, {this.targetIp});

  /// 超时、不可达或命令失败时为 null。
  final double? ms;
  final int? ttl;
  final String line;

  /// 本次传给系统 ping 的地址。解析失败时为空，丢包仍保留目标地址。
  final String? targetIp;

  bool get ok => ms != null;
}

/// 封装需要系统权限或平台工具的网络命令。ICMP 只能交给系统 ping / traceroute，
/// Dart 没有原始套接字。
abstract final class NetSystem {
  static Future<ProcessResult> _run(
    String executable,
    List<String> args, {
    Duration timeout = const Duration(seconds: 15),
    NetProcesses? processes,
  }) async {
    final process = await Process.start(executable, args);
    processes?._track(process);
    final out = process.stdout.transform(systemEncoding.decoder).join();
    final err = process.stderr.transform(systemEncoding.decoder).join();
    final exit = Completer<int>();
    late final Timer timer;
    late final void Function() abort;
    // stop() 要同步取消超时计时器：页面销毁时进程退出事件可能还没送达。
    void finish(int code) {
      if (exit.isCompleted) return;
      timer.cancel();
      processes?._onStop.remove(abort);
      exit.complete(code);
    }

    abort = () {
      process.kill();
      finish(-1);
    };
    timer = Timer(timeout, abort);
    if (processes?._stopped ?? false) {
      abort();
    } else {
      processes?._onStop.add(abort);
    }
    process.exitCode.then(finish);
    final code = await exit.future;
    return ProcessResult(process.pid, code, await out, await err);
  }

  static bool _isV6(String host) =>
      InternetAddress.tryParse(host)?.type == InternetAddressType.IPv6;

  /// 发一个 ICMP 回显请求。每次独立进程，丢包与超时判断不依赖输出顺序。
  static Future<PingResult> pingOnce(
    String host, {
    Duration timeout = const Duration(seconds: 1),
    int? size,
    NetProcesses? processes,
  }) async {
    // 每轮只解析一次，直接探测选中的地址，避免轮询域名两次解析选到不同节点。
    var ip = host;
    var remaining = timeout;
    if (InternetAddress.tryParse(host) == null) {
      final watch = Stopwatch()..start();
      try {
        final addresses = await InternetAddress.lookup(host).timeout(timeout);
        if (addresses.isEmpty) {
          return const PingResult(null, null, '域名解析失败，未找到 IP');
        }
        // macOS 的 ping 默认走 IPv4，只有 IPv6 地址时改用 ping6。
        final address = Platform.isMacOS
            ? addresses.firstWhere(
                (a) => a.type == InternetAddressType.IPv4,
                orElse: () => addresses.first,
              )
            : addresses.first;
        ip = address.address;
      } on TimeoutException {
        return const PingResult(null, null, '域名解析超时');
      } on SocketException catch (e) {
        return PingResult(null, null, '域名解析失败：${e.message}');
      } on ArgumentError {
        return const PingResult(null, null, '域名解析失败，请检查主机名');
      }
      remaining -= watch.elapsed;
      if (remaining.inMilliseconds < 1) {
        return const PingResult(null, null, '域名解析超时');
      }
    }
    if (processes?._stopped == true) {
      return const PingResult(null, null, '已停止');
    }
    final ms = remaining.inMilliseconds;
    final List<String> args;
    final String exe;
    if (Platform.isWindows) {
      exe = 'ping';
      args = [
        '-n',
        '1',
        '-w',
        '$ms',
        if (size != null) ...['-l', '$size'],
        ip,
      ];
    } else if (_isV6(ip)) {
      exe = 'ping6';
      args = [
        '-c',
        '1',
        if (size != null) ...['-s', '$size'],
        ip,
      ];
    } else {
      exe = 'ping';
      args = [
        '-c',
        '1',
        '-W',
        '$ms',
        if (size != null) ...['-s', '$size'],
        ip,
      ];
    }
    try {
      final result = await _run(
        exe,
        args,
        processes: processes,
        timeout: processes == null
            ? remaining + const Duration(seconds: 2)
            : remaining,
      );
      final text = '${result.stdout}\n${result.stderr}';
      for (final line in text.split('\n')) {
        final reply = NetParsers.pingReply(line);
        if (reply != null) {
          return PingResult(reply.ms, reply.ttl, line.trim(), targetIp: ip);
        }
      }
      final reason = text
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .firstWhere(
            (l) => RegExp(
              r'timeout|timed out|unreachable|unknown host|cannot resolve|超时|无法|找不到|not permitted',
              caseSensitive: false,
            ).hasMatch(l),
            orElse: () => '请求超时',
          );
      return PingResult(null, null, reason, targetIp: ip);
    } catch (e) {
      return PingResult(null, null, '无法执行 ping：$e', targetIp: ip);
    }
  }

  /// 逐跳输出路由。连续 [maxSilentHops] 跳无响应时提前结束，避免目标
  /// 不回 ICMP 时等满 30 跳。
  /// [tcpPort] 仅 macOS 的 IPv4 生效：系统 traceroute 带 setuid，可直接发 TCP
  /// SYN 探测该端口，比 ICMP 更不易被防火墙丢弃；其他平台忽略并使用 ICMP。
  static bool get supportsTcpTrace => Platform.isMacOS;

  static Stream<TraceHop> traceroute(
    String host, {
    int maxHops = 30,
    int maxSilentHops = 8,
    int? tcpPort,
    NetProcesses? processes,
  }) async* {
    final List<String> args;
    final String exe;
    if (Platform.isWindows) {
      exe = 'tracert';
      args = ['-d', '-h', '$maxHops', '-w', '1000', host];
    } else if (_isV6(host)) {
      exe = 'traceroute6';
      args = ['-n', '-q', '1', '-w', '1', '-m', '$maxHops', host];
    } else if (tcpPort != null &&
        supportsTcpTrace &&
        InternetAddress.tryParse(host)?.isLoopback != true) {
      exe = 'traceroute';
      args = [
        '-n',
        // -e 固定目的端口；否则 BSD traceroute 每跳递增端口，只放行目标端口的防火墙会丢弃探测。
        '-e',
        '-P',
        'tcp',
        '-p',
        '$tcpPort',
        '-q',
        '1',
        '-w',
        '1',
        '-m',
        '$maxHops',
        host,
      ];
    } else {
      exe = 'traceroute';
      args = ['-n', '-I', '-q', '1', '-w', '1', '-m', '$maxHops', host];
    }
    final process = await Process.start(exe, args);
    processes?._track(process);
    AppProcessRegistry.instance.register(process, 'traceroute');
    final stderr = StringBuffer();
    var unsupported = false;
    final errSub = process.stderr.transform(systemEncoding.decoder).listen((
      text,
    ) {
      stderr.write(text);
      // 回环和部分 VPN 隧道接口（DLT_NULL）无法解析 TCP 探测包，会白等满所有跳数。
      if (text.contains('cannot process TCP packet')) {
        unsupported = true;
        process.kill();
      }
    });
    var silent = 0;
    var seenReply = false;
    try {
      await for (final line
          in process.stdout
              .transform(systemEncoding.decoder)
              .transform(const LineSplitter())) {
        final hop = NetParsers.traceHop(line);
        if (hop == null) continue;
        yield hop;
        if (hop.address == null) {
          silent++;
          if (seenReply && silent >= maxSilentHops) break;
        } else {
          silent = 0;
          seenReply = true;
        }
      }
      final code = await process.exitCode.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () => 0,
      );
      if (unsupported && !seenReply) {
        throw ProcessException(
          exe,
          args,
          '该网络接口（如 VPN 隧道）不支持 TCP 探测，请关闭节点追踪或改用 ICMP',
          code,
        );
      }
      if (code != 0 && !seenReply) {
        final message = stderr.toString().trim();
        if (message.isNotEmpty && !message.startsWith('traceroute to')) {
          throw ProcessException(exe, args, message, code);
        }
      }
    } finally {
      process.kill();
      AppProcessRegistry.instance.unregister(process.pid);
      await errSub.cancel();
    }
  }

  /// 本机 TCP/UDP 连接快照。macOS 的 lsof 只能看到当前用户的进程。
  static Future<List<NetConnection>> connections() async {
    if (Platform.isWindows) {
      final results = await Future.wait([
        _run('netstat', ['-ano']),
        _run('tasklist', ['/fo', 'csv', '/nh']),
      ]);
      return NetParsers.netstat(
        results[0].stdout as String,
        NetParsers.tasklist(results[1].stdout as String),
      );
    }
    final result = await _run('lsof', ['-nP', '-iTCP', '-iUDP', '-F', 'pcPnT']);
    return NetParsers.lsof(result.stdout as String);
  }

  static Future<Map<String, String>> arpTable() async {
    final result = await _run('arp', Platform.isWindows ? ['-a'] : ['-an']);
    return NetParsers.arp(result.stdout as String);
  }

  static Future<String?> defaultGateway({NetProcesses? processes}) async {
    try {
      final result = Platform.isWindows
          ? await _run('route', [
              'print',
              '-4',
              '0.0.0.0',
            ], processes: processes)
          : await _run('route', ['-n', 'get', 'default'], processes: processes);
      return NetParsers.defaultGateway(result.stdout as String);
    } catch (_) {
      return null;
    }
  }

  static Future<List<String>> dnsServers({NetProcesses? processes}) async {
    try {
      if (Platform.isWindows) {
        final result = await _run('powershell', [
          '-NoProfile',
          '-Command',
          '(Get-DnsClientServerAddress -AddressFamily IPv4).ServerAddresses',
        ], processes: processes);
        return NetParsers.nameservers(result.stdout as String);
      }
      return NetParsers.nameservers(
        await File('/etc/resolv.conf').readAsString(),
      );
    } catch (_) {
      return const [];
    }
  }

  /// Wi-Fi 原始信息，字段名随系统语言变化，原样展示。
  static Future<String> wifiDetails() async {
    try {
      if (Platform.isWindows) {
        final result = await _run('netsh', ['wlan', 'show', 'interfaces']);
        return (result.stdout as String).trim();
      }
      final result = await _run('system_profiler', [
        'SPAirPortDataType',
        '-detailLevel',
        'basic',
      ], timeout: const Duration(seconds: 20));
      final text = result.stdout as String;
      final start = text.indexOf('Current Network Information:');
      if (start < 0) return text.trim();
      final end = text.indexOf('Other Local Wi-Fi Networks:', start);
      return text.substring(start, end < 0 ? text.length : end).trim();
    } catch (e) {
      return '读取失败：$e';
    }
  }

  /// 用系统默认浏览器打开链接。
  static Future<void> openUrl(String url) async {
    if (Platform.isMacOS) {
      await Process.run('open', [url]);
    } else if (Platform.isWindows) {
      await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
    } else {
      await Process.run('xdg-open', [url]);
    }
  }

  static Future<String?> which(String tool) async {
    try {
      final result = await _run(Platform.isWindows ? 'where' : 'which', [tool]);
      if (result.exitCode != 0) return null;
      final path = (result.stdout as String).split('\n').first.trim();
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }

  static Future<ProcessResult> run(
    String executable,
    List<String> args, {
    Duration timeout = const Duration(seconds: 60),
    NetProcesses? processes,
  }) => _run(executable, args, timeout: timeout, processes: processes);
}
