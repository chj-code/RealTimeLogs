import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/app_process_registry.dart';
import 'net_parsers.dart';

/// 只影响路由探测，独立于 HTTP 超时和追踪后的 Ping 采样。
class RouteProbeOptions {
  const RouteProbeOptions({this.count = 3, this.timeoutMs = 1000});
  final int count, timeoutMs;
  String get label =>
      '每跳 $count 次 · 单次超时 ${timeoutMs % 1000 == 0 ? "${timeoutMs ~/ 1000} 秒" : "$timeoutMs ms"}';

  List<String> arguments(
    String host, {
    required bool windows,
    required bool ipv6,
    required int maxHops,
    int? tcpPort,
  }) {
    if (count < 1 || count > 5 || timeoutMs < 100 || timeoutMs > 10000) {
      throw ArgumentError('探测参数超出范围');
    }
    if (windows) {
      if (count != 3) throw ArgumentError('Windows tracert 固定每跳 3 次');
      return ['-d', '-h', '$maxHops', '-w', '$timeoutMs', host];
    }
    if (timeoutMs % 1000 != 0) throw ArgumentError('系统路由工具要求整秒超时');
    return [
      '-n',
      if (!ipv6)
        if (tcpPort != null) ...['-e', '-P', 'tcp', '-p', '$tcpPort'] else '-I',
      '-q',
      '$count',
      '-w',
      '${timeoutMs ~/ 1000}',
      '-m',
      '$maxHops',
      host,
    ];
  }
}

/// 仅管理本轮启动的系统命令。停止期间刚启动成功的进程也一并结束。
class NetProcesses {
  final _children = <Process>{};
  final _onStop = <void Function()>{};
  bool _stopped = false;
  bool get stopped => _stopped;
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
  const PingResult(
    this.ms,
    this.ttl,
    this.line, {
    this.targetIp,
    this.resolutionMs,
    this.commandMs,
    this.output,
    this.exitCode,
  });

  /// 系统解析和命令运行分别计时。直接输入 IP 或未发起测量的阶段留空。
  final double? resolutionMs, commandMs;
  final String? output;
  final int? exitCode;

  /// 超时、不可达或命令失败时为 null。
  final double? ms;
  final int? ttl;
  final String line;

  /// 本次传给系统 ping 的地址。解析失败时为空，丢包仍保留目标地址。
  final String? targetIp;

  bool get ok => ms != null;

  bool get resolutionFailed =>
      !ok && targetIp == null && (resolutionMs != null || line.contains('解析'));
  static final _commandError = RegExp(
    r'无法执行 ping|not permitted|permission denied|access is denied|general failure|invalid (?:argument|option)|usage: ping|拒绝访问|常见故障|一般故障|参数无效|权限不足',
    caseSensitive: false,
  );
  bool get commandFailed => !ok && _commandError.hasMatch(line);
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
    double? resolutionMs;
    var remaining = timeout;
    if (InternetAddress.tryParse(host) == null) {
      final watch = Stopwatch()..start();
      PingResult unresolved(String reason) => PingResult(
        null,
        null,
        reason,
        resolutionMs: watch.elapsedMicroseconds / 1000,
      );
      try {
        final addresses = await InternetAddress.lookup(host).timeout(timeout);
        if (addresses.isEmpty) {
          return unresolved('域名解析失败，未找到 IP');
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
        return unresolved('域名解析超时');
      } on SocketException catch (e) {
        return unresolved('域名解析失败：${e.message}');
      } on ArgumentError {
        return unresolved('域名解析失败，请检查主机名');
      }
      watch.stop();
      resolutionMs = watch.elapsedMicroseconds / 1000;
      remaining -= watch.elapsed;
      if (remaining.inMilliseconds < 1) {
        return unresolved('域名解析超时');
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
    final command = Stopwatch()..start();
    try {
      final result = await _run(
        exe,
        args,
        processes: processes,
        timeout: processes == null
            ? remaining + const Duration(seconds: 2)
            : remaining,
      );
      command.stop();
      final text = '${result.stdout}\n${result.stderr}';
      PingResult measured(double? ms, int? ttl, String line) => PingResult(
        ms,
        ttl,
        line,
        targetIp: ip,
        resolutionMs: resolutionMs,
        commandMs: command.elapsedMicroseconds / 1000,
        output: text.trim(),
        exitCode: result.exitCode,
      );
      for (final line in text.split('\n')) {
        final reply = NetParsers.pingReply(line);
        if (reply != null) {
          return measured(reply.ms, reply.ttl, line.trim());
        }
      }
      final reason = text
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .firstWhere(
            (l) =>
                PingResult._commandError.hasMatch(l) ||
                RegExp(
                  r'timeout|timed out|unreachable|unknown host|cannot resolve|超时|无法|找不到|不可达',
                  caseSensitive: false,
                ).hasMatch(l),
            orElse: () => '请求超时',
          );
      return measured(null, null, reason);
    } catch (e) {
      return PingResult(
        null,
        null,
        '无法执行 ping：$e',
        targetIp: ip,
        resolutionMs: resolutionMs,
        commandMs: command.elapsedMicroseconds / 1000,
      );
    }
  }

  /// 逐跳输出路由。连续 [maxSilentHops] 跳无响应时提前结束，避免目标
  /// 不回 ICMP 时等满 30 跳。
  /// [tcpPort] 仅 macOS 的 IPv4 生效：系统 traceroute 带 setuid，可直接发 TCP
  /// SYN 探测该端口，比 ICMP 更不易被防火墙丢弃；其他平台忽略并使用 ICMP。
  static bool get supportsTcpTrace => Platform.isMacOS;
  static bool canTraceTcp(String host) =>
      supportsTcpTrace &&
      !_isV6(host) &&
      InternetAddress.tryParse(host)?.isLoopback != true;

  static Stream<TraceHop> traceroute(
    String host, {
    int maxHops = 30,
    int maxSilentHops = 8,
    RouteProbeOptions options = const RouteProbeOptions(),
    int? tcpPort,
    NetProcesses? processes,
  }) async* {
    final ipv6 = _isV6(host);
    final exe = Platform.isWindows
        ? 'tracert'
        : ipv6
        ? 'traceroute6'
        : 'traceroute';
    final args = options.arguments(
      host,
      windows: Platform.isWindows,
      ipv6: ipv6,
      maxHops: maxHops,
      tcpPort: canTraceTcp(host) ? tcpPort : null,
    );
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
      final lines = process.stdout
          .transform(systemEncoding.decoder)
          .transform(const LineSplitter());
      await for (final hop in NetParsers.traceRows(
        lines,
        count: options.count,
        target: host,
      )) {
        yield hop;
        if (hop.address == null && hop.samples.nonNulls.isEmpty) {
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

  static Future<String?> defaultGateway({NetProcesses? processes}) async =>
      (await defaultRoute(processes: processes))?.gateway;

  static Future<DefaultRoute?> defaultRoute({NetProcesses? processes}) async {
    try {
      final result = await _run(
        'route',
        Platform.isWindows
            ? ['print', '-4', '0.0.0.0']
            : ['-n', 'get', 'default'],
        processes: processes,
        timeout: const Duration(seconds: 2),
      );
      return result.exitCode == 0
          ? NetParsers.defaultRoute(result.stdout as String)
          : null;
    } catch (_) {
      return null;
    }
  }

  static Future<List<String>> dnsServers({
    NetProcesses? processes,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    try {
      if (Platform.isWindows) {
        final result = await _run(
          'powershell',
          [
            '-NoProfile',
            '-Command',
            '(Get-DnsClientServerAddress -AddressFamily IPv4).ServerAddresses',
          ],
          processes: processes,
          timeout: timeout,
        );
        return NetParsers.nameservers(result.stdout as String);
      }
      return NetParsers.nameservers(
        await File('/etc/resolv.conf').readAsString(),
      );
    } catch (_) {
      return const [];
    }
  }

  /// 只读取当前连接块，避免未连接时把附近热点的信号当成本机信号。
  static String currentWifi(String report) {
    final lines = const LineSplitter().convert(report);
    final header = RegExp(
      r'^\s*(Current Network Information|当前网络信息|目前的網路資訊|目前網路資訊)\s*[:：]\s*$',
      caseSensitive: false,
    );
    final start = lines.indexWhere(header.hasMatch);
    if (start < 0) return '';
    int depth(String line) => line.length - line.trimLeft().length;
    final level = depth(lines[start]);
    final current = [lines[start]];
    for (final line in lines.skip(start + 1)) {
      if (line.trim().isEmpty) continue;
      if (depth(line) <= level) break;
      current.add(line);
    }
    return current.length > 1 ? current.join('\n').trim() : '';
  }

  static Future<String> wifiDetails({NetProcesses? processes}) async {
    try {
      if (Platform.isWindows) {
        final result = await _run('netsh', [
          'wlan',
          'show',
          'interfaces',
        ], processes: processes);
        if (result.exitCode != 0) {
          return '读取失败：${result.stderr} ${result.stdout}'.trim();
        }
        return (result.stdout as String).trim();
      }
      final result = await _run(
        'system_profiler',
        ['SPAirPortDataType', '-detailLevel', 'basic'],
        timeout: const Duration(seconds: 20),
        processes: processes,
      );
      if (result.exitCode != 0) return '读取失败：${result.stderr}'.trim();
      return currentWifi(result.stdout as String);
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
