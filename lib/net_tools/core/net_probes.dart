import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../http/http_request.dart';
import '../query/dns_client.dart';
import 'probe_attempt.dart';

/// 有界并发执行；[shouldStop] 返回 true 后不再派发新任务。
Future<void> runPool<T>(
  Iterable<T> items,
  int concurrency,
  Future<void> Function(T item) task, {
  bool Function()? shouldStop,
}) async {
  final iterator = items.iterator;
  Future<void> worker() async {
    while (true) {
      if (shouldStop?.call() ?? false) return;
      if (!iterator.moveNext()) return;
      await task(iterator.current);
    }
  }

  await Future.wait([for (var i = 0; i < concurrency; i++) worker()]);
}

const commonServices = <int, String>{
  20: 'FTP-Data',
  21: 'FTP',
  22: 'SSH',
  23: 'Telnet',
  25: 'SMTP',
  53: 'DNS',
  80: 'HTTP',
  110: 'POP3',
  123: 'NTP',
  135: 'MS-RPC',
  139: 'NetBIOS',
  143: 'IMAP',
  443: 'HTTPS',
  445: 'SMB',
  548: 'AFP',
  554: 'RTSP',
  587: 'SMTP 提交',
  631: 'IPP 打印',
  993: 'IMAPS',
  995: 'POP3S',
  1883: 'MQTT',
  1900: 'SSDP',
  3306: 'MySQL',
  3389: 'RDP',
  5000: 'UPnP / Flask',
  5353: 'mDNS',
  5432: 'PostgreSQL',
  5555: 'ADB',
  5900: 'VNC',
  6379: 'Redis',
  7000: 'AirPlay',
  8080: 'HTTP 代理',
  8443: 'HTTPS 备用',
  8787: '日志中继',
  8883: 'MQTT TLS',
  9100: '打印机 RAW',
  27017: 'MongoDB',
  62078: 'iPhone 同步',
};

const commonPortSpec =
    '21,22,23,25,53,80,110,135,139,143,443,445,548,554,631,993,995,1883,'
    '3306,3389,5000,5432,5555,5900,6379,7000,8080,8443,8787,8883,9100,27017,62078';

class PortResult {
  const PortResult(this.port, this.ms, this.banner);

  final int port;
  final double ms;
  final String? banner;

  String get service => commonServices[port] ?? '';
}

abstract final class PortScanner {
  static Future<PortResult?> probe(
    String host,
    int port, {
    Duration timeout = const Duration(milliseconds: 800),
    bool banner = false,
  }) async {
    final watch = Stopwatch()..start();
    Socket socket;
    try {
      socket = await Socket.connect(host, port, timeout: timeout);
    } catch (_) {
      return null;
    }
    final ms = watch.elapsedMicroseconds / 1000;
    String? text;
    if (banner) {
      try {
        final bytes = await socket.first.timeout(
          const Duration(milliseconds: 700),
        );
        text = utf8
            .decode(bytes.take(120).toList(), allowMalformed: true)
            .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
            .trim();
      } catch (_) {}
    }
    socket.destroy();
    return PortResult(port, ms, text == null || text.isEmpty ? null : text);
  }
}

/// 按 HTTP/1.1 分块边界读取，长度行、正文、尾部字段都可能跨多次 socket 回调。
class _ChunkReader {
  final _line = <int>[];
  int _left = 0;
  bool _expectBreak = false, _trailers = false, done = false;

  List<int> read(List<int> input) {
    final data = BytesBuilder();
    var i = 0;
    while (i < input.length && !done) {
      if (_left > 0) {
        final count = (input.length - i).clamp(0, _left);
        data.add(input.sublist(i, i + count));
        i += count;
        _left -= count;
        if (_left == 0) _expectBreak = true;
        continue;
      }
      final byte = input[i++];
      if (byte != 10) {
        if (_line.length >= 8192) throw const HttpException('分块信息过长');
        _line.add(byte);
        continue;
      }
      if (_line.isEmpty || _line.removeLast() != 13) {
        throw const HttpException('分块换行符错误');
      }
      final line = latin1.decode(_line);
      _line.clear();
      if (_trailers) {
        done = line.isEmpty;
      } else if (_expectBreak) {
        if (line.isNotEmpty) throw const HttpException('分块长度与内容不符');
        _expectBreak = false;
      } else {
        final size = line.split(';').first.trim();
        final n = int.tryParse(size, radix: 16);
        if (n == null || n < 0) throw const HttpException('无效的分块长度');
        _left = n;
        _trailers = n == 0;
      }
    }
    return data.takeBytes();
  }
}

class HttpTiming {
  HttpTiming();

  final startedAt = DateTime.now();
  String? localEndpoint;
  int? remotePort;
  int requestHeaderBytes = 0;

  String? resolvedAddress;
  double? dnsMs;
  double? connectMs;
  double? tlsMs;
  double? requestHeadersMs;
  int requestBodyBytes = 0;
  double? requestSentMs;
  double? firstByteMs;
  double? headersMs;
  double? get responseWaitMs => firstByteMs == null || requestSentMs == null
      ? null
      : firstByteMs! - requestSentMs!;
  final addresses = <String>[];
  final interim = <String>[];
  bool noBody = false, capped = false;
  int? contentLength;
  int headerBytes = 0;
  String stage = 'DNS 解析';
  double? totalMs;
  String? statusLine;
  final headers = <String>[];
  int bodyBytes = 0;
  X509Certificate? certificate;
  String? certificateError;
  String? alpn;
  String? bodyPreview;
}

abstract final class HttpProbe {
  /// 分阶段计时：DNS → TCP → TLS → 首字节 → 读完。手动发 HTTP/1.1 请求，
  /// 不跟随重定向。证书异常时可保留握手详情并阻止发送 HTTP 请求。
  static Future<HttpTiming> run(
    Uri uri, {
    String method = 'GET',
    ProbeRequest? request,
    Duration timeout = const Duration(seconds: 15),
    ProbeAttempt? attempt,
    InternetAddress? selectedAddress,
    bool handshakeOnly = false,
    bool requireTrustedCertificate = false,
    int maxBody = 4 * 1024 * 1024,
    void Function(HttpTiming timing)? onProgress,
  }) async {
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw const FormatException('只支持 http:// 或 https://');
    }
    final outgoing = request ?? ProbeRequest(uri.toString(), method: method);
    if (request != null && request.uri != uri) {
      throw const FormatException('请求目标不匹配');
    }
    method = outgoing.method;
    if (request != null) requireTrustedCertificate = true;
    final timing = HttpTiming();
    final secure = uri.scheme == 'https';
    final port = uri.hasPort ? uri.port : (secure ? 443 : 80);
    final watch = Stopwatch()..start();
    double lap() => watch.elapsedMicroseconds / 1000;

    onProgress?.call(timing);
    final addresses = selectedAddress == null
        ? await InternetAddress.lookup(uri.host).timeout(timeout)
        : [selectedAddress];
    if (attempt?.active == false) throw StateError('检测已停止');
    if (addresses.isEmpty) throw const SocketException('DNS 未返回可用地址');
    final address = addresses.firstWhere(
      (a) => a.type == InternetAddressType.IPv4,
      orElse: () => addresses.first,
    );
    timing
      ..stage = "TCP 连接"
      ..addresses.addAll(addresses.map((e) => e.address))
      ..resolvedAddress = address.address
      ..dnsMs = lap();
    onProgress?.call(timing);

    if (attempt?.active == false) throw StateError('检测已停止');
    Socket socket = await Socket.connect(address, port, timeout: timeout);
    attempt?.attach(socket.destroy);
    timing.connectMs = lap();
    final local = socket.address;
    timing.localEndpoint = local.type == InternetAddressType.IPv6
        ? '[${local.address}]:${socket.port}'
        : '${local.address}:${socket.port}';
    timing.remotePort = socket.remotePort;
    timing.stage = secure ? "TLS 握手" : "请求写入";
    onProgress?.call(timing);
    try {
      if (secure) {
        final secured = await SecureSocket.secure(
          socket,
          host: uri.host,
          supportedProtocols: const ['http/1.1'],
          onBadCertificate: (cert) {
            timing.certificateError = handshakeOnly || requireTrustedCertificate
                ? '证书未通过系统校验，未发送 HTTP 请求'
                : '证书未通过系统校验（已继续连接以便查看详情）';
            return true;
          },
        ).timeout(timeout);
        timing
          ..stage = "请求写入"
          ..tlsMs = lap()
          ..certificate = secured.peerCertificate
          ..alpn = secured.selectedProtocol;
        socket = secured;
        attempt?.attach(socket.destroy);
        onProgress?.call(timing);
      }
      if (handshakeOnly ||
          (requireTrustedCertificate && timing.certificateError != null)) {
        timing.stage = '握手结束';
        timing.totalMs = lap();
        return timing;
      }
      final bodyBytes = outgoing.bytes;
      final requestHead = utf8.encode(outgoing.wireHeaders(bodyBytes.length));
      socket.add(requestHead);
      if (bodyBytes.isNotEmpty) {
        await socket.flush().timeout(timeout);
        timing
          ..requestHeaderBytes = requestHead.length
          ..requestHeadersMs = lap()
          ..stage = '写入请求体';
        onProgress?.call(timing);
        if (attempt?.active == false) throw StateError('检测已停止');
        socket.add(bodyBytes);
      }
      await socket.flush().timeout(timeout);
      timing.requestHeaderBytes = requestHead.length;
      timing.requestBodyBytes = bodyBytes.length;
      timing
        ..requestSentMs = lap()
        ..stage = '等待响应首字节';
      onProgress?.call(timing);
      final head = BytesBuilder();
      final preview = BytesBuilder();
      _ChunkReader? chunks;
      await for (final chunk in socket.timeout(timeout)) {
        final arrived = lap();
        if (timing.firstByteMs == null) {
          timing
            ..firstByteMs = arrived
            ..stage = '接收响应头';
          onProgress?.call(timing);
        }
        List<int> body = chunk;
        if (timing.headersMs == null) {
          head.add(chunk);
          // 100 / 103 等中间响应可能与最终响应共用一个数据块。
          while (true) {
            final bytes = head.toBytes();
            final end = _indexOf(bytes, const [13, 10, 13, 10]);
            if (timing.headerBytes + (end < 0 ? bytes.length : end + 4) >
                65536) {
              throw const FormatException('响应头超过 64 KiB');
            }
            if (end < 0) break;
            timing.headerBytes += end + 4;
            final lines = latin1.decode(bytes.sublist(0, end)).split('\r\n');
            final code = int.tryParse(
              lines.first.split(' ').elementAtOrNull(1) ?? '',
            );
            body = bytes.sublist(end + 4);
            head.clear();
            if (code != null && code >= 100 && code < 200 && code != 101) {
              timing.interim.add(lines.first);
              head.add(body);
              continue;
            }
            timing
              ..statusLine = lines.first
              ..headers.addAll(lines.skip(1))
              ..headersMs = arrived
              ..stage = '接收响应体';
            timing.noBody =
                method == 'HEAD' || code == 204 || code == 304 || code == 101;
            final transfer = timing.headers
                .where((h) => h.toLowerCase().startsWith('transfer-encoding:'))
                .lastOrNull;
            if (transfer != null &&
                transfer.toLowerCase().trim().endsWith('chunked')) {
              chunks = _ChunkReader();
            } else if (transfer == null) {
              for (final h in timing.headers) {
                if (h.toLowerCase().startsWith('content-length:')) {
                  final size = int.tryParse(h.substring(15).trim());
                  if (size != null && size >= 0) timing.contentLength = size;
                }
              }
            }
            onProgress?.call(timing);
            break;
          }
          if (timing.headersMs == null) continue;
          if (timing.noBody) break;
        }
        if (chunks != null) body = chunks.read(body);
        final count = body.length.clamp(0, maxBody - timing.bodyBytes);
        timing.bodyBytes += count;
        if (preview.length < 2048) {
          preview.add(body.take(count).take(2048 - preview.length).toList());
        }
        if (timing.contentLength != null &&
            timing.bodyBytes >= timing.contentLength!) {
          break;
        }
        if (chunks?.done == true && count == body.length) break;
        if (timing.bodyBytes >= maxBody) {
          timing.capped = true;
          break;
        }
      }
      if (timing.headersMs == null) {
        throw const HttpException('未收到完整的 HTTP 响应头');
      }
      if (!timing.noBody && !timing.capped && chunks?.done == false) {
        throw const HttpException('分块响应体提前中断');
      }
      if (!timing.noBody &&
          !timing.capped &&
          timing.contentLength != null &&
          timing.bodyBytes < timing.contentLength!) {
        throw const HttpException('响应体提前中断，未达到 Content-Length 声明的长度');
      }
      timing
        ..totalMs = lap()
        ..stage = timing.capped ? '达到读取上限' : '完成';
      if (preview.isNotEmpty) {
        timing.bodyPreview = utf8.decode(
          preview.toBytes().take(2048).toList(),
          allowMalformed: true,
        );
      }
      return timing;
    } finally {
      socket.destroy();
    }
  }

  static int _indexOf(Uint8List data, List<int> pattern) {
    outer:
    for (var i = 0; i <= data.length - pattern.length; i++) {
      for (var j = 0; j < pattern.length; j++) {
        if (data[i + j] != pattern[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}

abstract final class Whois {
  static Future<String> _ask(
    String server,
    String query,
    Duration Function() remaining,
  ) async {
    final socket = await Socket.connect(server, 43, timeout: remaining());
    try {
      socket.add(utf8.encode('$query\r\n'));
      final bytes = await socket
          .fold<BytesBuilder>(BytesBuilder(), (b, c) {
            if (b.length + c.length > 1024 * 1024) {
              throw const FormatException('WHOIS 响应过大');
            }
            return b..add(c);
          })
          .timeout(remaining());
      return utf8.decode(bytes.toBytes(), allowMalformed: true);
    } finally {
      socket.destroy();
    }
  }

  /// 先问 IANA 拿到负责的 whois 服务器，再查询详细记录。
  static Future<({String server, String text})> lookup(
    String query, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) throw TimeoutException('WHOIS 查询超时', timeout);
      return left;
    }

    final iana = await _ask('whois.iana.org', query, remaining);
    final refer = RegExp(
      r'^(?:refer|whois):\s*(\S+)',
      multiLine: true,
    ).firstMatch(iana)?.group(1);
    if (refer == null || refer == 'whois.iana.org') {
      return (server: 'whois.iana.org', text: iana);
    }
    return (server: refer, text: await _ask(refer, query, remaining));
  }
}

abstract final class WakeOnLan {
  /// 魔术包：6 个 0xFF 后接 16 次目标 MAC。
  static Uint8List packet(List<int> mac) => Uint8List.fromList([
    ...List.filled(6, 0xFF),
    for (var i = 0; i < 16; i++) ...mac,
  ]);

  static Future<void> send(
    List<int> mac, {
    String broadcast = '255.255.255.255',
    int port = 9,
  }) async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = true;
    try {
      final data = packet(mac);
      final target = InternetAddress(broadcast);
      for (var i = 0; i < 3; i++) {
        socket.send(data, target, port);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
    } finally {
      socket.close();
    }
  }
}

abstract final class PublicIp {
  static const _services = [
    'https://api.ipify.org',
    'https://4.ipw.cn',
    'https://ifconfig.me/ip',
  ];

  static Future<({String ip, String source})> lookup({
    Duration timeout = const Duration(seconds: 6),
    List<String> services = _services,
  }) async {
    final errors = <String>[];
    for (final url in services) {
      final uri = Uri.parse(url);
      final attempt = ProbeAttempt();
      final client = HttpClient()..connectionTimeout = timeout;
      attempt.attach(() => client.close(force: true));
      try {
        // 读取响应体也计入同一服务的时限，超时先关闭连接再尝试备用服务。
        final ip = await attempt.run(timeout, () async {
          final request = await client.getUrl(uri);
          final response = await request.close();
          if (response.statusCode != 200) {
            throw HttpException('HTTP ${response.statusCode}');
          }
          final body = (await response.transform(utf8.decoder).join()).trim();
          if (InternetAddress.tryParse(body) == null) {
            throw const FormatException('响应中没有有效 IP');
          }
          return body;
        });
        return (ip: ip, source: uri.host);
      } catch (e) {
        errors.add('${uri.host}: $e');
      }
    }
    throw StateError('全部公网 IP 服务失败\n${errors.join('\n')}');
  }
}

class MdnsService {
  MdnsService(this.address);

  final String address;

  /// A / AAAA / SRV 目标中的主机名，如 `living-room.local`。
  final hostNames = <String>{};

  /// PTR 指向的服务实例名，如 `客厅._airplay._tcp.local`。
  final instances = <String>{};
  final services = <String>{};

  /// 优先主机名，其次服务实例的显示名。
  String? get displayName {
    if (hostNames.isNotEmpty) {
      return hostNames.first.replaceFirst(RegExp(r'\.local\.?$'), '');
    }
    if (instances.isEmpty) return null;
    return instances.first.split('._').first;
  }

  /// `_airplay._tcp.local` → `airplay`。
  static String shortService(String service) =>
      service.replaceFirst(RegExp(r'^_'), '').split('._').first;
}

abstract final class MdnsDiscovery {
  static const serviceTypes = [
    '_services._dns-sd._udp.local',
    '_http._tcp.local',
    '_workstation._tcp.local',
    '_device-info._tcp.local',
    '_airplay._tcp.local',
    '_raop._tcp.local',
    '_googlecast._tcp.local',
    '_ipp._tcp.local',
    '_ipps._tcp.local',
    '_printer._tcp.local',
    '_pdl-datastream._tcp.local',
    '_scanner._tcp.local',
    '_uscan._tcp.local',
    '_octoprint._tcp.local',
    '_moonraker._tcp.local',
    '_prusa-link._tcp.local',
    '_rtsp._tcp.local',
    '_afpovertcp._tcp.local',
    '_home-assistant._tcp.local',
    '_spotify-connect._tcp.local',
    '_smb._tcp.local',
    '_ssh._tcp.local',
    '_esphomelib._tcp.local',
    '_arduino._tcp.local',
    '_hap._tcp.local',
    '_mqtt._tcp.local',
  ];

  /// 以非 5353 源端口发送查询，响应方按“传统单播”回到本端口，避免与系统
  /// mDNS 服务争用 5353。
  static Future<Map<String, MdnsService>> discover({
    Duration listen = const Duration(seconds: 3),
  }) async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final found = <String, MdnsService>{};
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram == null) return;
      try {
        final response = DnsCodec.decode(datagram.data);
        final entry = found.putIfAbsent(
          datagram.address.address,
          () => MdnsService(datagram.address.address),
        );
        for (final record in response.all) {
          switch (record.type) {
            case 1 || 28:
              entry.hostNames.add(record.name);
            case 12:
              if (record.name == '_services._dns-sd._udp.local') {
                entry.services.add(record.data);
              } else {
                entry.instances.add(record.data);
                entry.services.add(record.name);
              }
            case 33:
              final target = record.data.split(' → ').last;
              if (target.endsWith('.local')) entry.hostNames.add(target);
          }
        }
      } catch (_) {}
    });
    final target = InternetAddress('224.0.0.251');
    Object? sendError;
    var sent = 0;
    for (final type in serviceTypes) {
      try {
        socket.send(
          DnsCodec.query(type, DnsType.ptr.code, id: 0, recursion: false),
          target,
          5353,
        );
        sent++;
      } catch (e) {
        sendError = e;
      }
    }
    if (sent == 0) {
      socket.close();
      throw StateError(
        'mDNS 组播发送失败（$sendError）。macOS 上请在「系统设置 → 隐私与安全性 → 本地网络」中允许本应用。',
      );
    }
    await Future<void>.delayed(listen);
    socket.close();
    return found;
  }
}

class SpeedSample {
  const SpeedSample(this.seconds, this.mbps, [this.bytes]);
  final int? bytes;

  final double seconds;
  final double mbps;
}

abstract final class SpeedTest {
  static const defaultDownload =
      'https://speed.cloudflare.com/__down?bytes=50000000';
  static const defaultUpload = 'https://speed.cloudflare.com/__up';

  /// 多次小请求取中位数，作为 HTTP 往返延迟。
  static Future<double> latency(
    Uri uri, {
    int samples = 5,
    Duration timeout = const Duration(seconds: 5),
    HttpClient? sharedClient,
    ProbeAttempt? attempt,
    void Function(
      int index,
      DateTime time,
      String method,
      Uri target,
      int status,
      double ms,
    )?
    onSample,
  }) async {
    final client = sharedClient ?? (HttpClient()..connectionTimeout = timeout);
    final values = <double>[];
    if (sharedClient == null) attempt?.attach(() => client.close(force: true));
    try {
      final cloud = uri.host == 'speed.cloudflare.com';
      final probe = cloud ? uri.replace(queryParameters: {'bytes': '0'}) : uri;
      for (var i = 0; i < samples; i++) {
        final start = DateTime.now();
        final watch = Stopwatch()..start();
        final request =
            await (cloud ? client.getUrl(probe) : client.headUrl(probe))
                .timeout(timeout);
        final response = await request.close().timeout(timeout);
        await response.timeout(timeout).drain<void>();
        values.add(watch.elapsedMicroseconds / 1000);
        onSample?.call(
          i + 1,
          start,
          request.method,
          probe,
          response.statusCode,
          values.last,
        );
      }
    } finally {
      if (sharedClient == null) client.close(force: true);
    }
    values.sort();
    final middle = values.length ~/ 2;
    return values.length.isOdd
        ? values[middle]
        : (values[middle - 1] + values[middle]) / 2;
  }

  static Future<double> download(
    Uri uri, {
    Duration limit = const Duration(seconds: 12),
    Duration timeout = const Duration(seconds: 8),
    int? maxBytes,
    ProbeAttempt? attempt,
    required void Function(SpeedSample sample) onSample,
    required bool Function() cancelled,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    attempt?.attach(() => client.close(force: true));
    final watch = Stopwatch()..start();
    var bytes = 0;
    var lastBytes = 0;
    var lastTime = 0.0;
    var expired = false;
    final timer = Timer(limit, () {
      expired = true;
      client.close(force: true);
    });
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != 200) {
        throw HttpException('下载测试返回 HTTP ${response.statusCode}');
      }
      await for (final chunk in response.timeout(timeout)) {
        bytes += chunk.length;
        if (maxBytes != null && bytes > maxBytes) bytes = maxBytes;
        final now = watch.elapsedMicroseconds / 1e6;
        if (now - lastTime >= 0.25) {
          onSample(
            SpeedSample(
              now,
              (bytes - lastBytes) * 8 / (now - lastTime) / 1e6,
              bytes,
            ),
          );
          lastBytes = bytes;
          lastTime = now;
        }
        if (cancelled() ||
            watch.elapsed >= limit ||
            (maxBytes != null && bytes >= maxBytes)) {
          break;
        }
      }
    } catch (e) {
      if (!expired) rethrow;
    } finally {
      timer.cancel();
      client.close(force: true);
    }
    if (expired && bytes == 0) throw TimeoutException('下载时长内未收到数据，请延长下载时长');
    final seconds = watch.elapsedMicroseconds / 1e6;
    if (bytes > lastBytes && seconds > lastTime) {
      onSample(
        SpeedSample(
          seconds,
          (bytes - lastBytes) * 8 / (seconds - lastTime) / 1e6,
          bytes,
        ),
      );
    }
    return seconds == 0 ? 0 : bytes * 8 / seconds / 1e6;
  }

  static Future<double> upload(
    Uri uri, {
    int totalBytes = 20 * 1000 * 1000,
    Duration timeout = const Duration(seconds: 8),
    ProbeAttempt? attempt,
    required void Function(SpeedSample sample) onSample,
    required bool Function() cancelled,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    attempt?.attach(() => client.close(force: true));
    final watch = Stopwatch()..start();
    var sent = 0;
    var lastBytes = 0;
    var lastTime = 0.0;
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.contentLength = totalBytes;
      request.headers.contentType = ContentType.binary;
      final chunk = Uint8List(64 * 1024);
      while (sent < totalBytes && !cancelled()) {
        final size = (totalBytes - sent).clamp(0, chunk.length);
        request.add(size == chunk.length ? chunk : chunk.sublist(0, size));
        await request.flush().timeout(timeout);
        sent += size;
        final now = watch.elapsedMicroseconds / 1e6;
        if (now - lastTime >= 0.25) {
          onSample(
            SpeedSample(
              now,
              (sent - lastBytes) * 8 / (now - lastTime) / 1e6,
              sent,
            ),
          );
          lastBytes = sent;
          lastTime = now;
        }
      }
      if (cancelled()) {
        request.abort();
      } else {
        final response = await request.close().timeout(timeout);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException('上传测试返回 HTTP ${response.statusCode}');
        }
        await response.timeout(timeout).drain<void>();
      }
    } finally {
      client.close(force: true);
    }
    final seconds = watch.elapsedMicroseconds / 1e6;
    if (sent > lastBytes && seconds > lastTime) {
      onSample(
        SpeedSample(
          seconds,
          (sent - lastBytes) * 8 / (seconds - lastTime) / 1e6,
          sent,
        ),
      );
    }
    return seconds == 0 ? 0 : sent * 8 / seconds / 1e6;
  }
}
