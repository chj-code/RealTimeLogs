import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../../core/app_support_paths.dart';
import '../core/net_parsers.dart';

/// 地址所属范围。只有公网地址才有地理位置可查。
enum IpScope {
  public('公网'),
  private('局域网'),
  carrier('运营商内网'),
  loopback('本机'),
  linkLocal('链路本地'),
  reserved('保留地址');

  const IpScope(this.label);
  final String label;
}

IpScope ipScope(String ip) {
  final address = InternetAddress.tryParse(ip);
  if (address == null) return IpScope.reserved;
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    if (b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 192 && b[1] == 168)) {
      return IpScope.private;
    }
    if (b[0] == 100 && b[1] >= 64 && b[1] < 128) return IpScope.carrier;
    if (b[0] == 127) return IpScope.loopback;
    if (b[0] == 169 && b[1] == 254) return IpScope.linkLocal;
    if (b[0] == 0 || b[0] >= 224) return IpScope.reserved;
    return IpScope.public;
  }
  if (address.isLoopback) return IpScope.loopback;
  if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return IpScope.linkLocal;
  if ((b[0] & 0xfe) == 0xfc) return IpScope.private;
  return IpScope.public;
}

/// 一个 IP 的归属信息。离线库给出国家到运营商，在线接口额外给出 AS 号和坐标。
class IpGeo {
  const IpGeo({
    required this.scope,
    this.country = '',
    this.region = '',
    this.city = '',
    this.isp = '',
    this.asn = '',
    this.countryCode = '',
    this.lat,
    this.lon,
    this.source = '',
  });

  final IpScope scope;
  final String country, region, city, isp, asn, countryCode;
  final double? lat, lon;
  final String source;

  bool get located => country.isNotEmpty;

  /// 跨境判断用的区域：港澳台单独算一个区域。
  String get zone {
    if (countryCode == 'CN' || country == '中国') {
      for (final r in const ['香港', '澳门', '台湾']) {
        if (region.startsWith(r) || city.startsWith(r)) return r;
      }
      return '中国';
    }
    if (countryCode == 'HK') return '香港';
    if (countryCode == 'MO') return '澳门';
    if (countryCode == 'TW') return '台湾';
    return country;
  }

  String get place {
    if (scope != IpScope.public) return scope.label;
    final parts = <String>[];
    for (final p in [country, _short(region), _short(city)]) {
      if (p.isNotEmpty && !parts.contains(p)) parts.add(p);
    }
    return parts.isEmpty ? '未知' : parts.join(' ');
  }

  /// 粗略坐标：在线接口直接给出；离线结果按省份取省会。
  (double, double)? get coordinates {
    if (lat != null && lon != null) return (lat!, lon!);
    if (zone != '中国' && zone != '香港' && zone != '澳门' && zone != '台湾') {
      return null;
    }
    final key = zone == '中国' ? _short(region) : zone;
    return _provinceCoords[key];
  }

  String get network {
    final as = asn.split(' ').first;
    if (isp.isEmpty) return as;
    return as.isEmpty ? isp : '$isp · $as';
  }

  static String _short(String s) {
    if (s.length > 2 &&
        (s.endsWith('省') || s.endsWith('市') || s.endsWith('特别行政区'))) {
      return s.replaceFirst(RegExp(r'(省|市|特别行政区)$'), '');
    }
    for (final p in const ['内蒙古', '广西', '西藏', '宁夏', '新疆']) {
      if (s.startsWith(p)) return p;
    }
    return s;
  }
}

/// ip2region xdb 3.0 格式的 IPv4 离线库（Apache-2.0，lionsoul2014/ip2region）。
/// 整个文件读入内存后查询只需一次向量索引加二分查找。
class Ip2Region {
  Ip2Region.fromBytes(this._data) : _view = ByteData.sublistView(_data);

  static const _headerLength = 256;
  static const _vectorBytes = 256 * 256 * 8;
  static const _segmentSize = 14;

  final Uint8List _data;
  final ByteData _view;

  /// 逐项检查整个文件：文件头、全部向量索引、全部分段索引（升序且不重叠）
  /// 和区域数据范围。返回问题描述，通过时返回 null。
  static String? validate(Uint8List data) => _inspect(data).$1;

  /// 返回 (问题, 分段数)。
  static (String?, int) _inspect(Uint8List data) {
    const indexBase = _headerLength + _vectorBytes;
    if (data.length <= indexBase) return ('文件过小，可能下载不完整', 0);
    final view = ByteData.sublistView(data);
    final version = view.getUint16(0, Endian.little);
    if (version != 2 && version != 3) {
      return ('不是 ip2region xdb 文件（版本 $version）', 0);
    }
    if (version == 3 && view.getUint16(16, Endian.little) != 4) {
      return ('不是 IPv4 库', 0);
    }
    final first = view.getUint32(8, Endian.little);
    final last = view.getUint32(12, Endian.little);
    if (first < indexBase ||
        last < first ||
        last + _segmentSize > data.length ||
        (last - first) % _segmentSize != 0) {
      return ('文件头的索引范围无效，文件可能被截断', 0);
    }
    for (var p = _headerLength; p < indexBase; p += 8) {
      final s = view.getUint32(p, Endian.little);
      final e = view.getUint32(p + 4, Endian.little);
      if (s == 0 && e == 0) continue;
      // 结束指针不含在内，最大可指向最后一个分段之后。
      if (s < first ||
          e > last + _segmentSize ||
          s > e ||
          (s - first) % _segmentSize != 0 ||
          (e - first) % _segmentSize != 0) {
        return ('向量索引第 ${(p - _headerLength) ~/ 8} 项越界', 0);
      }
    }
    var previous = -1;
    var count = 0;
    for (var p = first; p <= last; p += _segmentSize) {
      final start = view.getUint32(p, Endian.little);
      final end = view.getUint32(p + 4, Endian.little);
      final length = view.getUint16(p + 8, Endian.little);
      final ptr = view.getUint32(p + 10, Endian.little);
      if (start > end || start <= previous) {
        return ('第 $count 个分段乱序或重叠', count);
      }
      if (length == 0 || ptr < indexBase || ptr + length > data.length) {
        return ('第 $count 个分段的区域数据越界', count);
      }
      previous = end;
      count++;
    }
    try {
      for (final p in [first, last]) {
        final length = view.getUint16(p + 8, Endian.little);
        final ptr = view.getUint32(p + 10, Endian.little);
        utf8.decode(data.sublist(ptr, ptr + length));
      }
    } on FormatException {
      return ('区域数据不是有效的 UTF-8', count);
    }
    if (Ip2Region.fromBytes(data).search('8.8.8.8') == null) {
      return ('索引无法查询，文件可能已损坏', count);
    }
    return (null, count);
  }

  /// 返回原始记录，例如 `中国|广东省|深圳市|电信|CN`。
  String? search(String ip) {
    final address = InternetAddress.tryParse(ip);
    if (address == null || address.type != InternetAddressType.IPv4) {
      return null;
    }
    final b = address.rawAddress;
    final value = (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
    final vector = _headerLength + (b[0] * 256 + b[1]) * 8;
    if (vector + 8 > _data.length) return null;
    final start = _view.getUint32(vector, Endian.little);
    final end = _view.getUint32(vector + 4, Endian.little);
    if (start == 0 || end == 0) return null;
    var low = 0;
    var high = (end - start) ~/ _segmentSize;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final p = start + mid * _segmentSize;
      if (p + _segmentSize > _data.length) return null;
      if (value < _view.getUint32(p, Endian.little)) {
        high = mid - 1;
      } else if (value > _view.getUint32(p + 4, Endian.little)) {
        low = mid + 1;
      } else {
        final length = _view.getUint16(p + 8, Endian.little);
        final ptr = _view.getUint32(p + 10, Endian.little);
        if (length == 0 || ptr + length > _data.length) return null;
        return utf8.decode(_data.sublist(ptr, ptr + length));
      }
    }
    return null;
  }

  IpGeo? lookup(String ip) {
    final record = search(ip);
    if (record == null) return null;
    final f = record.split('|').map((s) => s == '0' ? '' : s).toList();
    if (f.length < 5 || f[0].isEmpty || f[0] == 'Reserved') return null;
    return IpGeo(
      scope: IpScope.public,
      country: f[0],
      region: f[1],
      city: f[2],
      isp: f[3],
      countryCode: f[4],
      source: '离线库',
    );
  }
}

/// 一个下载源。填写 [sha256] 时下载内容必须与之完全一致。
class Ip2RegionSource {
  const Ip2RegionSource(this.url, [this.sha256]);

  final String url;
  final String? sha256;

  Map<String, dynamic> toJson() => {'url': url, 'sha256': ?sha256};

  static Ip2RegionSource? fromJson(Object? json) {
    if (json is! Map || json['url'] is! String) return null;
    final sha = json['sha256'];
    return Ip2RegionSource(json['url'] as String, sha is String ? sha : null);
  }

  @override
  String toString() => sha256 == null ? url : '$url  $sha256';
}

/// 每行一个下载源：`地址` 或 `地址 SHA-256`，# 开头为注释。
(List<Ip2RegionSource>, String?) parseIp2RegionSources(String text) {
  final sources = <Ip2RegionSource>[];
  for (final (i, raw) in text.split('\n').indexed) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    final uri = Uri.tryParse(parts[0]);
    if (uri == null ||
        !(uri.scheme == 'https' || uri.scheme == 'http') ||
        uri.host.isEmpty) {
      return (const [], '第 ${i + 1} 行不是 http(s) 地址');
    }
    String? sha;
    if (parts.length > 1) {
      sha = parts[1].toLowerCase();
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) || parts.length > 2) {
        return (const [], '第 ${i + 1} 行的 SHA-256 应为 64 位十六进制');
      }
    }
    sources.add(Ip2RegionSource(parts[0], sha));
  }
  if (sources.isEmpty) return (const [], '至少填写一个下载地址');
  return (sources, null);
}

/// 安装时记录的校验清单，之后每次使用前据此核对文件。
class Ip2RegionManifest {
  const Ip2RegionManifest({
    required this.sha256,
    required this.size,
    required this.url,
    required this.downloadedAt,
    required this.segments,
  });

  final String sha256;
  final int size;
  final String url;
  final DateTime downloadedAt;
  final int segments;

  Map<String, dynamic> toJson() => {
    'sha256': sha256,
    'size': size,
    'url': url,
    'downloadedAt': downloadedAt.toIso8601String(),
    'segments': segments,
  };

  static Ip2RegionManifest? fromJson(Object? json) {
    if (json is! Map) return null;
    try {
      return Ip2RegionManifest(
        sha256: json['sha256'] as String,
        size: json['size'] as int,
        url: json['url'] as String,
        downloadedAt: DateTime.parse(json['downloadedAt'] as String),
        segments: json['segments'] as int,
      );
    } catch (_) {
      return null;
    }
  }
}

enum Ip2RegionHealth { missing, verified, corrupted }

class Ip2RegionStatus {
  const Ip2RegionStatus(this.health, {this.problem, this.manifest});

  static const missing = Ip2RegionStatus(Ip2RegionHealth.missing);

  final Ip2RegionHealth health;
  final String? problem;
  final Ip2RegionManifest? manifest;

  bool get verified => health == Ip2RegionHealth.verified;
}

/// 在后台 isolate 中计算 SHA-256 并做结构检查，避免卡住界面。
Future<({String sha256, String? problem, int segments})> _examine(
  Uint8List data,
) => Isolate.run(() {
  final (problem, segments) = Ip2Region._inspect(data);
  return (
    sha256: crypto.sha256.convert(data).toString(),
    problem: problem,
    segments: segments,
  );
});

/// 离线库不随安装包分发，由用户按需下载到应用数据目录。下载后写入校验
/// 清单；每次加载都先核对 SHA-256 和文件结构，不通过就停用。
class Ip2RegionStore {
  Ip2RegionStore._();

  static const approxSize = '约 11 MB';
  static const defaultSources = [
    Ip2RegionSource(
      'https://cdn.jsdelivr.net/gh/lionsoul2014/ip2region@master/data/ip2region_v4.xdb',
    ),
    Ip2RegionSource(
      'https://fastly.jsdelivr.net/gh/lionsoul2014/ip2region@master/data/ip2region_v4.xdb',
    ),
    Ip2RegionSource(
      'https://raw.githubusercontent.com/lionsoul2014/ip2region/master/data/ip2region_v4.xdb',
    ),
  ];

  /// 测试可替换存放目录。
  static Directory? debugFolder;

  static Directory get folder =>
      debugFolder ?? AppSupportPaths.directory('ip_geo');
  static File get file => File('${folder.path}/ip2region_v4.xdb');
  static File get _manifestFile => File('${folder.path}/ip2region_v4.json');
  static File get _sourcesFile => File('${folder.path}/sources.json');

  static bool get installed => file.existsSync();

  /// 最近一次加载或校验的结果。
  static Ip2RegionStatus status = Ip2RegionStatus.missing;

  static Future<Ip2Region?>? _loading;
  static (int, DateTime)? _loadedStat;

  static Future<List<Ip2RegionSource>> sources() async {
    try {
      final list = jsonDecode(await _sourcesFile.readAsString()) as List;
      final parsed = list.map(Ip2RegionSource.fromJson).nonNulls.toList();
      if (parsed.isNotEmpty) return parsed;
    } catch (_) {}
    return defaultSources;
  }

  /// 传入空列表或与默认值相同时恢复默认下载源。
  static Future<void> saveSources(List<Ip2RegionSource> list) async {
    final isDefault =
        list.isEmpty ||
        list.map((s) => '$s').join('\n') ==
            defaultSources.map((s) => '$s').join('\n');
    if (isDefault) {
      if (_sourcesFile.existsSync()) await _sourcesFile.delete();
      return;
    }
    await folder.create(recursive: true);
    await _sourcesFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(list),
    );
  }

  static Future<Ip2RegionManifest?> manifest() async {
    try {
      return Ip2RegionManifest.fromJson(
        jsonDecode(await _manifestFile.readAsString()),
      );
    } catch (_) {
      return null;
    }
  }

  /// 完整性校验：清单存在，大小和 SHA-256 与清单一致，结构检查通过。
  static Future<Ip2RegionStatus> verify() async => (await _verify()).$1;

  static Future<(Ip2RegionStatus, Uint8List?)> _verify() async {
    if (!file.existsSync()) return (status = Ip2RegionStatus.missing, null);
    final recorded = await manifest();
    Ip2RegionStatus bad(String problem) => status = Ip2RegionStatus(
      Ip2RegionHealth.corrupted,
      problem: problem,
      manifest: recorded,
    );
    if (recorded == null) return (bad('缺少校验清单，无法确认文件来源'), null);
    final Uint8List data;
    try {
      data = await file.readAsBytes();
    } catch (e) {
      return (bad('无法读取：$e'), null);
    }
    if (data.length != recorded.size) {
      return (bad('大小 ${data.length} 字节与清单记录 ${recorded.size} 字节不符'), null);
    }
    final result = await _examine(data);
    if (result.sha256 != recorded.sha256) {
      return (bad('SHA-256 与清单不符，文件已被修改或损坏'), null);
    }
    if (result.problem != null) return (bad(result.problem!), null);
    status = Ip2RegionStatus(Ip2RegionHealth.verified, manifest: recorded);
    return (status, data);
  }

  /// 先校验再加载；文件变动后重新校验。未安装或校验失败时返回 null。
  static Future<Ip2Region?> load() {
    final f = file;
    if (!f.existsSync()) {
      _loading = null;
      _loadedStat = null;
      status = Ip2RegionStatus.missing;
      return Future.value(null);
    }
    final stat = f.statSync();
    final key = (stat.size, stat.modified);
    if (_loading != null && _loadedStat == key) return _loading!;
    _loadedStat = key;
    IpGeoLookup._offline.clear();
    return _loading = () async {
      final (result, data) = await _verify();
      return result.verified ? Ip2Region.fromBytes(data!) : null;
    }();
  }

  /// 依次尝试各下载源。下载内容通过结构检查（填写了 SHA-256 时还须一致）
  /// 后才写入，并生成校验清单。[cancelled] 返回 true 时中止。
  static Future<Ip2RegionManifest> install({
    void Function(int received, int? total)? onProgress,
    bool Function()? cancelled,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    await folder.create(recursive: true);
    final part = File('${file.path}.part');
    final errors = <String>[];
    for (final source in await sources()) {
      final client = HttpClient()..connectionTimeout = timeout;
      try {
        final request = await client
            .getUrl(Uri.parse(source.url))
            .timeout(timeout);
        final response = await request.close().timeout(timeout);
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode}');
        }
        final total = response.contentLength > 0
            ? response.contentLength
            : null;
        final builder = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(timeout)) {
          if (cancelled?.call() ?? false) throw const _Cancelled();
          builder.add(chunk);
          onProgress?.call(builder.length, total);
        }
        final data = builder.takeBytes();
        if (total != null && data.length != total) {
          throw FormatException('只收到 ${data.length} / $total 字节');
        }
        final result = await _examine(data);
        if (cancelled?.call() ?? false) throw const _Cancelled();
        if (source.sha256 != null && result.sha256 != source.sha256) {
          throw FormatException('SHA-256 不符：${result.sha256}');
        }
        if (result.problem != null) throw FormatException(result.problem!);
        final recorded = Ip2RegionManifest(
          sha256: result.sha256,
          size: data.length,
          url: source.url,
          downloadedAt: DateTime.now(),
          segments: result.segments,
        );
        await part.writeAsBytes(data, flush: true);
        await _manifestFile.writeAsString(
          const JsonEncoder.withIndent('  ').convert(recorded),
          flush: true,
        );
        await part.rename(file.path);
        _reset();
        status = Ip2RegionStatus(Ip2RegionHealth.verified, manifest: recorded);
        return recorded;
      } on _Cancelled {
        rethrow;
      } catch (e) {
        errors.add('${Uri.parse(source.url).host}：$e');
      } finally {
        client.close(force: true);
        if (part.existsSync()) await part.delete();
      }
    }
    throw HttpException('全部下载源失败\n${errors.join('\n')}');
  }

  static Future<void> remove() async {
    for (final f in [file, _manifestFile]) {
      if (f.existsSync()) await f.delete();
    }
    _reset();
    status = Ip2RegionStatus.missing;
  }

  static void _reset() {
    _loading = null;
    _loadedStat = null;
    IpGeoLookup._offline.clear();
  }
}

class _Cancelled implements Exception {
  const _Cancelled();

  @override
  String toString() => '已取消下载';
}

/// 用户取消下载时 [Ip2RegionStore.install] 抛出的异常。
bool isInstallCancelled(Object error) => error is _Cancelled;

/// 按「离线优先、在线补充」合并归属信息，并缓存本次运行内的结果。
class IpGeoLookup {
  IpGeoLookup._();

  static const onlineService = 'ip-api.com';
  static final _offline = <String, IpGeo>{};
  static final _online = <String, IpGeo?>{};

  static Future<IpGeo> offline(String ip) async {
    final scope = ipScope(ip);
    if (scope != IpScope.public) return IpGeo(scope: scope);
    final cached = _offline[ip];
    if (cached != null) return cached;
    final db = await Ip2RegionStore.load();
    return _offline[ip] = db?.lookup(ip) ?? const IpGeo(scope: IpScope.public);
  }

  /// 批量在线查询。ip-api.com 免费接口只能走 HTTP，每分钟限 15 次批量请求。
  static Future<Map<String, IpGeo>> online(
    Iterable<String> ips, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final pending = {
      for (final ip in ips)
        if (ipScope(ip) == IpScope.public && !_online.containsKey(ip)) ip,
    }.toList();
    for (var i = 0; i < pending.length; i += 100) {
      final batch = pending.sublist(i, math.min(i + 100, pending.length));
      final client = HttpClient()..connectionTimeout = timeout;
      try {
        final request = await client
            .postUrl(
              Uri.parse(
                'http://ip-api.com/batch?fields=status,message,query,country,'
                'countryCode,regionName,city,isp,as,lat,lon',
              ),
            )
            .timeout(timeout);
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode([
            for (final ip in batch) {'query': ip, 'lang': 'zh-CN'},
          ]),
        );
        final response = await request.close().timeout(timeout);
        final body = await response
            .transform(utf8.decoder)
            .join()
            .timeout(timeout);
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode} $body'.trim());
        }
        for (final item in jsonDecode(body) as List) {
          final m = item as Map<String, dynamic>;
          final ip = m['query'] as String? ?? '';
          _online[ip] = m['status'] == 'success'
              ? IpGeo(
                  scope: IpScope.public,
                  country: m['country'] as String? ?? '',
                  region: m['regionName'] as String? ?? '',
                  city: m['city'] as String? ?? '',
                  isp: _carrier(m['isp'] as String? ?? ''),
                  asn: m['as'] as String? ?? '',
                  countryCode: m['countryCode'] as String? ?? '',
                  lat: (m['lat'] as num?)?.toDouble(),
                  lon: (m['lon'] as num?)?.toDouble(),
                  source: '在线',
                )
              : null;
        }
      } finally {
        client.close(force: true);
      }
    }
    return {for (final ip in ips) ip: ?_online[ip]};
  }

  /// 在线接口给的是英文注册名，统一成离线库的写法，便于逐跳比较。
  static String _carrier(String isp) {
    final s = isp.toLowerCase();
    if (s.contains('chinanet') || s.contains('china telecom')) return '电信';
    if (s.contains('unicom') || s.contains('china169')) return '联通';
    if (s.contains('china mobile') || s.contains('cmnet')) return '移动';
    if (s.contains('cernet') || s.contains('china education')) return '教育网';
    return isp;
  }

  /// 两边都判定在内地时离线库更准，保留离线位置只补 AS；离线库常把
  /// 国际出口记成内地省份，此时以在线结果为准。
  static IpGeo merge(IpGeo offline, IpGeo? online) {
    if (online == null || offline.scope != IpScope.public) return offline;
    if (offline.located &&
        offline.zone == '中国' &&
        online.zone == '中国' &&
        offline.region.isNotEmpty) {
      return IpGeo(
        scope: IpScope.public,
        country: offline.country,
        region: offline.region,
        city: offline.city,
        isp: offline.isp.isNotEmpty ? offline.isp : online.isp,
        asn: online.asn,
        countryCode: offline.countryCode,
        source: '离线库 + 在线 AS',
      );
    }
    return online;
  }
}

/// 路线分析的输入：一跳的地址、最小往返耗时和归属。
class RouteNode {
  const RouteNode(
    this.hop,
    this.address,
    this.minMs,
    this.geo, {
    this.notice,
    this.probe,
  });
  final TraceHop? probe;
  bool get silent => address == null && minMs == null;

  final String? notice;

  final int hop;
  final String? address;
  final double? minMs;
  final IpGeo? geo;
}

/// 每跳的网段标签、位置是否存疑、最大延迟突增点和一句话路线摘要。
class RouteAnalysis {
  RouteAnalysis._(
    this.tags,
    this.suspicious,
    this.jumpIndex,
    this.jumpMs,
    this.summary,
  );

  final List<String> tags;
  final List<bool> suspicious;
  final int? jumpIndex;
  final double jumpMs;
  final String summary;

  /// 光纤中往返 1 ms 最远约 100 km；再留 400 km 给省级坐标和测量误差。
  static const kmPerMs = 100.0;
  static const slackKm = 400.0;
  static const jumpThresholdMs = 20.0;

  /// 按 TTL 编号合并连续空行，分开标注之后有回包的区间与末段缺测。
  static String gaps(List<RouteNode> nodes) {
    final ranges = <String>[];
    for (var i = 0; i < nodes.length; i++) {
      if (!nodes[i].silent) continue;
      final start = nodes[i].hop;
      while (i + 1 < nodes.length &&
          nodes[i + 1].silent &&
          nodes[i + 1].hop == nodes[i].hop + 1) {
        i++;
      }
      final end = nodes[i].hop;
      final span = start == end ? '第 $start 跳' : '第 $start–$end 跳';
      final next = nodes.skip(i + 1).where((n) => !n.silent).firstOrNull;
      ranges.add(next == null ? span : '$span（第 ${next.hop} 跳有回复）');
    }
    return ranges.isEmpty ? '' : '无响应区间 · ${ranges.join('、')}';
  }

  factory RouteAnalysis.of(List<RouteNode> nodes) {
    final tags = List.filled(nodes.length, '');
    final suspicious = List.filled(nodes.length, false);
    IpGeo? origin;
    for (final n in nodes) {
      final g = n.geo;
      if (g != null && g.scope == IpScope.public && g.located) {
        origin = g;
        break;
      }
    }
    final target = nodes.lastWhereOrNull((n) => n.geo?.located ?? false)?.geo;
    final targetAs = _asNumber(target?.asn);
    final originAs = _asNumber(origin?.asn);
    final targetNet =
        target != null &&
        (targetAs.isNotEmpty
            ? targetAs != originAs
            : target.isp.isNotEmpty && target.isp != origin?.isp);
    var crossed = false;
    for (final (i, n) in nodes.indexed) {
      final g = n.geo;
      if (n.address == null) continue;
      if (g == null) continue;
      if (g.scope != IpScope.public) {
        tags[i] = g.scope.label;
        continue;
      }
      if (!g.located || origin == null) {
        tags[i] = '公网';
        continue;
      }
      final sameNet =
          targetNet &&
          (targetAs.isNotEmpty
              ? _asNumber(g.asn) == targetAs
              : g.isp == target.isp);
      if (g.zone != origin.zone) {
        tags[i] = crossed ? (sameNet ? '目标网络' : '境外') : '出境';
        crossed = true;
      } else {
        tags[i] = sameNet ? '目标网络' : (origin.zone == '中国' ? '国内' : '本地区');
      }
      final a = origin.coordinates, b = g.coordinates;
      if (a != null && b != null && n.minMs != null) {
        final km = _distanceKm(a, b);
        suspicious[i] = km > n.minMs! * kmPerMs + slackKm;
      }
    }

    int? jumpIndex;
    var jumpMs = 0.0;
    double? previous;
    for (final (i, n) in nodes.indexed) {
      final ms = n.minMs;
      if (ms == null) continue;
      if (previous != null && ms - previous > jumpMs) {
        jumpMs = ms - previous;
        jumpIndex = i;
      }
      previous = ms;
    }
    if (jumpMs < jumpThresholdMs) jumpIndex = null;

    // 同一区域、同一运营商的连续节点合并，位置取各跳共同的前缀。
    final groups = <String>[];
    var key = '';
    var place = <String>[];
    var tail = '';
    var count = 0;
    var exit = false;
    void flush() {
      if (count == 0) return;
      final label = [
        if (exit) '[出境]',
        if (place.isNotEmpty) place.join(' '),
        if (tail.isNotEmpty) tail,
      ].join(' ');
      groups.add(count > 1 ? '$label ×$count' : label);
    }

    for (final (i, n) in nodes.indexed) {
      final g = n.geo;
      if (n.address == null || g == null) continue;
      final public = g.scope == IpScope.public;
      final parts = !public
          ? [g.scope.label]
          : g.located
          ? g.place.replaceFirst(RegExp(r'^中国 '), '').split(' ')
          : ['未知'];
      final nextKey = public
          ? '${g.zone}|${g.isp}|${suspicious[i]}'
          : g.scope.label;
      var common = 0;
      while (common < place.length &&
          common < parts.length &&
          place[common] == parts[common]) {
        common++;
      }
      // 只合并同一地区的连续节点；跨省时另起一组，避免误报成首个省市。
      if (nextKey == key && tags[i] != '出境' && common > 0) {
        count++;
        place = place.sublist(0, common);
      } else {
        flush();
        key = nextKey;
        place = parts;
        tail = [
          if (public && g.isp.isNotEmpty) g.isp,
          if (suspicious[i]) '(存疑)',
        ].join(' ');
        count = 1;
        exit = tags[i] == '出境';
      }
    }
    flush();
    final silent = nodes.where((n) => n.silent).length;
    final buffer = StringBuffer(groups.join(' → '));
    if (nodes.isNotEmpty) {
      if (buffer.isNotEmpty) buffer.write('  ·  ');
      buffer.write('共 ${nodes.length} 跳');
      if (silent > 0) buffer.write('（$silent 跳无响应）');
    }
    if (jumpIndex != null) {
      buffer.write(
        '  ·  最大延迟突增：第 ${nodes[jumpIndex].hop} 跳 +${jumpMs.toStringAsFixed(0)} ms',
      );
    }
    if (silent > 0) buffer.write('\n${gaps(nodes)}');
    return RouteAnalysis._(
      tags,
      suspicious,
      jumpIndex,
      jumpMs,
      buffer.toString(),
    );
  }

  static String _asNumber(String? asn) => (asn ?? '').split(' ').first;

  static double _distanceKm((double, double) a, (double, double) b) {
    const r = 6371.0;
    double rad(double d) => d * math.pi / 180;
    final dLat = rad(b.$1 - a.$1), dLon = rad(b.$2 - a.$2);
    final h =
        math.pow(math.sin(dLat / 2), 2) +
        math.cos(rad(a.$1)) *
            math.cos(rad(b.$1)) *
            math.pow(math.sin(dLon / 2), 2);
    return 2 * r * math.asin(math.sqrt(h));
  }
}

extension<T> on List<T> {
  T? lastWhereOrNull(bool Function(T) test) {
    for (var i = length - 1; i >= 0; i--) {
      if (test(this[i])) return this[i];
    }
    return null;
  }
}

const _provinceCoords = <String, (double, double)>{
  '北京': (39.9, 116.4),
  '天津': (39.1, 117.2),
  '河北': (38.0, 114.5),
  '山西': (37.9, 112.5),
  '内蒙古': (40.8, 111.7),
  '辽宁': (41.8, 123.4),
  '吉林': (43.9, 125.3),
  '黑龙江': (45.8, 126.5),
  '上海': (31.2, 121.5),
  '江苏': (32.1, 118.8),
  '浙江': (30.3, 120.2),
  '安徽': (31.9, 117.3),
  '福建': (26.1, 119.3),
  '江西': (28.7, 115.9),
  '山东': (36.7, 117.0),
  '河南': (34.8, 113.7),
  '湖北': (30.6, 114.3),
  '湖南': (28.2, 113.0),
  '广东': (23.1, 113.3),
  '广西': (22.8, 108.3),
  '海南': (20.0, 110.3),
  '重庆': (29.6, 106.5),
  '四川': (30.7, 104.1),
  '贵州': (26.6, 106.7),
  '云南': (25.0, 102.7),
  '西藏': (29.7, 91.1),
  '陕西': (34.3, 108.9),
  '甘肃': (36.1, 103.8),
  '青海': (36.6, 101.8),
  '宁夏': (38.5, 106.3),
  '新疆': (43.8, 87.6),
  '香港': (22.3, 114.2),
  '澳门': (22.2, 113.5),
  '台湾': (25.0, 121.5),
};
