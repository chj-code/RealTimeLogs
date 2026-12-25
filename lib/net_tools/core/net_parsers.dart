import 'dart:io';

/// macOS 提供接口名，Windows 提供对应网卡的 IPv4 地址。
typedef DefaultRoute = ({String gateway, String? adapter});

/// 系统网络命令以数字、IP 和时间为主。已知的系统错误文本用于补充解释。
abstract final class NetParsers {
  static final _ttl = RegExp(r'(?:ttl|hlim)[=\s]+(\d+)', caseSensitive: false);
  static final _time = RegExp(r'[=<]\s*([\d.]+)\s*ms', caseSensitive: false);
  static final _ms = RegExp(r'<?\s*([\d.]+)\s*ms', caseSensitive: false);

  /// 单条 ping 回复：返回延迟毫秒与 TTL；不是成功回复时返回 null。
  /// Windows 的“无法访问目标主机”也来自某个地址，但不含 TTL，按丢包处理。
  static ({double ms, int? ttl})? pingReply(String line) {
    final ttl = _ttl.firstMatch(line);
    final time =
        _time.firstMatch(line) ?? (ttl == null ? null : _ms.firstMatch(line));
    if (time == null) return null;
    // Windows 的 IPv6 回复通常没有 TTL。要求同一行有 IPv6 来源和时间，
    // 避免把末尾的最短、最长与平均时间汇总误当成回复。
    if (ttl == null && !line.split(RegExp(r'\s+')).any(_ipv6Source)) {
      return null;
    }
    final ms = double.tryParse(time.group(1)!);
    if (ms == null) return null;
    return (ms: ms, ttl: ttl == null ? null : int.tryParse(ttl.group(1)!));
  }

  static bool _ipv6Source(String token) {
    if (!token.contains('::') && token.split(':').length < 8) return false;
    final raw = token.split('%').first;
    if (InternetAddress.tryParse(raw)?.type == InternetAddressType.IPv6) {
      return true;
    }
    return raw.endsWith(':') &&
        InternetAddress.tryParse(raw.substring(0, raw.length - 1))?.type ==
            InternetAddressType.IPv6;
  }

  /// 去掉括号、方括号和逗号后能解析成 IP 的记号。
  static String? ipToken(String token) {
    final cleaned = token.replaceAll(RegExp(r'[\[\]\(\),]'), '');
    if (cleaned.isEmpty) return null;
    final address = InternetAddress.tryParse(cleaned);
    return address == null ? null : cleaned;
  }

  /// traceroute / tracert 的一跳。以跳数开头的行才算，表头会被忽略。
  static TraceHop? traceHop(String line, {String? target}) {
    final match = RegExp(r'^\s*(\d{1,3})\s+(.*)$').firstMatch(line);
    if (match == null) return null;
    final hop = int.parse(match.group(1)!);
    final rest = match.group(2)!;
    final addresses = {
      for (final token in rest.split(RegExp(r'\s+'))) ?ipToken(token),
    };
    final samples = <double?>[];
    for (final m in _probe.allMatches(rest)) {
      final value = m.group(1);
      samples.add(
        value == null ? null : double.parse(value.replaceFirst(',', '.')),
      );
    }
    if (addresses.isEmpty && samples.isEmpty) return null;
    final address = addresses.contains(target) ? target : addresses.firstOrNull;
    return TraceHop(
      hop,
      address,
      samples,
      notice: _routeNotice(rest, address),
      addresses: addresses.toList(),
      raw: rest.trim(),
    );
  }

  static final _probe = RegExp(
    r'\*|<?(\d+(?:[.,]\d+)?)\s*ms\b',
    caseSensitive: false,
  );

  /// macOS 的同一跳若由不同 IP 回复，会换行输出后续地址且不重复跳数。
  /// Windows 把时间放在地址之前，且遇到不可达报告时可能提前结束该行。
  static Stream<TraceHop> traceRows(
    Stream<String> lines, {
    required int count,
    required String target,
  }) async* {
    TraceHop? pending;
    await for (final line in lines) {
      var row = traceHop(line, target: target);
      if (row != null) {
        if (pending != null) yield pending;
      } else {
        if (pending == null) continue;
        final first = line.trim().split(RegExp(r'\s+')).first;
        if (ipToken(first) == null && first != '*') continue;
        row = traceHop(
          '${pending.hop} ${pending.raw} ${line.trim()}',
          target: target,
        );
        if (row == null) continue;
      }
      pending = row;
      if (row.samples.length >= count) {
        yield row;
        pending = null;
      }
    }
    if (pending != null) yield pending;
  }

  // macOS 的 traceroute 和 traceroute6 对同一个后缀有不同定义。
  // 单独的 ! 是回包 TTL 提示，不能解读成拒绝访问。
  static String? _routeNotice(String text, String? address) {
    final marker = RegExp(r'!([A-Z])(?:-\d+)?(?=\s|$)').firstMatch(text);
    if (marker != null) {
      final code = marker[1];
      final message = address?.contains(':') == true
          ? switch (code) {
              'P' => '策略禁止通信',
              'N' => '无路由',
              'A' => '地址不可达',
              'S' => '目标不是邻居',
              _ => '探测异常',
            }
          : switch (code) {
              'H' => '主机不可达',
              'N' => '网络不可达',
              'P' => '协议不可达',
              'A' || 'Z' || 'X' => '策略禁止通信',
              'F' => '需要分片',
              'S' => '源路由失败',
              _ => '探测异常',
            };
      return '$message（${marker[0]}）';
    }
    final lower = text.toLowerCase();
    if (lower.contains('destination host unreachable') ||
        text.contains('无法访问目标主机')) {
      return '主机不可达';
    }
    if (lower.contains('destination net unreachable') ||
        lower.contains('destination network unreachable') ||
        text.contains('无法访问目标网络')) {
      return '网络不可达';
    }
    if (lower.contains('administratively prohibited') ||
        text.contains('管理性禁止')) {
      return '策略禁止通信';
    }
    return null;
  }

  /// macOS `lsof -nP -iTCP -iUDP -F pcPnT` 字段输出。
  static List<NetConnection> lsof(String output) {
    final result = <NetConnection>[];
    int? pid;
    String command = '';
    String? proto;
    String? name;
    String? state;
    void flush() {
      final (p, n, protocol) = (pid, name, proto);
      if (p != null && protocol != null && n != null) {
        final arrow = n.indexOf('->');
        result.add(
          NetConnection(
            protocol: protocol,
            local: arrow < 0 ? n : n.substring(0, arrow),
            remote: arrow < 0 ? '' : n.substring(arrow + 2),
            state: state ?? (protocol == 'UDP' ? '' : 'UNKNOWN'),
            pid: p,
            process: command,
          ),
        );
      }
      proto = null;
      name = null;
      state = null;
    }

    for (final line in output.split('\n')) {
      if (line.isEmpty) continue;
      final tag = line[0];
      final value = line.substring(1);
      switch (tag) {
        case 'p':
          flush();
          pid = int.tryParse(value);
          command = '';
        case 'c':
          command = value;
        case 'f':
          flush();
        case 'P':
          proto = value.toUpperCase();
        case 'n':
          name = value;
        case 'T':
          if (value.startsWith('ST=')) state = value.substring(3);
      }
    }
    flush();
    return _dedupe(result);
  }

  /// Windows `netstat -ano`。协议与状态列不随系统语言翻译。
  static List<NetConnection> netstat(String output, Map<int, String> names) {
    final result = <NetConnection>[];
    for (final raw in output.split('\n')) {
      final parts = raw.trim().split(RegExp(r'\s+'));
      if (parts.length < 4) continue;
      final proto = parts[0].toUpperCase();
      if (proto != 'TCP' && proto != 'UDP') continue;
      final isTcp = proto == 'TCP';
      if (isTcp && parts.length < 5) continue;
      final pid = int.tryParse(parts.last);
      if (pid == null) continue;
      final remote = parts[2];
      result.add(
        NetConnection(
          protocol: proto,
          local: parts[1],
          remote: remote == '*:*' || remote == '0.0.0.0:0' || remote == '[::]:0'
              ? ''
              : remote,
          state: isTcp ? parts[3] : '',
          pid: pid,
          process: names[pid] ?? '',
        ),
      );
    }
    return result;
  }

  /// Windows `tasklist /fo csv /nh`：首列进程名，次列 PID。
  static Map<int, String> tasklist(String output) {
    final result = <int, String>{};
    final row = RegExp(r'^"([^"]*)","(\d+)"');
    for (final line in output.split('\n')) {
      final match = row.firstMatch(line.trim());
      if (match == null) continue;
      result[int.parse(match.group(2)!)] = match.group(1)!;
    }
    return result;
  }

  /// `arp -an`（macOS）与 `arp -a`（Windows）。返回 IP 到 MAC，MAC 统一为冒号小写。
  static Map<String, String> arp(String output) {
    final result = <String, String>{};
    final mac = RegExp(
      r'([0-9a-f]{1,2}[:-][0-9a-f]{1,2}[:-][0-9a-f]{1,2}[:-][0-9a-f]{1,2}[:-][0-9a-f]{1,2}[:-][0-9a-f]{1,2})',
      caseSensitive: false,
    );
    final ipv4 = RegExp(r'(\d{1,3}(?:\.\d{1,3}){3})');
    for (final line in output.split('\n')) {
      final ip = ipv4.firstMatch(line);
      final hw = mac.firstMatch(line);
      if (ip == null || hw == null) continue;
      final normalized = hw
          .group(1)!
          .toLowerCase()
          .split(RegExp('[:-]'))
          .map((part) => part.padLeft(2, '0'))
          .join(':');
      if (normalized == 'ff:ff:ff:ff:ff:ff' ||
          normalized.startsWith('01:00:5e')) {
        continue;
      }
      result[ip.group(1)!] = normalized;
    }
    return result;
  }

  /// macOS `route -n get default` 或 Windows `route print -4 0.0.0.0`。
  static String? defaultGateway(String output) => defaultRoute(output)?.gateway;

  static DefaultRoute? defaultRoute(String output) {
    final mac = RegExp(r'gateway:\s*(\S+)').firstMatch(output);
    if (mac != null) {
      final ip = InternetAddress.tryParse(mac.group(1)!);
      if (ip == null ||
          ip.isMulticast ||
          ip.isLoopback ||
          ip.address == '0.0.0.0') {
        return null;
      }
      return (
        gateway: ip.address,
        adapter: RegExp(r'interface:\s*(\S+)').firstMatch(output)?.group(1),
      );
    }
    // Windows 永久路由表没有接口列；多张网卡并存时按活动路由跃点数选取。
    DefaultRoute? best;
    int? metric;
    for (final line in output.split('\n')) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 5 || parts[0] != '0.0.0.0' || parts[1] != '0.0.0.0') {
        continue;
      }
      final cost = int.tryParse(parts[4]);
      final adapter = InternetAddress.tryParse(parts[3]);
      if (adapter == null || cost == null || metric != null && cost >= metric) {
        continue;
      }
      // 直连或 VPN 默认路由可能没有可单独测量的网关，不改测其他出口。
      metric = cost;
      final ip = InternetAddress.tryParse(parts[2]);
      best =
          ip == null ||
              ip.address == '0.0.0.0' ||
              ip.isLoopback ||
              ip.isMulticast
          ? null
          : (gateway: ip.address, adapter: adapter.address);
    }
    return best;
  }

  /// `/etc/resolv.conf` 或逐行输出的 DNS 服务器地址。
  static List<String> nameservers(String output) {
    final result = <String>[];
    for (final line in output.split('\n')) {
      final trimmed = line.trim();
      final value = trimmed.startsWith('nameserver')
          ? trimmed.substring('nameserver'.length).trim()
          : trimmed;
      if (InternetAddress.tryParse(value) != null && !result.contains(value)) {
        result.add(value);
      }
    }
    return result;
  }

  /// `22,80,443,8000-8010` 形式的端口表；越界或倒序区间会抛出 [FormatException]。
  static List<int> ports(String spec, {int limit = 65535}) {
    final result = <int>{};
    for (final part in spec.split(RegExp(r'[,，\s]+'))) {
      if (part.isEmpty) continue;
      final range = part.split('-');
      final start = int.tryParse(range.first);
      final end = range.length == 2 ? int.tryParse(range.last) : start;
      if (range.length > 2 ||
          start == null ||
          end == null ||
          start < 1 ||
          end > 65535 ||
          start > end) {
        throw FormatException('端口格式无效：$part');
      }
      for (var port = start; port <= end; port++) {
        result.add(port);
        if (result.length > limit) {
          throw FormatException('端口数量超过 $limit 个');
        }
      }
    }
    if (result.isEmpty) throw const FormatException('请填写端口');
    return result.toList()..sort();
  }

  /// `192.168.1.1-254`、`192.168.1.0/24` 或单个 IPv4，最多 1024 个地址。
  static List<String> ipv4Range(String spec) {
    final text = spec.trim();
    final cidr = RegExp(
      r'^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$',
    ).firstMatch(text);
    if (cidr != null) {
      final base = _ipv4ToInt(cidr.group(1)!);
      final bits = int.parse(cidr.group(2)!);
      if (base == null || bits < 22 || bits > 32) {
        throw const FormatException('网段前缀需在 /22 到 /32 之间');
      }
      final mask = (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF;
      final network = base & mask;
      final size = 1 << (32 - bits);
      if (size <= 2) return [_intToIpv4(base)];
      return [for (var i = 1; i < size - 1; i++) _intToIpv4(network + i)];
    }
    final dash = RegExp(
      r'^(\d{1,3}(?:\.\d{1,3}){3})\s*-\s*(\d{1,3}(?:\.\d{1,3}){3}|\d{1,3})$',
    ).firstMatch(text);
    if (dash != null) {
      final start = _ipv4ToInt(dash.group(1)!);
      final endText = dash.group(2)!;
      final octet = int.tryParse(endText);
      final end = endText.contains('.')
          ? _ipv4ToInt(endText)
          : start == null || octet == null || octet > 255
          ? null
          : (start & 0xFFFFFF00) | octet;
      if (start == null || end == null || end < start) {
        throw FormatException('地址范围无效：$text');
      }
      if (end - start >= 1024) throw const FormatException('一次最多扫描 1024 个地址');
      return [for (var ip = start; ip <= end; ip++) _intToIpv4(ip)];
    }
    if (_ipv4ToInt(text) != null) return [text];
    throw FormatException('地址范围无效：$text');
  }

  static int? _ipv4ToInt(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return null;
    var value = 0;
    for (final part in parts) {
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return null;
      value = (value << 8) | n;
    }
    return value;
  }

  static String _intToIpv4(int value) => [
    (value >> 24) & 0xFF,
    (value >> 16) & 0xFF,
    (value >> 8) & 0xFF,
    value & 0xFF,
  ].join('.');

  /// 支持 `aa:bb:cc:dd:ee:ff`、`aa-bb-...` 与 12 位连写。
  static List<int> mac(String text) {
    final hex = text.replaceAll(RegExp(r'[\s:\-\.]'), '');
    if (!RegExp(r'^[0-9a-fA-F]{12}$').hasMatch(hex)) {
      throw FormatException('MAC 地址格式无效：$text');
    }
    return [
      for (var i = 0; i < 12; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
  }

  static List<NetConnection> _dedupe(List<NetConnection> items) {
    final seen = <String>{};
    return [
      for (final item in items)
        if (seen.add(item.key)) item,
    ];
  }
}

class TraceHop {
  const TraceHop(
    this.hop,
    this.address,
    this.samples, {
    this.notice,
    this.addresses = const [],
    this.raw = '',
  });
  final String? notice;
  final int hop;
  final String? address;
  final List<String> addresses;
  final String raw;

  /// 按原始探测顺序保存。星号是一次缺测，不是 0 毫秒。
  final List<double?> samples;
  List<double> get times => samples.nonNulls.toList();
  String get replies =>
      samples.isEmpty ? '—' : '${samples.nonNulls.length}/${samples.length}';
  String get detail => '第 $hop 跳 · 计时回复 $replies · $raw';
}

class NetConnection {
  const NetConnection({
    required this.protocol,
    required this.local,
    required this.remote,
    required this.state,
    required this.pid,
    required this.process,
  });

  final String protocol;
  final String local;
  final String remote;
  final String state;
  final int pid;
  final String process;

  String get key => '$protocol|$local|$remote|$pid';
}
