import 'dart:io';

import '../core/probe_attempt.dart';
import 'dns_client.dart';

const publicDnsServers = {
  '223.5.5.5': '阿里 DNS',
  '119.29.29.29': '腾讯 DNSPod',
  '114.114.114.114': '114 DNS',
  '1.1.1.1': 'Cloudflare',
  '8.8.8.8': 'Google',
};

/// 只保留主机名。网址中的路径、令牌和参数不进入查询和历史。
String domainHost(String input) {
  final value = input.trim();
  final uri = Uri.tryParse(
    RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(value)
        ? value
        : 'https://$value',
  );
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      value.contains('\\') ||
      (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
    throw const FormatException('请填写域名或不含账号密码的 HTTP、HTTPS 网址');
  }
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (InternetAddress.tryParse(host) != null ||
      RegExp(r'^[0-9.]+$').hasMatch(host)) {
    throw const FormatException('请输入域名。由 IP 反查域名请用「DNS 记录」');
  }
  final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  if (host.length > 253 || !host.split('.').every(label.hasMatch)) {
    throw const FormatException('域名格式无效，国际化域名请使用 xn-- 开头的编码');
  }
  return host;
}

List<String> domainServers(String input) {
  final servers = <String>{};
  for (final item in input.split(RegExp(r'[,，;\s；]+'))) {
    if (item.isEmpty) continue;
    final address = InternetAddress.tryParse(item);
    if (address == null) {
      throw const FormatException('DNS 服务器请填 IP 地址，多个地址用逗号分隔');
    }
    servers.add(address.address);
  }
  if (servers.length > 4) throw const FormatException('最多可添加 4 个 DNS 服务器');
  return servers.toList();
}

/// 只接收本域名或其别名链上的地址。应答中无关的地址和附加记录不能计入结果。
Future<Set<String>> resolveDomainRecords(
  String host,
  DnsType type,
  Future<DnsResponse> Function(String name) query, {
  void Function(String)? onStep,
}) async {
  String key(String name) =>
      name.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  var name = key(host);
  final visited = <String>{};
  while (true) {
    final watch = Stopwatch()..start();
    final response = await query(name);
    final transport = response.viaTcp ? 'UDP → TCP' : 'UDP';
    onStep?.call(
      '$name · ${type.label} · $transport · ${response.rcodeLabel} · ${(watch.elapsedMicroseconds / 1000).toStringAsFixed(2)} ms',
    );
    if (response.rcode != 0) throw FormatException(response.rcodeLabel);
    final queried = name;
    while (true) {
      final records = response.answers.where((r) => key(r.name) == name);
      final addresses = <String>{};
      for (final record in records.where((r) => r.type == type.code)) {
        final ip = InternetAddress.tryParse(record.data);
        if (ip != null &&
            ip.type ==
                (type == DnsType.a
                    ? InternetAddressType.IPv4
                    : InternetAddressType.IPv6)) {
          if (addresses.add(ip.address)) {
            onStep?.call(
              '$name → ${ip.address} · ${type.label} · TTL ${record.ttl} 秒',
            );
          }
        }
      }
      if (addresses.isNotEmpty) return addresses;
      final alias = records
          .where((r) => r.type == DnsType.cname.code)
          .firstOrNull;
      if (alias == null) {
        if (queried == name) return addresses;
        break; // 只返回了 CNAME，继续向同一解析器查询目标。
      }
      if (!visited.add(name) || visited.length > 12) {
        throw const FormatException('域名别名循环或过长');
      }
      final next = domainHost(alias.data);
      onStep?.call('$name → $next · CNAME · TTL ${alias.ttl} 秒');
      name = next;
    }
  }
}

typedef DomainSource = ({String? server, DnsType? type});

extension DomainSourceLabel on DomainSource {
  String get label => server == null ? '本机系统' : '$server · ${type!.label}';
}

typedef DomainResolver =
    Future<Set<String>> Function(
      String host,
      DomainSource source,
      Duration timeout,
      ProbeAttempt attempt,
    );

Future<Set<String>> resolveDomain(
  String host,
  DomainSource source,
  Duration timeout,
  ProbeAttempt attempt, {
  void Function(String)? onStep,
}) async {
  if (source.server == null) {
    return {for (final ip in await InternetAddress.lookup(host)) ip.address};
  }
  return resolveDomainRecords(host, source.type!, (name) {
    if (!attempt.active) throw StateError('已停止');
    return DnsClient.query(
      name,
      source.type!,
      source.server!,
      timeout: timeout,
      attempt: attempt,
    );
  }, onStep: onStep);
}

/// 每轮并发查询，每个来源持有独立的取消句柄。慢来源不会覆盖已收到的地址。
class DomainRound {
  DomainRound(List<String> servers)
    : pending = {
        (server: null, type: null),
        for (final server in servers)
          for (final type in [DnsType.a, DnsType.aaaa])
            (server: server, type: type),
      };
  final Set<DomainSource> pending;
  final timings = <String, double>{};
  final steps = <String, List<String>>{};
  final records = <String, Set<String>>{};
  final addresses = <String, Set<String>>{};
  final errors = <String, String>{};
  final empty = <String>[];

  Future<void> run(
    String host,
    Duration timeout,
    ProbeAttempt parent,
    DomainResolver? resolve,
  ) async {
    final children = <ProbeAttempt>[];
    parent.attach(() {
      for (final child in children) {
        child.cancel();
      }
    });
    await Future.wait(
      pending.toList().map((source) async {
        final started = Stopwatch()..start();
        final child = ProbeAttempt();
        children.add(child);
        try {
          final result = await child.run(
            timeout,
            () => resolve != null
                ? resolve(host, source, timeout, child)
                : resolveDomain(
                    host,
                    source,
                    timeout,
                    child,
                    onStep: (step) {
                      if (parent.active && child.active) {
                        (steps[source.label] ??= []).add(step);
                      }
                    },
                  ),
          );
          if (!parent.active) return;
          records[source.label] = result;
          if (result.isEmpty) empty.add(source.label);
          for (final ip in result) {
            (addresses[ip] ??= {}).add(source.server ?? '本机系统');
          }
        } catch (e) {
          if (parent.active) {
            errors[source.label] = e is FormatException
                ? e.message
                : e.toString();
          }
        } finally {
          if (parent.active) {
            timings[source.label] = started.elapsedMicroseconds / 1000;
            pending.remove(source);
          }
        }
      }),
    );
  }
}
