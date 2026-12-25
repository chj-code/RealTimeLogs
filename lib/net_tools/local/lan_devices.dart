import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../shared/hex_bytes.dart';
import '../../shared/mqtt_lite.dart';
import '../core/net_parsers.dart';
import '../core/net_probes.dart';
import '../core/net_system.dart';

// ───────────────────────────── 通用收发 ─────────────────────────────

class LanHttpResult {
  LanHttpResult(this.status, this.reason, this.headers, this.body, this.ms);

  final int status;
  final String reason;
  final Map<String, String> headers;
  final List<int> body;
  final double ms;

  String get text => utf8.decode(body, allowMalformed: true);

  /// JSON 自动缩进，其余原样返回。
  String get pretty {
    final raw = text;
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } catch (_) {
      return raw;
    }
  }

  Object? get json {
    try {
      return jsonDecode(text);
    } catch (_) {
      return null;
    }
  }
}

Future<LanHttpResult> lanHttp(
  String method,
  Uri uri, {
  Map<String, String> headers = const {},
  List<int>? body,
  Duration timeout = const Duration(seconds: 5),
  int maxBytes = 256 * 1024,
}) async {
  final client = HttpClient()
    ..connectionTimeout = timeout
    ..badCertificateCallback = ((_, _, _) => true)
    ..userAgent = 'FlutterAppConsole-NetTools';
  final watch = Stopwatch()..start();
  try {
    final request = await client.openUrl(method, uri).timeout(timeout);
    headers.forEach(request.headers.set);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close().timeout(timeout);
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length >= maxBytes) break;
    }
    final map = <String, String>{};
    response.headers.forEach((name, values) => map[name] = values.join(', '));
    return LanHttpResult(
      response.statusCode,
      response.reasonPhrase,
      map,
      bytes,
      watch.elapsedMicroseconds / 1000,
    );
  } finally {
    client.close(force: true);
  }
}

/// 发送后收集回复，直到对端关闭或 [wait] 内没有新数据。
Future<List<int>> tcpExchange(
  String host,
  int port,
  List<int> payload, {
  Duration wait = const Duration(seconds: 2),
  Duration connectTimeout = const Duration(seconds: 4),
}) async {
  final socket = await Socket.connect(host, port, timeout: connectTimeout);
  final received = <int>[];
  final done = Completer<void>();
  Timer? idle;
  void arm() {
    idle?.cancel();
    idle = Timer(wait, () {
      if (!done.isCompleted) done.complete();
    });
  }

  socket.listen(
    (data) {
      received.addAll(data);
      arm();
    },
    onError: (_) {
      if (!done.isCompleted) done.complete();
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
  );
  if (payload.isNotEmpty) socket.add(payload);
  await socket.flush();
  arm();
  await done.future;
  idle?.cancel();
  socket.destroy();
  return received;
}

Future<List<Datagram>> udpExchange(
  String host,
  int port,
  List<int> payload, {
  Duration wait = const Duration(seconds: 2),
}) async {
  final target =
      InternetAddress.tryParse(host) ??
      (await InternetAddress.lookup(host)).first;
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0)
    ..broadcastEnabled = true;
  final replies = <Datagram>[];
  socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    final d = socket.receive();
    if (d != null) replies.add(d);
  });
  socket.send(payload, target, port);
  await Future<void>.delayed(wait);
  socket.close();
  return replies;
}

/// 文本里的 \r \n \t \f \xHH 转义；以 hex: 开头时按十六进制解析。
List<int> parsePayload(String text) {
  if (text.trimLeft().toLowerCase().startsWith('hex:')) {
    return HexBytes.parse(text.trimLeft().substring(4));
  }
  final out = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (c != r'\' || i == text.length - 1) {
      out.write(c);
      continue;
    }
    final n = text[++i];
    switch (n) {
      case 'r':
        out.write('\r');
      case 'n':
        out.write('\n');
      case 't':
        out.write('\t');
      case 'f':
        out.write('\f');
      case 'x' when i + 2 < text.length:
        final code = int.tryParse(text.substring(i + 1, i + 3), radix: 16);
        if (code == null) {
          out.write(r'\x');
        } else {
          out.writeCharCode(code);
          i += 2;
        }
      default:
        out.write(n);
    }
  }
  return utf8.encode(out.toString());
}

String describeBytes(List<int> bytes) {
  if (bytes.isEmpty) return '（无回复）';
  final text = utf8.decode(bytes, allowMalformed: true);
  final printable = text.runes.every(
    (r) => r == 9 || r == 10 || r == 13 || (r >= 32 && r != 0xFFFD),
  );
  return printable
      ? '${bytes.length} 字节：\n$text'
      : '${bytes.length} 字节（HEX）：\n${HexBytes.format(bytes)}';
}

// ───────────────────────────── SNMP ─────────────────────────────

/// SNMP v1 / v2c GET，用于读取打印机、路由器、NAS 的系统信息。
abstract final class SnmpClient {
  static List<int> _len(int n) => n < 0x80
      ? [n]
      : n < 0x100
      ? [0x81, n]
      : [0x82, n >> 8, n & 0xFF];

  static List<int> _tlv(int tag, List<int> value) => [
    tag,
    ..._len(value.length),
    ...value,
  ];

  static List<int> _int(int v) {
    final bytes = <int>[];
    var x = v;
    do {
      bytes.insert(0, x & 0xFF);
      x >>= 8;
    } while (x != 0 && x != -1);
    if (v >= 0 && bytes.first & 0x80 != 0) bytes.insert(0, 0);
    if (v < 0 && bytes.first & 0x80 == 0) bytes.insert(0, 0xFF);
    return _tlv(0x02, bytes);
  }

  static List<int> encodeOid(String oid) {
    final parts = oid.split('.').where((p) => p.isNotEmpty).map(int.parse);
    final list = parts.toList();
    final out = <int>[40 * list[0] + list[1]];
    for (final sub in list.skip(2)) {
      final chunk = <int>[sub & 0x7F];
      var v = sub >> 7;
      while (v > 0) {
        chunk.insert(0, (v & 0x7F) | 0x80);
        v >>= 7;
      }
      out.addAll(chunk);
    }
    return out;
  }

  static String decodeOid(List<int> bytes) {
    if (bytes.isEmpty) return '';
    final parts = <int>[bytes[0] ~/ 40, bytes[0] % 40];
    var v = 0;
    for (final b in bytes.skip(1)) {
      v = (v << 7) | (b & 0x7F);
      if (b & 0x80 == 0) {
        parts.add(v);
        v = 0;
      }
    }
    return parts.join('.');
  }

  static List<int> request(
    List<String> oids, {
    String community = 'public',
    int version = 1,
    int requestId = 1,
  }) {
    final binds = <int>[
      for (final oid in oids)
        ..._tlv(0x30, [..._tlv(0x06, encodeOid(oid)), 0x05, 0x00]),
    ];
    final pdu = _tlv(0xA0, [
      ..._int(requestId),
      ..._int(0),
      ..._int(0),
      ..._tlv(0x30, binds),
    ]);
    return _tlv(0x30, [
      ..._int(version),
      ..._tlv(0x04, utf8.encode(community)),
      ...pdu,
    ]);
  }

  /// 返回 OID → 值；不存在的对象不出现在结果中。
  static Map<String, Object> decode(Uint8List data) {
    var offset = 0;
    (int, Uint8List) next() {
      final tag = data[offset++];
      var length = data[offset++];
      if (length & 0x80 != 0) {
        final count = length & 0x7F;
        length = 0;
        for (var i = 0; i < count; i++) {
          length = (length << 8) | data[offset++];
        }
      }
      final value = Uint8List.sublistView(data, offset, offset + length);
      return (tag, value);
    }

    void enter() => next();

    int readInt() {
      final (_, v) = next();
      offset += v.length;
      var n = v.isNotEmpty && v[0] & 0x80 != 0 ? -1 : 0;
      for (final b in v) {
        n = (n << 8) | b;
      }
      return n;
    }

    enter();
    readInt();
    final (_, community) = next();
    offset += community.length;
    enter();
    readInt();
    final error = readInt();
    readInt();
    if (error != 0 && error != 2) throw StateError('SNMP 错误码 $error');
    final (_, binds) = next();
    final end = offset + binds.length;
    final result = <String, Object>{};
    while (offset < end) {
      enter();
      final (_, oidBytes) = next();
      offset += oidBytes.length;
      final oid = decodeOid(oidBytes);
      final (tag, value) = next();
      offset += value.length;
      final decoded = switch (tag) {
        0x02 => () {
          var n = value.isNotEmpty && value[0] & 0x80 != 0 ? -1 : 0;
          for (final b in value) {
            n = (n << 8) | b;
          }
          return n;
        }(),
        0x41 || 0x42 || 0x46 => value.fold<int>(0, (n, b) => (n << 8) | b),
        0x43 => _ticks(value.fold<int>(0, (n, b) => (n << 8) | b)),
        0x40 => value.join('.'),
        0x06 => decodeOid(value),
        0x04 => _octets(value),
        _ => null,
      };
      if (decoded != null) result[oid] = decoded;
    }
    return result;
  }

  static String _octets(List<int> value) {
    final text = utf8.decode(value, allowMalformed: true);
    final printable = text.runes.every(
      (r) => r == 9 || r == 10 || r == 13 || (r >= 32 && r != 0xFFFD),
    );
    return printable ? text.trim() : HexBytes.format(value);
  }

  static String _ticks(int ticks) {
    final s = ticks ~/ 100;
    return '${s ~/ 86400} 天 ${(s % 86400) ~/ 3600} 时 ${(s % 3600) ~/ 60} 分';
  }

  static Future<Map<String, Object>> get(
    String host,
    List<String> oids, {
    String community = 'public',
    Duration timeout = const Duration(seconds: 2),
  }) async {
    Object? lastError;
    for (final version in const [1, 0]) {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      try {
        final completer = Completer<Map<String, Object>>();
        socket.listen((event) {
          if (event != RawSocketEvent.read || completer.isCompleted) return;
          final d = socket.receive();
          if (d == null) return;
          try {
            completer.complete(decode(d.data));
          } catch (e) {
            completer.completeError(e);
          }
        });
        socket.send(
          request(oids, community: community, version: version),
          InternetAddress(host),
          161,
        );
        return await completer.future.timeout(timeout);
      } catch (e) {
        lastError = e;
      } finally {
        socket.close();
      }
    }
    throw lastError is TimeoutException
        ? TimeoutException('SNMP 无响应（设备未开启 SNMP 或团体名不对）')
        : lastError!;
  }
}

// ───────────────────────────── IPP ─────────────────────────────

class IppResponse {
  IppResponse(this.status, this.attributes);

  final int status;
  final Map<String, List<Object>> attributes;

  String? first(String name) {
    final v = attributes[name];
    return v == null || v.isEmpty ? null : '${v.first}';
  }
}

/// IPP Get-Printer-Attributes：读取打印机型号、状态和耗材余量。
abstract final class IppClient {
  static const requested = [
    'printer-name',
    'printer-make-and-model',
    'printer-info',
    'printer-location',
    'printer-state',
    'printer-state-reasons',
    'printer-state-message',
    'printer-firmware-string-version',
    'printer-uri-supported',
    'printer-is-accepting-jobs',
    'queued-job-count',
    'marker-names',
    'marker-levels',
    'marker-colors',
    'marker-types',
    'document-format-supported',
    'color-supported',
    'sides-supported',
    'printer-uuid',
  ];

  static List<int> _attr(int tag, String name, String value) {
    final n = utf8.encode(name);
    final v = utf8.encode(value);
    return [
      tag,
      n.length >> 8,
      n.length & 0xFF,
      ...n,
      v.length >> 8,
      v.length & 0xFF,
      ...v,
    ];
  }

  static List<int> request(String printerUri, {int requestId = 1}) => [
    0x01,
    0x01,
    0x00,
    0x0B,
    (requestId >> 24) & 0xFF,
    (requestId >> 16) & 0xFF,
    (requestId >> 8) & 0xFF,
    requestId & 0xFF,
    0x01,
    ..._attr(0x47, 'attributes-charset', 'utf-8'),
    ..._attr(0x48, 'attributes-natural-language', 'en'),
    ..._attr(0x45, 'printer-uri', printerUri),
    for (var i = 0; i < requested.length; i++)
      ..._attr(0x44, i == 0 ? 'requested-attributes' : '', requested[i]),
    0x03,
  ];

  static IppResponse decode(Uint8List data) {
    if (data.length < 8) throw const FormatException('IPP 响应过短');
    final status = (data[2] << 8) | data[3];
    final attrs = <String, List<Object>>{};
    var offset = 8;
    var last = '';
    var depth = 0;
    int u16() {
      final v = (data[offset] << 8) | data[offset + 1];
      offset += 2;
      return v;
    }

    while (offset < data.length) {
      final tag = data[offset++];
      if (tag == 0x03) break;
      if (tag < 0x10) continue;
      final nameLength = u16();
      final name = utf8.decode(data.sublist(offset, offset + nameLength));
      offset += nameLength;
      final length = u16();
      final value = Uint8List.sublistView(data, offset, offset + length);
      offset += length;
      if (tag == 0x34) depth++;
      if (tag == 0x37) depth--;
      if (depth > 0 || tag == 0x37 || tag == 0x4A) continue;
      if (name.isNotEmpty) last = name;
      final Object decoded = switch (tag) {
        0x21 ||
        0x23 when length == 4 => ByteData.sublistView(value).getInt32(0),
        0x22 => value.isNotEmpty && value[0] != 0,
        0x33 when length == 8 =>
          '${ByteData.sublistView(value).getInt32(0)}-${ByteData.sublistView(value).getInt32(4)}',
        0x35 || 0x36 => () {
          final langLength = (value[0] << 8) | value[1];
          final start = 2 + langLength + 2;
          return utf8.decode(value.sublist(start), allowMalformed: true);
        }(),
        >= 0x30 && <= 0x4F => utf8.decode(value, allowMalformed: true),
        _ => HexBytes.format(value),
      };
      attrs.putIfAbsent(last, () => []).add(decoded);
    }
    return IppResponse(status, attrs);
  }

  static Future<IppResponse> printerAttributes(
    String host, {
    int port = 631,
    String path = '/ipp/print',
  }) async {
    Object? lastError;
    for (final p in {path, '/ipp/print', '/ipp', '/'}) {
      try {
        final result = await lanHttp(
          'POST',
          Uri(scheme: 'http', host: host, port: port, path: p),
          headers: {'content-type': 'application/ipp'},
          body: request('ipp://$host:$port$p'),
        );
        if (result.status != 200) {
          lastError = HttpException('HTTP ${result.status}（路径 $p）');
          continue;
        }
        final response = decode(Uint8List.fromList(result.body));
        if (response.status >= 0x0400) {
          lastError = StateError(
            'IPP 状态 0x${response.status.toRadixString(16)}（路径 $p）',
          );
          continue;
        }
        return response;
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? StateError('IPP 查询失败');
  }
}

// ───────────────────────────── SSDP ─────────────────────────────

/// SSDP（UPnP）发现：路由器、电视、NAS、部分打印机；同时监听拓竹打印机
/// 在 2021 端口的广播。
abstract final class SsdpDiscovery {
  static const _search =
      'M-SEARCH * HTTP/1.1\r\n'
      'HOST: 239.255.255.250:1900\r\n'
      'MAN: "ssdp:discover"\r\n'
      'MX: 2\r\n'
      'ST: ssdp:all\r\n\r\n';

  static Map<String, String> parseHeaders(String text) {
    final map = <String, String>{};
    for (final line in text.split(RegExp(r'\r?\n')).skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final key = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      if (value.isNotEmpty) map.putIfAbsent(key, () => value);
    }
    return map;
  }

  static Future<Map<String, Map<String, String>>> discover({
    Duration wait = const Duration(seconds: 3),
  }) async {
    final found = <String, Map<String, String>>{};
    void handle(Datagram d) {
      final headers = parseHeaders(utf8.decode(d.data, allowMalformed: true));
      if (headers.isEmpty) return;
      final entry = found.putIfAbsent(d.address.address, () => {});
      headers.forEach((k, v) => entry.putIfAbsent(k, () => v));
    }

    final sockets = <RawDatagramSocket>[];
    try {
      final search = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0)
        ..broadcastEnabled = true;
      sockets.add(search);
      search.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = search.receive();
        if (d != null) handle(d);
      });
      try {
        final bambu = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          2021,
          reuseAddress: true,
        );
        sockets.add(bambu);
        bambu.listen((e) {
          if (e != RawSocketEvent.read) return;
          final d = bambu.receive();
          if (d != null) handle(d);
        });
      } catch (_) {}
      final bytes = utf8.encode(_search);
      for (var i = 0; i < 2; i++) {
        try {
          search.send(bytes, InternetAddress('239.255.255.250'), 1900);
          search.send(bytes, InternetAddress('255.255.255.255'), 2021);
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      await Future<void>.delayed(wait);
    } finally {
      for (final s in sockets) {
        s.close();
      }
    }
    await runPool<MapEntry<String, Map<String, String>>>(
      found.entries.where(
        (e) => e.value['location']?.startsWith('http') ?? false,
      ),
      8,
      (entry) async {
        try {
          final result = await lanHttp(
            'GET',
            Uri.parse(entry.value['location']!),
            timeout: const Duration(seconds: 2),
            maxBytes: 64 * 1024,
          );
          final xml = result.text;
          for (final tag in const [
            'friendlyName',
            'manufacturer',
            'modelName',
            'modelNumber',
            'deviceType',
          ]) {
            final m = RegExp('<$tag>([^<]*)</$tag>').firstMatch(xml);
            if (m != null && m.group(1)!.trim().isNotEmpty) {
              entry.value[tag.toLowerCase()] = m.group(1)!.trim();
            }
          }
        } catch (_) {}
      },
    );
    return found;
  }
}

// ───────────────────────────── 设备模型与识别 ─────────────────────────────

enum LanKind {
  router('路由器 / 网关', Icons.router_outlined),
  printer3d('3D 打印机', Icons.view_in_ar_outlined),
  printer('打印机', Icons.print_outlined),
  camera('摄像头', Icons.videocam_outlined),
  nas('NAS / 存储', Icons.storage_outlined),
  smartHome('智能家居', Icons.home_outlined),
  iot('IoT 设备', Icons.memory_outlined),
  media('电视 / 音箱', Icons.tv_outlined),
  phone('手机 / 平板', Icons.smartphone_outlined),
  computer('电脑 / 服务器', Icons.computer_outlined),
  unknown('未识别', Icons.devices_other_outlined);

  const LanKind(this.label, this.icon);

  final String label;
  final IconData icon;
}

class LanHttpInfo {
  const LanHttpInfo(this.port, this.status, this.server, this.title);

  final int port;
  final int status;
  final String? server;
  final String? title;
}

class LanDevice {
  LanDevice(this.ip);

  final String ip;
  double? ms;
  String? mac;
  String? name;
  bool isGateway = false;
  bool identified = false;
  final sources = <String>{};

  /// mDNS 服务短名，如 ipp、airplay。
  final services = <String>{};
  final openPorts = <int>{};
  final banners = <int, String>{};
  final ssdp = <String, String>{};
  final http = <int, LanHttpInfo>{};

  /// 本地管理位为 1 的 MAC 多为手机的随机私有地址。
  bool get randomMac {
    final first = mac == null
        ? null
        : int.tryParse(mac!.substring(0, 2), radix: 16);
    return first != null && first & 0x02 != 0;
  }

  String get evidence => [
    name,
    ...ssdp.values,
    for (final h in http.values) ...[h.server, h.title],
    ...banners.values,
  ].whereType<String>().join(' ').toLowerCase();

  late LanKind kind = LanKind.unknown;
  String? vendor;

  void classify() {
    kind = LanKind.unknown;
    for (final rule in lanRules) {
      if (rule.matches(this)) {
        kind = rule.kind;
        break;
      }
    }
    vendor = lanVendorOf(evidence) ?? vendor;
  }

  String get kindLabel =>
      vendor == null ? kind.label : '${kind.label} · $vendor';

  String get displayName =>
      name ?? ssdp['friendlyname'] ?? ssdp['devname.bambu.com'] ?? '';

  List<int> get webPorts => [
    for (final p in const [80, 443, 8080, 5000, 5001, 8123, 7125, 8443])
      if (openPorts.contains(p)) p,
  ];
}

class LanRule {
  const LanRule(
    this.kind, {
    this.ports = const [],
    this.allPorts = const [],
    this.mdns = const [],
    this.keywords = const [],
    this.test,
  });

  final LanKind kind;

  /// 任一端口开放即命中。
  final List<int> ports;

  /// 全部端口开放才命中。
  final List<int> allPorts;
  final List<String> mdns;

  /// 在名称、SSDP、HTTP 标题与 Server、欢迎信息中查找（小写）。
  final List<String> keywords;
  final bool Function(LanDevice device)? test;

  bool matches(LanDevice d) {
    if (test?.call(d) ?? false) return true;
    if (ports.any(d.openPorts.contains)) return true;
    if (allPorts.isNotEmpty && allPorts.every(d.openPorts.contains)) {
      return true;
    }
    if (mdns.any(d.services.contains)) return true;
    if (keywords.isEmpty) return false;
    final text = d.evidence;
    return keywords.any(text.contains);
  }
}

/// 按顺序匹配，先命中先生效。新增设备类型时在这里追加规则即可。
const lanRules = <LanRule>[
  LanRule(LanKind.router, test: _isGateway),
  LanRule(LanKind.printer3d, allPorts: [8883, 990], keywords: ['bambu']),
  LanRule(
    LanKind.printer3d,
    ports: [7125],
    mdns: ['moonraker', 'octoprint', 'prusa-link'],
    keywords: [
      'moonraker',
      'mainsail',
      'fluidd',
      'klipper',
      'octoprint',
      'prusalink',
      'prusa link',
      'creality',
      'duet web control',
      'reprapfirmware',
      'elegoo',
      'anycubic',
      'flashforge',
    ],
  ),
  LanRule(
    LanKind.printer,
    ports: [631, 9100, 515],
    mdns: ['ipp', 'ipps', 'printer', 'pdl-datastream', 'scanner', 'uscan'],
    keywords: [
      'printer',
      'laserjet',
      'officejet',
      'deskjet',
      'epson',
      'brother',
      'kyocera',
      'ricoh',
      'lexmark',
      'xerox',
      'pantum',
      '奔图',
      'konica',
    ],
  ),
  LanRule(
    LanKind.camera,
    ports: [554],
    mdns: ['rtsp'],
    keywords: [
      'networkvideotransmitter',
      'onvif',
      'hikvision',
      'dahua',
      'ipcam',
      'ezviz',
      '萤石',
      'reolink',
      'imou',
      'webcam',
    ],
  ),
  LanRule(
    LanKind.nas,
    allPorts: [5000, 445],
    mdns: ['afpovertcp'],
    keywords: ['synology', 'diskstation', 'qnap', 'truenas', 'unraid', '群晖'],
  ),
  LanRule(
    LanKind.smartHome,
    ports: [8123],
    mdns: ['home-assistant', 'hap'],
    keywords: ['home assistant', 'homebridge', 'philips hue', 'tuya', 'aqara'],
  ),
  LanRule(
    LanKind.iot,
    ports: [3232, 8266, 1883],
    mdns: ['esphomelib', 'arduino', 'mqtt'],
    keywords: ['esp32', 'esp8266', 'esphome', 'tasmota', 'espressif', 'wled'],
  ),
  LanRule(
    LanKind.router,
    keywords: [
      'internetgatewaydevice',
      'openwrt',
      'luci',
      'routeros',
      'mikrotik',
      'asuswrt',
      'router',
      '路由',
    ],
  ),
  LanRule(
    LanKind.media,
    ports: [8008, 8009],
    mdns: ['googlecast', 'spotify-connect', 'raop'],
    keywords: ['mediarenderer', 'dlna', 'androidtv', 'chromecast', 'sonos'],
    test: _isMediaOnly,
  ),
  LanRule(LanKind.phone, ports: [62078], test: _isPhone),
  LanRule(
    LanKind.computer,
    ports: [22, 139, 445, 3389, 5900],
    mdns: ['workstation', 'ssh', 'smb', 'sftp-ssh'],
  ),
];

bool _isGateway(LanDevice d) => d.isGateway;

bool _isMediaOnly(LanDevice d) =>
    d.services.contains('airplay') &&
    !d.openPorts.any(const [22, 445, 5900].contains);

bool _isPhone(LanDevice d) => d.randomMac && d.openPorts.isEmpty;

const _vendors = <String, String>{
  r'bambu': 'Bambu Lab',
  r'\bbbl\b': 'Bambu Lab',
  r'prusa': 'Prusa',
  r'creality': 'Creality',
  r'octoprint': 'OctoPrint',
  r'moonraker|klipper|mainsail|fluidd': 'Klipper',
  r'elegoo': 'Elegoo',
  r'anycubic': 'Anycubic',
  r'flashforge': 'FlashForge',
  r'duet': 'Duet',
  r'\bhp\b|hewlett|laserjet|officejet|deskjet': 'HP',
  r'epson': 'Epson',
  r'brother': 'Brother',
  r'canon': 'Canon',
  r'kyocera': 'Kyocera',
  r'ricoh': 'Ricoh',
  r'lexmark': 'Lexmark',
  r'xerox': 'Xerox',
  r'pantum|奔图': 'Pantum',
  r'synology|diskstation': 'Synology',
  r'qnap': 'QNAP',
  r'hikvision': 'Hikvision',
  r'dahua': 'Dahua',
  r'ezviz|萤石': 'EZVIZ',
  r'tp-link|tplink': 'TP-Link',
  r'xiaomi|miwifi|小米': 'Xiaomi',
  r'huawei|华为': 'Huawei',
  r'h3c': 'H3C',
  r'asus': 'ASUS',
  r'netgear': 'Netgear',
  r'openwrt': 'OpenWrt',
  r'mikrotik|routeros': 'MikroTik',
  r'sonos': 'Sonos',
  r'espressif|esp32|esp8266': 'Espressif',
  r'raspberry': 'Raspberry Pi',
  r'airtunes|airplay': 'Apple',
  r'home assistant': 'Home Assistant',
};

String? lanVendorOf(String evidence) {
  for (final entry in _vendors.entries) {
    if (RegExp(entry.key).hasMatch(evidence)) return entry.value;
  }
  return null;
}

/// 识别阶段探测的端口，覆盖常见打印机、3D 打印机、摄像头、NAS 与 IoT。
const lanIdentifyPorts = [
  21, 22, 80, 139, 322, 443, 445, 515, 554, 631, 990, 1883, 3232, 3389, //
  5000, 5001, 5900, 6000, 7125, 8008, 8009, 8080, 8123, 8266, 8443, 8883,
  8899, 9100, 9999, 62078,
];

abstract final class LanIdentify {
  static final _title = RegExp(
    r'<title[^>]*>([^<]{1,200})</title>',
    caseSensitive: false,
  );

  static Future<void> probePorts(
    LanDevice device, {
    List<int> ports = lanIdentifyPorts,
    Duration timeout = const Duration(milliseconds: 600),
  }) async {
    final results = await Future.wait([
      for (final port in ports)
        PortScanner.probe(device.ip, port, timeout: timeout, banner: true),
    ]);
    for (final r in results.whereType<PortResult>()) {
      device.openPorts.add(r.port);
      final banner = r.banner;
      if (banner != null && banner.isNotEmpty) device.banners[r.port] = banner;
    }
  }

  static Future<void> fingerprintHttp(LanDevice device) async {
    await Future.wait([
      for (final port in device.webPorts)
        () async {
          final https = port == 443 || port == 5001 || port == 8443;
          try {
            final r = await lanHttp(
              'GET',
              Uri(
                scheme: https ? 'https' : 'http',
                host: device.ip,
                port: port,
              ),
              timeout: const Duration(seconds: 3),
              maxBytes: 64 * 1024,
            );
            final title = _title.firstMatch(r.text)?.group(1)?.trim();
            device.http[port] = LanHttpInfo(
              port,
              r.status,
              r.headers['server'],
              title == null || title.isEmpty
                  ? (port == 7125 && r.text.contains('Moonraker')
                        ? 'Moonraker'
                        : null)
                  : title,
            );
          } catch (_) {}
        }(),
    ]);
  }

  static Future<void> identify(LanDevice device) async {
    await probePorts(device);
    await fingerprintHttp(device);
    device
      ..identified = true
      ..classify();
  }
}

// ───────────────────────────── 设备操作 ─────────────────────────────

class LanParam {
  const LanParam(
    this.key,
    this.label, {
    this.hint,
    this.initial = '',
    this.initialFor,
    this.width = 140,
    this.obscure = false,
    this.lines = 1,
  });

  final String key;
  final String label;
  final String? hint;
  final String initial;
  final String Function(LanDevice device)? initialFor;
  final double? width;
  final bool obscure;
  final int lines;

  String initialValue(LanDevice d) => initialFor?.call(d) ?? initial;
}

/// 对设备执行的一类操作。新增操作时在 [lanActions] 里追加即可。
class LanAction {
  const LanAction({
    required this.id,
    required this.label,
    required this.icon,
    required this.description,
    required this.run,
    this.params = const [],
    this.appliesTo,
  });

  final String id;
  final String label;
  final IconData icon;
  final String description;
  final List<LanParam> params;
  final bool Function(LanDevice device)? appliesTo;
  final Future<String> Function(LanDevice device, Map<String, String> params)
  run;

  bool available(LanDevice d) => appliesTo?.call(d) ?? true;
}

int _port(Map<String, String> p, String key, int fallback) =>
    int.tryParse(p[key]?.trim() ?? '') ?? fallback;

String _firstWebPort(LanDevice d) =>
    '${d.webPorts.isEmpty ? 80 : d.webPorts.first}';

String _table(List<(String, Object?)> rows) => rows
    .where((r) => r.$2 != null && '${r.$2}'.isNotEmpty)
    .map((r) => '${r.$1.padRight(10)}  ${r.$2}')
    .join('\n');

bool _is3dKlipper(LanDevice d) =>
    d.openPorts.contains(7125) || d.vendor == 'Klipper';

bool _isPrinterLike(LanDevice d) =>
    d.kind == LanKind.printer ||
    d.openPorts.contains(631) ||
    d.services.contains('ipp');

const lanActions = <LanAction>[
  LanAction(
    id: 'web',
    label: '打开网页',
    icon: Icons.open_in_browser,
    description: '在浏览器打开设备的管理页面。',
    params: [
      LanParam('port', '端口', initialFor: _firstWebPort, width: 90),
      LanParam('path', '路径', initial: '/', width: 140),
    ],
    run: _openWeb,
  ),
  LanAction(
    id: 'ipp',
    label: '打印机状态（IPP）',
    icon: Icons.print_outlined,
    description: '通过 IPP 读取型号、状态、队列和墨粉 / 墨水余量，适用于绝大多数网络打印机（AirPrint / Mopria）。',
    appliesTo: _isPrinterLike,
    params: [
      LanParam('port', '端口', initial: '631', width: 90),
      LanParam('path', '路径', initial: '/ipp/print', width: 140),
    ],
    run: _ippStatus,
  ),
  LanAction(
    id: 'snmp',
    label: 'SNMP 信息',
    icon: Icons.info_outline,
    description: '读取 SNMP 系统信息；打印机会额外显示打印状态、累计页数和耗材余量。路由器、NAS、交换机多数也支持。',
    params: [LanParam('community', '团体名', initial: 'public', width: 120)],
    run: _snmpInfo,
  ),
  LanAction(
    id: 'raw',
    label: '打印测试页（RAW）',
    icon: Icons.description_outlined,
    description: '向 9100 端口发送纯文本，激光打印机通常会直接打印；喷墨机可能不支持纯文本。',
    appliesTo: _hasRawPrint,
    params: [
      LanParam('port', '端口', initial: '9100', width: 90),
      LanParam(
        'text',
        '内容',
        initial: r'Network test page\r\n\f',
        width: null,
        lines: 2,
      ),
    ],
    run: _rawPrint,
  ),
  LanAction(
    id: 'klipper',
    label: 'Klipper 状态',
    icon: Icons.view_in_ar_outlined,
    description:
        '通过 Moonraker API 读取 Klipper 打印机状态、温度和打印进度（Voron、Creality K1 / K2、Sovol 等）。',
    appliesTo: _is3dKlipper,
    params: [LanParam('port', '端口', initial: '7125', width: 90)],
    run: _klipperStatus,
  ),
  LanAction(
    id: 'klipper-gcode',
    label: '发送 G-code（Klipper）',
    icon: Icons.terminal,
    description: '通过 Moonraker 执行 G-code，并读取最近的控制台回复。移动、加热类指令请确认打印机周围安全。',
    appliesTo: _is3dKlipper,
    params: [
      LanParam('port', '端口', initial: '7125', width: 90),
      LanParam('gcode', 'G-code', initial: 'M115', width: 220),
    ],
    run: _klipperGcode,
  ),
  LanAction(
    id: 'octoprint',
    label: 'OctoPrint 状态',
    icon: Icons.view_in_ar_outlined,
    description: '读取 OctoPrint 版本、打印机温度与当前任务。API Key 在 OctoPrint 设置 → API 中获取。',
    appliesTo: _isOctoPrint,
    params: [
      LanParam('port', '端口', initialFor: _firstWebPort, width: 90),
      LanParam('key', 'API Key', width: 260, obscure: true),
    ],
    run: _octoStatus,
  ),
  LanAction(
    id: 'bambu',
    label: '拓竹打印机状态',
    icon: Icons.view_in_ar_outlined,
    description:
        '通过局域网 MQTT（8883，TLS）读取拓竹打印机状态。访问码在打印机屏幕「设置 → 网络」中查看，序列号可从发现信息自动带出。',
    appliesTo: _isBambu,
    params: [
      LanParam('serial', '序列号', initialFor: _bambuSerial, width: 180),
      LanParam('code', '访问码', width: 120, obscure: true),
    ],
    run: _bambuStatus,
  ),
  LanAction(
    id: 'rtsp',
    label: 'RTSP 探测',
    icon: Icons.videocam_outlined,
    description: '发送 RTSP OPTIONS，查看摄像头 / 录像机的服务端信息与支持的方法。',
    appliesTo: _hasRtsp,
    params: [
      LanParam('port', '端口', initialFor: _rtspPort, width: 90),
      LanParam('path', '路径', initial: '/', width: 160),
    ],
    run: _rtspOptions,
  ),
  LanAction(
    id: 'http',
    label: 'HTTP 请求',
    icon: Icons.http,
    description: '向设备发送任意 HTTP 请求，适合调用设备的 REST 接口。请求体以 JSON 发送。',
    params: [
      LanParam('port', '端口', initialFor: _firstWebPort, width: 90),
      LanParam('method', '方法', initial: 'GET', width: 90),
      LanParam('path', '路径', initial: '/', width: 220),
      LanParam('body', '请求体', width: null, lines: 2),
    ],
    run: _httpRequest,
  ),
  LanAction(
    id: 'tcp',
    label: 'TCP 发送',
    icon: Icons.swap_horiz,
    description:
        r'连接端口发送内容并显示回复。支持 \r \n \xHH 转义，以 hex: 开头按十六进制发送；内容留空则只读取欢迎信息。',
    params: [
      LanParam('port', '端口', initial: '80', width: 90),
      LanParam(
        'payload',
        '内容',
        hint: r'示例：GET / HTTP/1.0\r\n\r\n',
        width: null,
      ),
    ],
    run: _tcpSend,
  ),
  LanAction(
    id: 'udp',
    label: 'UDP 发送',
    icon: Icons.podcasts,
    description: r'发送 UDP 报文并等待 2 秒回复，转义规则同 TCP。',
    params: [
      LanParam('port', '端口', width: 90),
      LanParam('payload', '内容', hint: '示例：hex: 01 02 03', width: null),
    ],
    run: _udpSend,
  ),
  LanAction(
    id: 'ports',
    label: '端口探测',
    icon: Icons.radar,
    description: '探测常用端口并读取欢迎信息，结果会更新到设备信息与类型识别。',
    params: [
      LanParam(
        'ports',
        '端口',
        initial: '21,22,80,443,445,515,554,631,1883,5000,7125,8080,8883,9100',
        width: null,
      ),
    ],
    run: _probePorts,
  ),
];

bool _hasRawPrint(LanDevice d) =>
    d.openPorts.contains(9100) || d.services.contains('pdl-datastream');

bool _isOctoPrint(LanDevice d) =>
    d.vendor == 'OctoPrint' || d.services.contains('octoprint');

bool _isBambu(LanDevice d) =>
    d.vendor == 'Bambu Lab' ||
    (d.openPorts.contains(8883) && d.openPorts.contains(990));

String _bambuSerial(LanDevice d) => d.ssdp['usn'] ?? '';

bool _hasRtsp(LanDevice d) =>
    d.openPorts.contains(554) ||
    d.openPorts.contains(322) ||
    d.kind == LanKind.camera;

String _rtspPort(LanDevice d) =>
    d.openPorts.contains(554) || !d.openPorts.contains(322) ? '554' : '322';

Future<String> _openWeb(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 80);
  final https = port == 443 || port == 5001 || port == 8443;
  final path = (p['path'] ?? '/').trim();
  final url =
      '${https ? 'https' : 'http'}://${d.ip}${port == 80 || port == 443 ? '' : ':$port'}'
      '${path.startsWith('/') ? path : '/$path'}';
  await NetSystem.openUrl(url);
  return '已在浏览器打开 $url';
}

Future<String> _ippStatus(LanDevice d, Map<String, String> p) async {
  final r = await IppClient.printerAttributes(
    d.ip,
    port: _port(p, 'port', 631),
    path: p['path']?.trim().isEmpty ?? true ? '/ipp/print' : p['path']!.trim(),
  );
  final state = switch (r.first('printer-state')) {
    '3' => '空闲',
    '4' => '正在打印',
    '5' => '已停止',
    final v => v,
  };
  final names = r.attributes['marker-names'] ?? const [];
  final levels = r.attributes['marker-levels'] ?? const [];
  final supplies = [
    for (var i = 0; i < names.length; i++)
      '  ${names[i]}：${i < levels.length ? _level(levels[i]) : '未知'}',
  ];
  final formats = (r.attributes['document-format-supported'] ?? const [])
      .take(12)
      .join(', ');
  return [
    _table([
      ('型号', r.first('printer-make-and-model')),
      ('名称', r.first('printer-name')),
      ('状态', state),
      ('状态原因', r.attributes['printer-state-reasons']?.join(', ')),
      ('状态消息', r.first('printer-state-message')),
      ('接受任务', r.first('printer-is-accepting-jobs')),
      ('排队任务', r.first('queued-job-count')),
      ('位置', r.first('printer-location')),
      ('描述', r.first('printer-info')),
      ('固件', r.first('printer-firmware-string-version')),
      ('彩色', r.first('color-supported')),
      ('双面', r.attributes['sides-supported']?.join(', ')),
      ('UUID', r.first('printer-uuid')),
      ('URI', r.attributes['printer-uri-supported']?.join(', ')),
      ('文档格式', formats),
    ]),
    if (supplies.isNotEmpty) '\n耗材余量：\n${supplies.join('\n')}',
  ].join('\n');
}

String _level(Object v) => switch (v) {
  final int n when n >= 0 => '$n%',
  -3 => '有余量',
  _ => '未知',
};

Future<String> _snmpInfo(LanDevice d, Map<String, String> p) async {
  final community = (p['community'] ?? 'public').trim();
  const system = {
    '1.3.6.1.2.1.1.1.0': '系统描述',
    '1.3.6.1.2.1.1.5.0': '名称',
    '1.3.6.1.2.1.1.3.0': '运行时间',
    '1.3.6.1.2.1.1.6.0': '位置',
    '1.3.6.1.2.1.1.4.0': '联系人',
    '1.3.6.1.2.1.1.2.0': '设备 OID',
  };
  final base = await SnmpClient.get(
    d.ip,
    system.keys.toList(),
    community: community,
  );
  final lines = [
    _table([for (final e in system.entries) (e.value, base[e.key])]),
  ];
  try {
    const printer = {
      '1.3.6.1.2.1.25.3.2.1.3.1': '设备型号',
      '1.3.6.1.2.1.25.3.5.1.1.1': '打印状态',
      '1.3.6.1.2.1.43.10.2.1.4.1.1': '累计页数',
      '1.3.6.1.2.1.43.5.1.1.17.1': '序列号',
    };
    final supplies = [
      for (var i = 1; i <= 6; i++) ...[
        '1.3.6.1.2.1.43.11.1.1.6.1.$i',
        '1.3.6.1.2.1.43.11.1.1.8.1.$i',
        '1.3.6.1.2.1.43.11.1.1.9.1.$i',
      ],
    ];
    final r = await SnmpClient.get(d.ip, [
      ...printer.keys,
      ...supplies,
    ], community: community);
    final status = switch (r['1.3.6.1.2.1.25.3.5.1.1.1']) {
      3 => '空闲',
      4 => '正在打印',
      5 => '预热中',
      final v => v,
    };
    final printerRows = _table([
      for (final e in printer.entries)
        (e.value, e.key.endsWith('25.3.5.1.1.1') ? status : r[e.key]),
    ]);
    final supplyRows = <String>[];
    for (var i = 1; i <= 6; i++) {
      final name = r['1.3.6.1.2.1.43.11.1.1.6.1.$i'];
      if (name == null) continue;
      final max = r['1.3.6.1.2.1.43.11.1.1.8.1.$i'];
      final level = r['1.3.6.1.2.1.43.11.1.1.9.1.$i'];
      final percent = max is int && max > 0 && level is int && level >= 0
          ? '${(level * 100 / max).round()}%'
          : level == -3
          ? '有余量'
          : '未知';
      supplyRows.add('  $name：$percent');
    }
    if (printerRows.isNotEmpty) lines.add('\n打印机：\n$printerRows');
    if (supplyRows.isNotEmpty) lines.add('\n耗材：\n${supplyRows.join('\n')}');
  } catch (_) {}
  return lines.join('\n');
}

Future<String> _rawPrint(LanDevice d, Map<String, String> p) async {
  final bytes = parsePayload(p['text'] ?? '');
  final socket = await Socket.connect(
    d.ip,
    _port(p, 'port', 9100),
    timeout: const Duration(seconds: 4),
  );
  socket.add(bytes);
  await socket.flush();
  await socket.close();
  socket.destroy();
  return '已发送 ${bytes.length} 字节，请查看打印机是否出纸。';
}

Future<String> _klipperStatus(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 7125);
  Uri uri(String path, [String? query]) =>
      Uri(scheme: 'http', host: d.ip, port: port, path: path, query: query);
  final info = (await lanHttp('GET', uri('/printer/info'))).json;
  final objects = (await lanHttp(
    'GET',
    uri(
      '/printer/objects/query',
      'print_stats&extruder&heater_bed&display_status&virtual_sdcard&toolhead',
    ),
  )).json;
  Map<String, dynamic> at(Object? root, List<String> path) {
    Object? node = root;
    for (final k in path) {
      node = node is Map ? node[k] : null;
    }
    return node is Map<String, dynamic> ? node : const {};
  }

  final i = at(info, ['result']);
  final s = at(objects, ['result', 'status']);
  final stats = at(s, ['print_stats']);
  final extruder = at(s, ['extruder']);
  final bed = at(s, ['heater_bed']);
  final progress =
      at(s, ['display_status'])['progress'] ??
      at(s, ['virtual_sdcard'])['progress'];
  String temp(Map<String, dynamic> m) => m.isEmpty
      ? ''
      : '${(m['temperature'] as num?)?.toStringAsFixed(1)} / ${(m['target'] as num?)?.toStringAsFixed(0)} °C';
  return _table([
    ('主机名', i['hostname']),
    ('Klipper', i['software_version']),
    ('状态', i['state']),
    ('状态消息', (i['state_message'] as String?)?.trim()),
    ('打印状态', stats['state']),
    ('文件', stats['filename']),
    ('进度', progress is num ? '${(progress * 100).toStringAsFixed(1)}%' : null),
    (
      '已打印',
      stats['print_duration'] is num
          ? '${((stats['print_duration'] as num) / 60).toStringAsFixed(1)} 分钟'
          : null,
    ),
    ('喷头', temp(extruder)),
    ('热床', temp(bed)),
    ('坐标', at(s, ['toolhead'])['position']?.toString()),
  ]);
}

Future<String> _klipperGcode(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 7125);
  final gcode = (p['gcode'] ?? '').trim();
  if (gcode.isEmpty) throw const FormatException('请输入 G-code');
  final started = DateTime.now().millisecondsSinceEpoch / 1000;
  final r = await lanHttp(
    'POST',
    Uri(
      scheme: 'http',
      host: d.ip,
      port: port,
      path: '/printer/gcode/script',
      queryParameters: {'script': gcode},
    ),
    timeout: const Duration(seconds: 30),
  );
  final store = (await lanHttp(
    'GET',
    Uri(
      scheme: 'http',
      host: d.ip,
      port: port,
      path: '/server/gcode_store',
      query: 'count=20',
    ),
  )).json;
  final replies = [
    if (store is Map && store['result'] is Map)
      for (final e in (store['result']['gcode_store'] as List? ?? const []))
        if (e is Map && (e['time'] as num? ?? 0) >= started - 1)
          '${e['type'] == 'command' ? '>' : '<'} ${e['message']}',
  ];
  return 'HTTP ${r.status}：${r.pretty}\n\n控制台：\n'
      '${replies.isEmpty ? '（无新输出）' : replies.join('\n')}';
}

Future<String> _octoStatus(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 80);
  final key = (p['key'] ?? '').trim();
  Future<String> get(String path) async {
    final r = await lanHttp(
      'GET',
      Uri(scheme: 'http', host: d.ip, port: port, path: path),
      headers: {if (key.isNotEmpty) 'X-Api-Key': key},
    );
    return 'GET $path → HTTP ${r.status}\n${r.pretty}';
  }

  return [
    await get('/api/version'),
    await get('/api/printer'),
    await get('/api/job'),
  ].join('\n\n');
}

Future<String> _bambuStatus(LanDevice d, Map<String, String> p) async {
  final serial = (p['serial'] ?? '').trim();
  final code = (p['code'] ?? '').trim();
  if (serial.isEmpty || code.isEmpty) {
    throw const FormatException('请填写序列号和访问码');
  }
  final client = MqttLiteClient(
    host: d.ip,
    port: 8883,
    clientId: 'fac-${DateTime.now().millisecondsSinceEpoch}',
    username: 'bblp',
    password: code,
    transport: MqttTransport.tls,
    allowBadCertificate: true,
  );
  try {
    final report = client.messages
        .map((m) => utf8.decode(m.payload, allowMalformed: true))
        .firstWhere((t) => t.contains('"print"'))
        .timeout(const Duration(seconds: 10));
    await client.connect();
    await client.subscribe('device/$serial/report');
    await client.publish(
      'device/$serial/request',
      utf8.encode('{"pushing":{"sequence_id":"0","command":"pushall"}}'),
    );
    final json = jsonDecode(await report) as Map;
    final s = (json['print'] as Map?) ?? const {};
    String temp(String now, String target) => s[now] == null
        ? ''
        : '${(s[now] as num).toStringAsFixed(1)} / ${s[target] ?? '-'} °C';
    return _table([
      ('状态', s['gcode_state']),
      ('任务', s['subtask_name']),
      ('进度', s['mc_percent'] == null ? null : '${s['mc_percent']}%'),
      (
        '剩余',
        s['mc_remaining_time'] == null ? null : '${s['mc_remaining_time']} 分钟',
      ),
      (
        '层数',
        s['layer_num'] == null
            ? null
            : '${s['layer_num']} / ${s['total_layer_num']}',
      ),
      ('喷头', temp('nozzle_temper', 'nozzle_target_temper')),
      ('热床', temp('bed_temper', 'bed_target_temper')),
      ('仓温', s['chamber_temper']),
      ('速度档位', s['spd_lvl']),
      ('Wi-Fi', s['wifi_signal']),
      ('错误码', s['print_error'] == 0 ? null : s['print_error']),
    ]);
  } finally {
    await client.disconnect();
    client.dispose();
  }
}

Future<String> _rtspOptions(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 554);
  final path = (p['path'] ?? '/').trim();
  final request =
      'OPTIONS rtsp://${d.ip}:$port${path.startsWith('/') ? path : '/$path'} RTSP/1.0\r\n'
      'CSeq: 1\r\nUser-Agent: FlutterAppConsole\r\n\r\n';
  final reply = await tcpExchange(d.ip, port, utf8.encode(request));
  return describeBytes(reply);
}

Future<String> _httpRequest(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 80);
  final https = port == 443 || port == 5001 || port == 8443;
  var path = (p['path'] ?? '/').trim();
  if (!path.startsWith('/')) path = '/$path';
  final body = p['body'] ?? '';
  final uri = Uri.parse('${https ? 'https' : 'http'}://${d.ip}:$port$path');
  final r = await lanHttp(
    (p['method'] ?? 'GET').trim().toUpperCase(),
    uri,
    headers: body.isEmpty ? const {} : {'content-type': 'application/json'},
    body: body.isEmpty ? null : utf8.encode(body),
  );
  final preview = r.pretty;
  return [
    'HTTP ${r.status} ${r.reason} · ${r.ms.toStringAsFixed(0)} ms · ${r.body.length} 字节',
    for (final e in r.headers.entries) '${e.key}: ${e.value}',
    '',
    preview.length > 8000 ? '${preview.substring(0, 8000)}\n…（已截断）' : preview,
  ].join('\n');
}

Future<String> _tcpSend(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 0);
  if (port <= 0) throw const FormatException('请输入端口');
  final payload = parsePayload(p['payload'] ?? '');
  final reply = await tcpExchange(d.ip, port, payload);
  return '已发送 ${payload.length} 字节\n\n回复 ${describeBytes(reply)}';
}

Future<String> _udpSend(LanDevice d, Map<String, String> p) async {
  final port = _port(p, 'port', 0);
  if (port <= 0) throw const FormatException('请输入端口');
  final payload = parsePayload(p['payload'] ?? '');
  final replies = await udpExchange(d.ip, port, payload);
  return [
    '已发送 ${payload.length} 字节，收到 ${replies.length} 个回复',
    for (final r in replies)
      '\n来自 ${r.address.address}:${r.port} ${describeBytes(r.data)}',
  ].join('\n');
}

Future<String> _probePorts(LanDevice d, Map<String, String> p) async {
  final ports = NetParsers.ports(p['ports'] ?? '');
  final results = <PortResult>[];
  await runPool<int>(ports, 64, (port) async {
    final r = await PortScanner.probe(
      d.ip,
      port,
      timeout: const Duration(milliseconds: 800),
      banner: true,
    );
    if (r != null) results.add(r);
  });
  results.sort((a, b) => a.port.compareTo(b.port));
  for (final r in results) {
    d.openPorts.add(r.port);
    if (r.banner?.isNotEmpty ?? false) d.banners[r.port] = r.banner!;
  }
  await LanIdentify.fingerprintHttp(d);
  d.classify();
  return results.isEmpty
      ? '检查了 ${ports.length} 个端口，没有开放端口'
      : [
          '检查了 ${ports.length} 个端口，开放 ${results.length} 个：',
          for (final r in results)
            '  ${'${r.port}'.padRight(6)} ${r.service.padRight(10)} ${r.ms.toStringAsFixed(0)} ms'
                '${r.banner == null ? '' : '  ${r.banner!.replaceAll(RegExp(r'\s+'), ' ')}'}',
        ].join('\n');
}
