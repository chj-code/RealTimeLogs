import 'dart:io';

/// 系统网络命令的输出解析。Windows 输出随系统语言变化，只依赖数字、IP 和
/// `ms` / `TTL` 这类不翻译的记号，不匹配英文或中文提示语。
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
  static TraceHop? traceHop(String line) {
    final match = RegExp(r'^\s*(\d{1,3})\s+(.*)$').firstMatch(line);
    if (match == null) return null;
    final hop = int.parse(match.group(1)!);
    final rest = match.group(2)!;
    String? address;
    for (final token in rest.split(RegExp(r'\s+'))) {
      final ip = ipToken(token);
      if (ip != null) {
        address = ip;
        break;
      }
    }
    final times = [
      for (final m in _ms.allMatches(rest)) ?double.tryParse(m.group(1)!),
    ];
    if (address == null && times.isEmpty && !rest.contains('*')) return null;
    return TraceHop(hop, address, times);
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
  static String? defaultGateway(String output) {
    final mac = RegExp(r'gateway:\s*(\S+)').firstMatch(output);
    if (mac != null) return mac.group(1);
    for (final line in output.split('\n')) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length >= 4 &&
          parts[0] == '0.0.0.0' &&
          parts[1] == '0.0.0.0' &&
          InternetAddress.tryParse(parts[2]) != null) {
        return parts[2];
      }
    }
    return null;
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

  /// 文本或 HEX 输入转字节。HEX 允许空格，按两个字符一个字节。
  static List<int> hexBytes(String text) {
    final hex = text.replaceAll(RegExp(r'\s|0x|,'), '');
    if (hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(hex)) {
      throw const FormatException('HEX 需为成对的十六进制字符');
    }
    return [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
  }

  static String hex(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');

  static List<NetConnection> _dedupe(List<NetConnection> items) {
    final seen = <String>{};
    return [
      for (final item in items)
        if (seen.add(item.key)) item,
    ];
  }
}

class TraceHop {
  const TraceHop(this.hop, this.address, this.times);

  final int hop;

  /// 全部探测超时时为 null。
  final String? address;
  final List<double> times;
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
