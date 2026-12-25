import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/probe_attempt.dart';

enum DnsType {
  a(1),
  ns(2),
  cname(5),
  soa(6),
  ptr(12),
  mx(15),
  txt(16),
  aaaa(28),
  srv(33),
  any(255);

  const DnsType(this.code);
  final int code;

  String get label => name.toUpperCase();

  static String labelOf(int code) {
    for (final type in values) {
      if (type.code == code) return type.label;
    }
    return 'TYPE$code';
  }
}

class DnsRecord {
  const DnsRecord(this.name, this.type, this.ttl, this.data);

  final String name;
  final int type;
  final int ttl;
  final String data;

  String get typeLabel => DnsType.labelOf(type);
}

class DnsResponse {
  const DnsResponse({
    required this.id,
    required this.rcode,
    required this.truncated,
    this.viaTcp = false,
    required this.answers,
    required this.authority,
    required this.additional,
  });

  final int id;
  final int rcode;
  final bool truncated;
  final bool viaTcp;
  final List<DnsRecord> answers;
  final List<DnsRecord> authority;
  final List<DnsRecord> additional;

  List<DnsRecord> get all => [...answers, ...authority, ...additional];

  String get rcodeLabel => switch (rcode) {
    0 => 'NOERROR',
    1 => 'FORMERR',
    2 => 'SERVFAIL',
    3 => 'NXDOMAIN（域名不存在）',
    4 => 'NOTIMP',
    5 => 'REFUSED（服务器拒绝）',
    _ => 'RCODE $rcode',
  };
}

/// 最小 DNS 报文编解码（RFC 1035），供查询与 mDNS 发现复用。
abstract final class DnsCodec {
  static Uint8List query(
    String name,
    int type, {
    int? id,
    bool recursion = true,
    bool unicastResponse = false,
  }) {
    final builder = BytesBuilder();
    final txId = id ?? Random().nextInt(0xFFFF);
    builder.add([
      txId >> 8,
      txId & 0xFF,
      recursion ? 0x01 : 0x00,
      0x00,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      0,
    ]);
    builder.add(encodeName(name));
    final qclass = unicastResponse ? 0x8001 : 0x0001;
    builder.add([type >> 8, type & 0xFF, qclass >> 8, qclass & 0xFF]);
    return builder.toBytes();
  }

  static List<int> encodeName(String name) {
    final out = <int>[];
    for (final label in name.split('.')) {
      if (label.isEmpty) continue;
      final bytes = label.codeUnits;
      if (bytes.length > 63) throw FormatException('域名标签过长：$label');
      out
        ..add(bytes.length)
        ..addAll(bytes);
    }
    out.add(0);
    return out;
  }

  /// IPv4 / IPv6 转反向解析域名。
  static String reverseName(String ip) {
    final address = InternetAddress.tryParse(ip);
    if (address == null) throw FormatException('不是有效的 IP：$ip');
    if (address.type == InternetAddressType.IPv4) {
      return '${ip.split('.').reversed.join('.')}.in-addr.arpa';
    }
    final nibbles = <String>[];
    for (final byte in address.rawAddress) {
      nibbles
        ..add((byte >> 4).toRadixString(16))
        ..add((byte & 0xF).toRadixString(16));
    }
    return '${nibbles.reversed.join('.')}.ip6.arpa';
  }

  /// UDP 数据可能在一条记录中间截断。先读报头，返回 null 让客户端用 TCP 重查。
  static DnsResponse? decodeUdpReply(Uint8List data) {
    if (data.length < 12) throw const FormatException('DNS 响应过短');
    if (data[2] & 0x02 != 0) return null;
    return decode(data);
  }

  static DnsResponse decode(Uint8List data, {bool viaTcp = false}) {
    if (data.length < 12) throw const FormatException('DNS 响应过短');
    final view = ByteData.sublistView(data);
    final id = view.getUint16(0);
    final flags = view.getUint16(2);
    final qd = view.getUint16(4);
    final an = view.getUint16(6);
    final ns = view.getUint16(8);
    final ar = view.getUint16(10);
    var offset = 12;
    for (var i = 0; i < qd; i++) {
      offset = _readName(data, offset).$2 + 4;
    }
    List<DnsRecord> section(int count) {
      final records = <DnsRecord>[];
      for (var i = 0; i < count; i++) {
        final (name, next) = _readName(data, offset);
        if (next + 10 > data.length) throw const FormatException('DNS 记录被截断');
        final type = view.getUint16(next);
        final ttl = view.getUint32(next + 4);
        final length = view.getUint16(next + 8);
        final start = next + 10;
        if (start + length > data.length) {
          throw const FormatException('DNS 记录被截断');
        }
        records.add(
          DnsRecord(name, type, ttl, _rdata(data, view, type, start, length)),
        );
        offset = start + length;
      }
      return records;
    }

    return DnsResponse(
      id: id,
      rcode: flags & 0xF,
      truncated: flags & 0x0200 != 0,
      viaTcp: viaTcp,
      answers: section(an),
      authority: section(ns),
      additional: section(ar),
    );
  }

  static String _rdata(
    Uint8List data,
    ByteData view,
    int type,
    int start,
    int length,
  ) {
    switch (type) {
      case 1 when length == 4:
        return data.sublist(start, start + 4).join('.');
      case 28 when length == 16:
        return InternetAddress.fromRawAddress(
          data.sublist(start, start + 16),
        ).address;
      case 2 || 5 || 12:
        return _readName(data, start).$1;
      case 15:
        return '${view.getUint16(start)} ${_readName(data, start + 2).$1}';
      case 33:
        return '优先级 ${view.getUint16(start)} 权重 ${view.getUint16(start + 2)} '
            '端口 ${view.getUint16(start + 4)} → ${_readName(data, start + 6).$1}';
      case 16:
        final parts = <String>[];
        var i = start;
        while (i < start + length) {
          final len = data[i];
          parts.add(
            String.fromCharCodes(
              data.sublist(i + 1, min(i + 1 + len, start + length)),
            ),
          );
          i += len + 1;
        }
        return parts.map((p) => '"$p"').join(' ');
      case 6:
        final (mname, a) = _readName(data, start);
        final (rname, b) = _readName(data, a);
        return '$mname $rname 序列号 ${view.getUint32(b)} 刷新 ${view.getUint32(b + 4)} '
            '重试 ${view.getUint32(b + 8)} 过期 ${view.getUint32(b + 12)} 最小TTL ${view.getUint32(b + 16)}';
      default:
        return data
            .sublist(start, start + length)
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(' ');
    }
  }

  static (String, int) _readName(Uint8List data, int offset) {
    final labels = <String>[];
    var position = offset;
    int? end;
    var jumps = 0;
    while (true) {
      if (position >= data.length) throw const FormatException('DNS 名称越界');
      final len = data[position];
      if (len == 0) {
        position++;
        break;
      }
      if (len & 0xC0 == 0xC0) {
        if (position + 1 >= data.length) {
          throw const FormatException('DNS 名称越界');
        }
        end ??= position + 2;
        position = ((len & 0x3F) << 8) | data[position + 1];
        if (++jumps > 64) throw const FormatException('DNS 名称压缩循环');
        continue;
      }
      if (position + 1 + len > data.length) {
        throw const FormatException('DNS 名称越界');
      }
      labels.add(
        String.fromCharCodes(data.sublist(position + 1, position + 1 + len)),
      );
      position += len + 1;
    }
    return (labels.isEmpty ? '.' : labels.join('.'), end ?? position);
  }
}

abstract final class DnsClient {
  static Uri? encryptedServer(String text) {
    final u = Uri.tryParse(text);
    if (u == null ||
        u.host.isEmpty ||
        u.userInfo.isNotEmpty ||
        u.hasFragment ||
        !['https', 'tls'].contains(u.scheme) ||
        (u.hasPort && (u.port < 1 || u.port > 65535))) {
      return null;
    }
    if (u.scheme == 'tls' && (u.hasQuery || u.path.isNotEmpty)) return null;
    return u;
  }

  static Future<DnsResponse> _https(
    Uri uri,
    Uint8List packet,
    Duration timeout,
    ProbeAttempt? attempt,
  ) async {
    final client = HttpClient()..connectionTimeout = timeout;
    attempt?.attach(() => client.close(force: true));
    try {
      final request = await client.postUrl(uri);
      request.followRedirects = false;
      request.headers.set('accept', 'application/dns-message');
      request.headers.set('content-type', 'application/dns-message');
      request.add(packet);
      final result = await request.close().timeout(timeout);
      if (result.statusCode != 200 ||
          result.headers.contentType?.mimeType != 'application/dns-message') {
        throw FormatException('DoH 未返回 DNS 报文，HTTP ${result.statusCode}');
      }
      final data = BytesBuilder();
      await for (final chunk in result.timeout(timeout)) {
        if (data.length + chunk.length > 65535) {
          throw const FormatException('DNS 响应过大');
        }
        data.add(chunk);
      }
      final reply = DnsCodec.decode(data.takeBytes());
      if (reply.id != ByteData.sublistView(packet).getUint16(0) ||
          reply.truncated) {
        throw const FormatException('DoH 响应不完整或编号不匹配');
      }
      return reply;
    } finally {
      client.close(force: true);
    }
  }

  /// 先走 UDP，响应带截断标志时改用 TCP 重查。
  static Future<DnsResponse> query(
    String name,
    DnsType type,
    String server, {
    Duration timeout = const Duration(seconds: 3),
    ProbeAttempt? attempt,
  }) async {
    final uri = encryptedServer(server);
    if (uri != null) {
      final packet = DnsCodec.query(name, type.code);
      if (uri.scheme == 'https') return _https(uri, packet, timeout, attempt);
      return _tcp(
        packet,
        uri.host,
        timeout,
        attempt,
        tlsPort: uri.hasPort ? uri.port : 853,
      );
    }
    final address = InternetAddress.tryParse(server);
    if (address == null) throw FormatException('DNS 服务器需为 IP：$server');
    final packet = DnsCodec.query(name, type.code);
    final response = await _udp(packet, address, timeout, attempt);
    if (response != null) return response;
    return _tcp(packet, address, timeout, attempt);
  }

  static Future<DnsResponse?> _udp(
    Uint8List packet,
    InternetAddress server,
    Duration timeout,
    ProbeAttempt? attempt,
  ) async {
    final socket = await RawDatagramSocket.bind(
      server.type == InternetAddressType.IPv6
          ? InternetAddress.anyIPv6
          : InternetAddress.anyIPv4,
      0,
    );
    final id = (packet[0] << 8) | packet[1];
    final completer = Completer<DnsResponse?>();
    var waiting = false;
    attempt?.attach(() {
      if (waiting && !completer.isCompleted) {
        completer.completeError(const SocketException('已停止查询'));
      }
      socket.close();
    });
    socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null ||
            completer.isCompleted ||
            datagram.port != 53 ||
            datagram.address != server) {
          return;
        }
        try {
          final data = datagram.data;
          if (data.length < 2 ||
              ByteData.sublistView(data).getUint16(0) != id) {
            return;
          }
          completer.complete(DnsCodec.decodeUdpReply(data));
        } catch (e) {
          completer.completeError(e);
        }
      },
      onError: (Object e) {
        if (!completer.isCompleted) completer.completeError(e);
      },
    );
    try {
      if (socket.send(packet, server, 53) == 0) {
        throw const SocketException('DNS 请求未发出');
      }
      waiting = true;
      return await completer.future.timeout(
        timeout,
        onTimeout: () =>
            throw TimeoutException('DNS 服务器 ${server.address} 无响应'),
      );
    } finally {
      waiting = false;
      socket.close();
    }
  }

  static Future<DnsResponse> _tcp(
    Uint8List packet,
    Object server,
    Duration timeout,
    ProbeAttempt? attempt, {
    int? tlsPort,
  }) async {
    if (attempt?.active == false) throw StateError('查询已停止');
    final socket = tlsPort == null
        ? await Socket.connect(server, 53, timeout: timeout)
        : await SecureSocket.connect(server, tlsPort, timeout: timeout);
    attempt?.attach(socket.destroy);
    try {
      socket.add([packet.length >> 8, packet.length & 0xFF, ...packet]);
      final buffer = BytesBuilder();
      await for (final chunk in socket.timeout(timeout)) {
        buffer.add(chunk);
        final bytes = buffer.toBytes();
        if (bytes.length >= 2) {
          final length = (bytes[0] << 8) | bytes[1];
          if (bytes.length >= length + 2) {
            final reply = DnsCodec.decode(
              Uint8List.sublistView(bytes, 2, length + 2),
              viaTcp: true,
            );
            if (reply.id != ByteData.sublistView(packet).getUint16(0) ||
                reply.truncated) {
              throw const FormatException('DNS TCP 响应不完整或编号不匹配');
            }
            return reply;
          }
        }
      }
      throw const SocketException('DNS 服务器提前关闭了 TCP 连接');
    } finally {
      socket.destroy();
    }
  }
}
