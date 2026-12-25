import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/net_probes.dart';
import 'domain_lookup.dart';

typedef RegistrationResult = ({String target, String server, String text});

/// 注册信息按域名查询。网址中的端口、路径和参数不发给注册局，也不写入历史。
String registrationHost(String input) {
  final value = input.trim();
  final ip = InternetAddress.tryParse(value);
  if (ip != null) return ip.address;
  // 带协议或端口的 IP 网址、方括号 IPv6。
  final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
  if (uri != null && uri.userInfo.isEmpty) {
    final literal = InternetAddress.tryParse(uri.host);
    if (literal != null) return literal.address;
  }
  final host = domainHost(value);
  if (!host.contains('.')) throw const FormatException('请输入完整域名或 IP 地址');
  return host;
}

class RegistrationLookup {
  const RegistrationLookup({this.fetch, this.whois});

  /// null 仅表示注册局明确返回 404，网络故障不能被当作未注册。
  final Future<Map<String, dynamic>?> Function(Uri)? fetch;
  final Future<({String server, String text})> Function(String)? whois;

  Future<Map<String, dynamic>?> _fetch(Uri uri, Duration timeout) async {
    if (fetch case final custom?) return custom(uri).timeout(timeout);
    final client = HttpClient()..connectionTimeout = timeout;
    Future<Map<String, dynamic>?> read() async {
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/rdap+json, application/json',
      );
      request.followRedirects = false;
      final response = await request.close();
      if (response.statusCode == 404) return null;
      if (response.statusCode == 429) throw StateError('注册服务查询过于频繁，请稍后再试');
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final bytes = BytesBuilder();
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw const FormatException('注册服务响应过大');
        }
        bytes.add(chunk);
      }
      final data = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (data is! Map<String, dynamic>) {
        throw const FormatException('注册服务响应无效');
      }
      return data;
    }

    try {
      return await read().timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<Uri?> _registry(String suffix, Duration timeout) async {
    // 常用注册局可直接请求，避免仅因 IANA 目录不可达而查询失败。
    if (suffix == 'com' || suffix == 'net') {
      return Uri.https('rdap.verisign.com', '/$suffix/v1/');
    }
    final directory = await _fetch(
      Uri.https('data.iana.org', '/rdap/dns.json'),
      timeout,
    );
    if (directory?['services'] case List services) {
      for (final service in services) {
        if (service case [List names, List urls] when names.contains(suffix)) {
          for (final url in urls.whereType<String>()) {
            final base = Uri.tryParse(url.endsWith('/') ? url : '$url/');
            if (base != null &&
                base.scheme == 'https' &&
                base.host.isNotEmpty) {
              return base;
            }
          }
        }
      }
    }
    return null;
  }

  Future<RegistrationResult> lookup(
    String input, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    // 目录、注册局和 WHOIS 回退共用一个查询时限。
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) throw TimeoutException('查询超时', timeout);
      return left;
    }

    final host = registrationHost(input);
    if (InternetAddress.tryParse(host) != null) {
      return _legacy(host, remaining());
    }
    final labels = host.split('.');
    final suffix = labels.last;
    // 常见分级注册后缀保留三段，避免把 co.uk 等后缀当作用户的注册域名。
    const categories = {'co', 'com', 'net', 'org', 'gov', 'edu', 'ac'};
    final grouped =
        suffix.length == 2 &&
        labels.length >= 3 &&
        categories.contains(labels[labels.length - 2]);
    final last = labels.length - (grouped ? 3 : 2);
    final domain = labels.skip(last).join('.');
    Uri? base;
    try {
      base = await _registry(suffix, remaining());
    } on TimeoutException {
      rethrow;
    } on Exception {
      // 目录不可达时仍可使用 WHOIS。
    }
    if (base == null) return _legacy(domain, remaining());
    // .com / .net 直接查注册域名。其他后缀最多在明确无匹配时再尝试两级父域。
    final first = suffix == 'com' || suffix == 'net' ? last : max(0, last - 2);
    for (var i = first; i <= last; i++) {
      final target = labels.skip(i).join('.');
      try {
        final data = await _fetch(base.resolve('domain/$target'), remaining());
        if (data != null) {
          return (
            target: target,
            server: '${base.host} · RDAP',
            text: _summary(target, data),
          );
        }
      } on TimeoutException {
        rethrow;
      } on Exception {
        return _legacy(domain, remaining());
      }
    }
    throw StateError('未查到 $host 对应的域名注册记录');
  }

  Future<RegistrationResult> _legacy(String target, Duration timeout) async {
    final result = whois == null
        ? await Whois.lookup(target, timeout: timeout)
        : await whois!(target).timeout(timeout);
    final body = result.text.trim();
    final missing = RegExp(
      r'^[ \t]*(?:[%#][ \t]*)?(?:no match\b|not found\b|no data found\b|no entries found\b|no object found\b|no such domain\b|domain not found\b|the queried object does not exist\b)',
      caseSensitive: false,
      multiLine: true,
    );
    if (body.isEmpty || missing.hasMatch(body)) {
      throw StateError('未查到 $target 的注册记录');
    }
    if (result.server == 'whois.iana.org' &&
        InternetAddress.tryParse(target) == null) {
      throw StateError('该域名后缀暂无可用的公开注册服务');
    }
    return (target: target, server: '${result.server} · WHOIS', text: body);
  }

  static String _summary(String target, Map<String, dynamic> data) {
    if (data['objectClassName'] != 'domain' ||
        data['ldhName']?.toString().toLowerCase().replaceFirst(
              RegExp(r'\.$'),
              '',
            ) !=
            target) {
      throw const FormatException('注册局返回的记录与查询域名不匹配');
    }
    final fields = <String, String>{};
    if (data['entities'] case List entities) {
      for (final entity in entities) {
        if (entity case {
          'roles': List roles,
          'vcardArray': [_, List props],
        } when roles.contains('registrar')) {
          for (final prop in props) {
            if (prop case ['fn', _, _, String name]) fields['注册商'] = name;
          }
        }
      }
    }
    const dates = {
      'registration': '注册时间',
      'expiration': '注册局到期时间',
      'last changed': '更新时间',
    };
    if (data['events'] case List events) {
      for (final event in events) {
        if (event case {
          'eventAction': String action,
          'eventDate': String date,
        }) {
          final label = dates[action];
          if (label != null) fields[label] = date;
        }
      }
    }
    if (data['status'] case List states when states.isNotEmpty) {
      fields['域名状态'] = states.join('、');
    }
    if (data['nameservers'] case List servers) {
      final names = [
        for (final server in servers)
          if (server case {'ldhName': String name}) name.toLowerCase(),
      ];
      if (names.isNotEmpty) fields['权威 DNS'] = names.join('、');
    }
    if (fields.isEmpty) return '注册局已确认该域名，未公开更多信息。';
    return fields.entries.map((e) => '${e.key}：${e.value}').join('\n');
  }
}
