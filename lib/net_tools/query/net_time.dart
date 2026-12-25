import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum TimeProtocol { ntp, http }

enum TimeRegion { domestic, international, custom }

/// 授时源。NTP 源的 [address] 是主机名（可带 :端口），HTTP 源是 URL。
class TimeSource {
  const TimeSource(
    this.name,
    this.address,
    this.region,
    this.protocol, {
    this.parse,
    this.coarse = false,
    this.field,
  });

  /// 自定义输入：http(s) 开头按 HTTP Date 头授时，否则按 NTP 主机。
  factory TimeSource.custom(String input) {
    final text = input.trim();
    final isHttp = RegExp(r'^https?://', caseSensitive: false).hasMatch(text);
    return TimeSource(
      '自定义',
      text,
      TimeRegion.custom,
      isHttp ? TimeProtocol.http : TimeProtocol.ntp,
      coarse: isHttp,
    );
  }

  final String name;
  final String address;
  final TimeRegion region;
  final TimeProtocol protocol;

  /// 从响应体解析服务器时间；为空时读取 HTTP Date 响应头。
  final DateTime? Function(String body)? parse;

  /// 服务器只给到秒，结果按半秒补偿，误差约 ±500 ms。
  final bool coarse;

  /// HTTP 接口里服务器时间所在的字段及格式。
  final String? field;

  String get regionLabel => switch (region) {
    TimeRegion.domestic => '国内',
    TimeRegion.international => '国外',
    TimeRegion.custom => '自定义',
  };

  /// NTP 的主机与端口。
  (String, int) get ntpEndpoint {
    const error = FormatException(
      '请填写 NTP 主机名或 IP，端口范围 1–65535。IPv6 指定端口时请使用 [地址]:端口',
    );
    final value = address.trim();
    if (value.isEmpty || RegExp(r'[\s/?#@\\]').hasMatch(value)) throw error;
    if (InternetAddress.tryParse(value) != null) return (value, 123);
    final match = RegExp(
      r'^(?:\[([^\[\]]+)\]|([^:\[\]]+))(?::([0-9]+))?$',
    ).firstMatch(value);
    if (match == null) throw error;
    final ipv6 = match[1];
    if (ipv6 != null &&
        InternetAddress.tryParse(ipv6)?.type != InternetAddressType.IPv6) {
      throw error;
    }
    final port = int.tryParse(match[3] ?? '123');
    if (port == null || port < 1 || port > 65535) throw error;
    return (ipv6 ?? match[2]!, port);
  }

  String get fieldLabel => protocol == TimeProtocol.ntp
      ? '响应包 Transmit Timestamp（64 位 NTP 时间戳）'
      : field ?? '响应头 Date（RFC 1123，精确到秒）';

  String get precisionLabel => protocol == TimeProtocol.ntp
      ? '毫秒级，按往返时间对称补偿'
      : coarse
      ? '秒级，按半秒补偿，误差约 ±500 ms'
      : '毫秒级，按请求往返中点补偿';

  String get protocolLabel => switch (protocol) {
    TimeProtocol.ntp => 'NTP',
    TimeProtocol.http => parse == null ? 'HTTP Date' : 'HTTP 接口',
  };
}

class TimeSample {
  const TimeSample({
    required this.offsetMs,
    required this.rttMs,
    required this.serverTime,
    required this.coarse,
    this.stratum,
    this.refId,
    this.ip,
  });

  /// 服务器时间减本机时间，正值表示本机慢了。
  final double offsetMs;
  final double rttMs;
  final DateTime serverTime;
  final bool coarse;
  final int? stratum;
  final String? refId;
  final String? ip;
}

int _nowUs() => DateTime.now().microsecondsSinceEpoch;

class NtpClient {
  static const _epochOffset = 2208988800;

  static void writeTimestamp(ByteData data, int offset, int us) {
    final seconds = us ~/ 1000000 + _epochOffset;
    final fraction = ((us % 1000000) << 32) ~/ 1000000;
    data
      ..setUint32(offset, seconds & 0xFFFFFFFF)
      ..setUint32(offset + 4, fraction);
  }

  static int readTimestamp(ByteData data, int offset) {
    final seconds = data.getUint32(offset);
    final fraction = data.getUint32(offset + 4);
    return (seconds - _epochOffset) * 1000000 + ((fraction * 1000000) >> 32);
  }

  /// SNTP v4 客户端请求包。
  static Uint8List request(int nowUs) {
    final packet = Uint8List(48);
    packet[0] = 0x23;
    writeTimestamp(ByteData.sublistView(packet), 40, nowUs);
    return packet;
  }

  static TimeSample parse(
    Uint8List reply,
    Uint8List sent,
    int t1,
    int t4, {
    String? ip,
  }) {
    if (reply.length < 48) throw const FormatException('响应长度不足');
    final mode = reply[0] & 0x07;
    if (mode != 4 && mode != 5) throw FormatException('响应模式异常：$mode');
    for (var i = 0; i < 8; i++) {
      if (reply[24 + i] != sent[40 + i]) {
        throw const FormatException('响应与请求不匹配');
      }
    }
    final stratum = reply[1];
    final refBytes = reply.sublist(12, 16);
    final ascii = String.fromCharCodes(
      refBytes.where((b) => b >= 0x20 && b < 0x7F),
    ).trim();
    if (stratum == 0) {
      throw StateError('服务器拒绝服务${ascii.isEmpty ? '' : '（$ascii）'}');
    }
    if (reply[0] >> 6 == 3) throw StateError('服务器时钟未同步');
    final data = ByteData.sublistView(reply);
    final t2 = readTimestamp(data, 32);
    final t3 = readTimestamp(data, 40);
    final offset = ((t2 - t1) + (t3 - t4)) / 2;
    final delay = (t4 - t1) - (t3 - t2);
    return TimeSample(
      offsetMs: offset / 1000,
      rttMs: delay / 1000,
      serverTime: DateTime.fromMicrosecondsSinceEpoch(t3, isUtc: true),
      coarse: false,
      stratum: stratum,
      refId: stratum == 1 ? ascii : refBytes.join('.'),
      ip: ip,
    );
  }

  static Future<TimeSample> query(
    String address, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final (host, port) = TimeSource.custom(address).ntpEndpoint;
    final target = await resolve(host, timeout);
    return queryAddress(target, port, timeout);
  }

  static Future<InternetAddress> resolve(String host, Duration timeout) async {
    final ip = InternetAddress.tryParse(host);
    if (ip != null) return ip;
    final all = await InternetAddress.lookup(host).timeout(timeout);
    if (all.isEmpty) throw const SocketException('没有可用地址');
    return all.firstWhere(
      (a) => a.type == InternetAddressType.IPv4,
      orElse: () => all.first,
    );
  }

  static Future<TimeSample> queryAddress(
    InternetAddress target,
    int port,
    Duration timeout,
  ) async {
    final socket = await RawDatagramSocket.bind(
      target.type == InternetAddressType.IPv6
          ? InternetAddress.anyIPv6
          : InternetAddress.anyIPv4,
      0,
    );
    try {
      final completer = Completer<TimeSample>();
      var t1 = 0;
      var sent = Uint8List(48);
      socket.listen(
        (event) {
          if (event != RawSocketEvent.read || completer.isCompleted) return;
          final datagram = socket.receive();
          if (datagram == null ||
              datagram.address != target ||
              datagram.port != port) {
            return;
          }
          final t4 = _nowUs();
          try {
            completer.complete(
              parse(datagram.data, sent, t1, t4, ip: target.address),
            );
          } catch (e) {
            completer.completeError(e);
          }
        },
        onError: (Object e) {
          if (!completer.isCompleted) completer.completeError(e);
        },
      );
      t1 = _nowUs();
      sent = request(t1);
      if (socket.send(sent, target, port) == 0) {
        throw const SocketException('发送失败');
      }
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException('无响应（UDP $port）'),
      );
    } finally {
      socket.close();
    }
  }
}

class HttpTime {
  /// [inspect] 在解析前拿到响应，用于展示状态码、响应头和响应体。
  static Future<TimeSample> query(
    TimeSource source, {
    Duration timeout = const Duration(seconds: 10),
    void Function(HttpClientResponse response, List<int> body, double rttMs)?
    inspect,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..userAgent = 'Mozilla/5.0';
    try {
      final request = await client
          .getUrl(Uri.parse(source.address))
          .timeout(timeout);
      final t0 = _nowUs();
      final response = await request.close().timeout(timeout);
      final t1 = _nowUs();
      final remoteIp = response.connectionInfo?.remoteAddress.address;
      // 使用 Date 头的页面可能很大，只保留有限的正文供详情预览。
      const maxBody = 64 * 1024;
      Future<List<int>> readBody() async {
        final data = <int>[];
        await for (final chunk in response) {
          if (data.length + chunk.length > maxBody) {
            if (source.parse != null) {
              throw const FormatException('授时响应超过 64 KiB，无法解析');
            }
            data.addAll(chunk.take(maxBody - data.length));
            break;
          }
          data.addAll(chunk);
        }
        return data;
      }

      final bytes = await readBody().timeout(timeout);
      inspect?.call(response, bytes, (t1 - t0) / 1000);
      if (response.statusCode >= 400) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      DateTime? server;
      final parse = source.parse;
      if (parse == null) {
        final date = response.headers.value(HttpHeaders.dateHeader);
        if (date == null) throw const FormatException('响应没有 Date 头');
        server = HttpDate.parse(date);
      } else {
        try {
          server = parse(utf8.decode(bytes, allowMalformed: true));
        } catch (_) {
          server = null;
        }
        if (server == null) throw const FormatException('无法解析服务器时间');
      }
      final serverUs =
          server.microsecondsSinceEpoch + (source.coarse ? 500000 : 0);
      return TimeSample(
        offsetMs: (serverUs - (t0 + t1) / 2) / 1000,
        rttMs: (t1 - t0) / 1000,
        serverTime: DateTime.fromMicrosecondsSinceEpoch(serverUs, isUtc: true),
        coarse: source.coarse,
        ip: remoteIp,
      );
    } finally {
      client.close(force: true);
    }
  }
}

String _fmtTime(DateTime t) {
  final l = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${l.year}-${two(l.month)}-${two(l.day)} '
      '${two(l.hour)}:${two(l.minute)}:${two(l.second)}.'
      '${l.millisecond.toString().padLeft(3, '0')}';
}

String _fmtSample(TimeSample s) {
  final sign = s.offsetMs >= 0 ? '+' : '';
  return '偏差 $sign${s.offsetMs.toStringAsFixed(1)} ms · '
      '往返 ${s.rttMs.toStringAsFixed(1)} ms'
      '${s.stratum == null ? '' : ' · 层级 ${s.stratum}'}'
      '${s.refId == null || s.refId!.isEmpty ? '' : ' · 参考 ${s.refId}'}';
}

/// 单独测试一个授时源并记录全过程：NTP 逐次采样，HTTP 显示原始响应。
Future<({TimeSample? best, String? error, String log})> inspectTime(
  TimeSource source, {
  int ntpSamples = 5,
  Duration? timeout,
  Duration interval = Duration.zero,
  bool Function()? cancelled,
  void Function(String)? onProgress,
  void Function(TimeSample?, String?)? onReading,
}) async {
  final limit =
      timeout ??
      Duration(seconds: source.protocol == TimeProtocol.http ? 10 : 2);
  final log = StringBuffer()..writeln('单次超时 ${limit.inMilliseconds} ms');
  if (source.protocol == TimeProtocol.http) {
    log.writeln('GET ${source.address}');
    try {
      final sample = await HttpTime.query(
        source,
        timeout: limit,
        inspect: (response, body, rtt) {
          log.writeln(
            'HTTP ${response.statusCode} ${response.reasonPhrase} · '
            '往返 ${rtt.toStringAsFixed(1)} ms',
          );
          for (final name in const [
            HttpHeaders.dateHeader,
            HttpHeaders.serverHeader,
            HttpHeaders.contentTypeHeader,
          ]) {
            final value = response.headers.value(name);
            if (value != null) log.writeln('$name: $value');
          }
          final text = utf8.decode(body, allowMalformed: true).trim();
          log
            ..writeln()
            ..writeln(
              '响应体（${body.length == 65536 ? '最多 ' : ''}${body.length} 字节${text.length > 600 ? '，仅显示前 600 字' : ''}）：',
            )
            ..writeln(
              text.isEmpty
                  ? '（空）'
                  : text.length > 600
                  ? '${text.substring(0, 600)}…'
                  : text,
            );
        },
      );
      log
        ..writeln()
        ..writeln('服务器 IP：${sample.ip ?? '—'}')
        ..writeln('解析字段：${source.fieldLabel}')
        ..writeln('服务器时间：${_fmtTime(sample.serverTime)}')
        ..writeln('结果：${_fmtSample(sample)}');
      onReading?.call(sample, null);
      return (best: sample, error: null, log: log.toString());
    } catch (e) {
      final error = _errorText(e);
      onReading?.call(null, error);
      log
        ..writeln()
        ..writeln('失败：$error');
      return (best: null, error: error, log: log.toString());
    }
  }

  final InternetAddress ip;
  final int port;
  try {
    final endpoint = source.ntpEndpoint;
    final host = endpoint.$1;
    port = endpoint.$2;
    ip = await NtpClient.resolve(host, limit);
    log.writeln('解析 $host → ${ip.address}，UDP 端口 $port，SNTP v4');
  } catch (e) {
    onReading?.call(null, _errorText(e));
    log.writeln('域名解析失败：${_errorText(e)}');
    return (best: null, error: _errorText(e), log: log.toString());
  }
  TimeSample? best;
  var bestIndex = 0;
  String? lastError;
  for (var i = 1; i <= ntpSamples; i++) {
    if (cancelled?.call() == true) break;
    if (i > 1 && interval > Duration.zero) await Future<void>.delayed(interval);
    if (cancelled?.call() == true) break;
    try {
      final sample = await NtpClient.queryAddress(ip, port, limit);
      onReading?.call(sample, null);
      log.writeln('#$i  ${_fmtSample(sample)}');
      if (best == null || sample.rttMs < best.rttMs) {
        best = sample;
        bestIndex = i;
      }
    } on StateError catch (e) {
      lastError = e.message;
      onReading?.call(null, lastError);
      log.writeln('#$i  ${e.message}，停止采样');
      break;
    } catch (e) {
      lastError = _errorText(e);
      onReading?.call(null, lastError);
      log.writeln('#$i  $lastError');
    }
    onProgress?.call(log.toString());
  }
  log.writeln();
  if (best == null) {
    log.writeln('全部失败');
    return (best: null, error: lastError ?? '无响应', log: log.toString());
  }
  log
    ..writeln('采用往返最短的 #$bestIndex')
    ..writeln('服务器 IP：${best.ip ?? '-'}')
    ..writeln('服务器时间：${_fmtTime(best.serverTime)}')
    ..writeln('结果：${_fmtSample(best)}');
  return (best: best, error: null, log: log.toString());
}

String _errorText(Object e) => switch (e) {
  TimeoutException(:final message) =>
    message == null || message == 'Future not completed'
        ? '超时'
        : '超时 · $message',
  SocketException(:final message, :final osError) =>
    osError?.message.isNotEmpty == true ? osError!.message : message,
  HttpException(:final message) => message,
  FormatException(:final message) => message,
  _ => '$e',
};

Object? _json(String body, List<Object> path) {
  final start = body.indexOf('{');
  final end = body.lastIndexOf('}');
  if (start < 0 || end < start) return null;
  Object? node = jsonDecode(body.substring(start, end + 1));
  for (final key in path) {
    node = node is Map ? node[key] : null;
  }
  return node;
}

num? _num(Object? value) => value is num ? value : num.tryParse('$value');

DateTime? _fromMs(Object? value) {
  final n = _num(value);
  return n == null
      ? null
      : DateTime.fromMicrosecondsSinceEpoch((n * 1000).round(), isUtc: true);
}

DateTime? _fromSec(Object? value) {
  final n = _num(value);
  return n == null
      ? null
      : DateTime.fromMicrosecondsSinceEpoch((n * 1e6).round(), isUtc: true);
}

DateTime? _parseIso(Object? value, {String zone = ''}) {
  if (value is! String) return null;
  final match = RegExp(
    r'^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(\.\d{1,6})?\d*(.*)$',
  ).firstMatch(value.trim());
  if (match == null) return null;
  final suffix = match.group(4)!.isEmpty ? zone : match.group(4)!;
  return DateTime.tryParse(
    '${match.group(1)}T${match.group(2)}${match.group(3) ?? ''}$suffix',
  );
}

DateTime? _taobao(String b) => _fromMs(_json(b, ['data', 't']));
DateTime? _suning(String b) => _fromMs(_json(b, ['currentTime']));
DateTime? _pinduoduo(String b) => _fromMs(_json(b, ['server_time']));
DateTime? _meituan(String b) => _fromMs(_json(b, ['data']));
DateTime? _qqVideo(String b) => _fromSec(_json(b, ['t']));
DateTime? _bilibili(String b) => _fromSec(_json(b, ['data', 'now']));
DateTime? _akamai(String b) => _parseIso(b.trim());
DateTime? _timeApi(String b) => _parseIso(_json(b, ['dateTime']), zone: 'Z');
DateTime? _worldTime(String b) => _parseIso(_json(b, ['utc_datetime']));

const timeSources = <TimeSource>[
  TimeSource('阿里云', 'ntp.aliyun.com', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource('阿里云 1', 'ntp1.aliyun.com', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource('阿里云 2', 'ntp2.aliyun.com', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource('腾讯云', 'ntp.tencent.com', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource(
    '腾讯云 1',
    'time1.cloud.tencent.com',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '腾讯云 2',
    'time2.cloud.tencent.com',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource('国家授时中心', 'ntp.ntsc.ac.cn', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource('NTP 中国', 'cn.ntp.org.cn', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource(
    'NTP 中国教育网',
    'edu.ntp.org.cn',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'NTP Pool 中国',
    'cn.pool.ntp.org',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '清华大学',
    'ntp.tuna.tsinghua.edu.cn',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '上海交通大学',
    'ntp.sjtu.edu.cn',
    TimeRegion.domestic,
    TimeProtocol.ntp,
  ),
  TimeSource('香港天文台', 'stdtime.gov.hk', TimeRegion.domestic, TimeProtocol.ntp),
  TimeSource(
    '苹果',
    'time.apple.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '苹果亚洲',
    'time.asia.apple.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '微软',
    'time.windows.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '谷歌',
    'time.google.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'Cloudflare',
    'time.cloudflare.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'Meta',
    'time.facebook.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '亚马逊 AWS',
    'time.aws.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'NIST 美国',
    'time.nist.gov',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'NICT 日本',
    'ntp.nict.jp',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'PTB 德国',
    'ptbtime1.ptb.de',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'Ubuntu',
    'ntp.ubuntu.com',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'NTP Pool',
    'pool.ntp.org',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    'NTP Pool 亚洲',
    'asia.pool.ntp.org',
    TimeRegion.international,
    TimeProtocol.ntp,
  ),
  TimeSource(
    '淘宝',
    'https://acs.m.taobao.com/gw/mtop.common.getTimestamp/',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _taobao,
    field: 'JSON data.t（毫秒时间戳）',
  ),
  TimeSource(
    '苏宁',
    'https://f.m.suning.com/api/ct.do',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _suning,
    field: 'JSON currentTime（毫秒时间戳）',
  ),
  TimeSource(
    '拼多多',
    'https://api.pinduoduo.com/api/server/_stm',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _pinduoduo,
    field: 'JSON server_time（毫秒时间戳）',
  ),
  TimeSource(
    '美团',
    'https://cube.meituan.com/ipromotion/cube/toc/component/base/getServerCurrentTime',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _meituan,
    field: 'JSON data（毫秒时间戳）',
  ),
  TimeSource(
    '腾讯视频',
    'https://vv.video.qq.com/checktime?otype=json',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _qqVideo,
    field: 'JSON t（秒级时间戳，响应为 JSONP）',
    coarse: true,
  ),
  TimeSource(
    '哔哩哔哩',
    'https://api.bilibili.com/x/report/click/now',
    TimeRegion.domestic,
    TimeProtocol.http,
    parse: _bilibili,
    field: 'JSON data.now（秒级时间戳）',
    coarse: true,
  ),
  TimeSource(
    '百度',
    'https://www.baidu.com/',
    TimeRegion.domestic,
    TimeProtocol.http,
    coarse: true,
  ),
  TimeSource(
    'Akamai',
    'https://time.akamai.com/?iso&ms',
    TimeRegion.international,
    TimeProtocol.http,
    parse: _akamai,
    field: '响应体 ISO 8601 时间（UTC，含毫秒）',
  ),
  TimeSource(
    'TimeAPI.io',
    'https://timeapi.io/api/Time/current/zone?timeZone=UTC',
    TimeRegion.international,
    TimeProtocol.http,
    parse: _timeApi,
    field: 'JSON dateTime（ISO 8601，UTC）',
  ),
  TimeSource(
    'WorldTimeAPI',
    'https://worldtimeapi.org/api/timezone/Etc/UTC',
    TimeRegion.international,
    TimeProtocol.http,
    parse: _worldTime,
    field: 'JSON utc_datetime（ISO 8601）',
  ),
];
