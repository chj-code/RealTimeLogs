import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:flutter_app_console/net_tools/connectivity/ip_geo.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只含 8.0.0.0/8 一段的最小 xdb 3.0 IPv4 库。
Uint8List _miniXdb() {
  const header = 256, vector = 256 * 256 * 8;
  final region = Uint8List.fromList(
    'United States|0|0|Google LLC|US'.codeUnits,
  );
  final segment = header + vector;
  final data = ByteData(segment + 14 + region.length);
  data.setUint16(0, 3, Endian.little);
  data.setUint16(16, 4, Endian.little);
  data.setUint32(8, segment, Endian.little);
  data.setUint32(12, segment, Endian.little);
  for (var b1 = 0; b1 < 256; b1++) {
    final p = header + (8 * 256 + b1) * 8;
    data.setUint32(p, segment, Endian.little);
    data.setUint32(p + 4, segment, Endian.little);
  }
  data.setUint32(segment, 0x08000000, Endian.little);
  data.setUint32(segment + 4, 0x08ffffff, Endian.little);
  data.setUint16(segment + 8, region.length, Endian.little);
  data.setUint32(segment + 10, segment + 14, Endian.little);
  final bytes = data.buffer.asUint8List();
  bytes.setAll(segment + 14, region);
  return bytes;
}

/// 完整库不随仓库分发：设置 IP2REGION_XDB 或先在 App 里下载后才运行相关用例。
File? _realDb() {
  final candidates = [
    Platform.environment['IP2REGION_XDB'],
    '${Platform.environment['HOME']}/Library/Application Support/FlutterAppConsole/ip_geo/ip2region_v4.xdb',
    '/tmp/jsd.xdb',
  ];
  for (final path in candidates.nonNulls) {
    final file = File(path);
    if (file.existsSync() && file.lengthSync() > 1000000) return file;
  }
  return null;
}

void main() {
  test('地址范围识别内网、运营商内网和公网', () {
    expect(ipScope('10.1.9.1'), IpScope.private);
    expect(ipScope('172.20.0.1'), IpScope.private);
    expect(ipScope('172.32.0.1'), IpScope.public);
    expect(ipScope('192.168.1.1'), IpScope.private);
    expect(ipScope('100.64.1.1'), IpScope.carrier);
    expect(ipScope('100.128.0.1'), IpScope.public);
    expect(ipScope('127.0.0.1'), IpScope.loopback);
    expect(ipScope('169.254.3.4'), IpScope.linkLocal);
    expect(ipScope('8.8.8.8'), IpScope.public);
    expect(ipScope('fd00::1'), IpScope.private);
    expect(ipScope('fe80::1'), IpScope.linkLocal);
    expect(ipScope('2001:4860:4860::8888'), IpScope.public);
  });

  test('下载源解析：地址、可选 SHA-256、注释和错误提示', () {
    final sha = 'A' * 64;
    final (list, error) = parseIp2RegionSources(
      '# 公司镜像\nhttps://mirror.local/a.xdb  $sha\n\nhttp://10.0.0.2/b.xdb\n',
    );
    expect(error, isNull);
    expect(list.map((s) => s.url), [
      'https://mirror.local/a.xdb',
      'http://10.0.0.2/b.xdb',
    ]);
    expect(list.first.sha256, 'a' * 64);
    expect(list.last.sha256, isNull);
    expect(parseIp2RegionSources('ftp://x/a').$2, contains('第 1 行'));
    expect(parseIp2RegionSources('https://x/a abc').$2, contains('SHA-256'));
    expect(parseIp2RegionSources('# 只有注释').$2, contains('至少'));
  });

  test('结构检查拒绝非 xdb、截断和乱序文件，最小库可查询', () {
    expect(Ip2Region.validate(Uint8List(100)), contains('过小'));
    final bad = _miniXdb()..[0] = 9;
    expect(Ip2Region.validate(bad), contains('不是 ip2region'));
    final mini = _miniXdb();
    expect(Ip2Region.validate(mini), isNull);
    final truncated = Uint8List.sublistView(mini, 0, mini.length - 40);
    expect(Ip2Region.validate(truncated), contains('截断'));
    final pointer = ByteData.sublistView(_miniXdb());
    pointer.setUint32(256 + 8 * 256 * 8, 1, Endian.little);
    expect(Ip2Region.validate(pointer.buffer.asUint8List()), contains('向量索引'));
    final inverted = ByteData.sublistView(_miniXdb());
    inverted.setUint32(256 + 256 * 256 * 8, 0x09000000, Endian.little);
    expect(Ip2Region.validate(inverted.buffer.asUint8List()), contains('乱序'));
    final db = Ip2Region.fromBytes(mini);
    expect(db.lookup('8.8.4.4')!.isp, 'Google LLC');
    expect(db.lookup('9.9.9.9'), isNull);
  });

  group('按需下载与完整性校验', () {
    late HttpServer server;
    late Directory dir;
    var body = Uint8List(0);
    String url(String path) => 'http://127.0.0.1:${server.port}/$path';

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('ip_geo_');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.uri.path == '/missing') {
          request.response.statusCode = 404;
        } else {
          request.response.contentLength = body.length;
          request.response.add(body);
        }
        await request.response.close();
      });
      Ip2RegionStore.debugFolder = Directory('${dir.path}/ip_geo');
      await Ip2RegionStore.saveSources([
        Ip2RegionSource(url('missing')),
        Ip2RegionSource(url('xdb')),
      ]);
    });

    tearDown(() async {
      await Ip2RegionStore.remove();
      Ip2RegionStore.debugFolder = null;
      await server.close(force: true);
      await dir.delete(recursive: true);
    });

    test('自定义源持久化，恢复默认时删除配置', () async {
      expect((await Ip2RegionStore.sources()).last.url, url('xdb'));
      await Ip2RegionStore.saveSources(Ip2RegionStore.defaultSources);
      expect(await Ip2RegionStore.sources(), Ip2RegionStore.defaultSources);
      expect(File('${dir.path}/ip_geo/sources.json').existsSync(), isFalse);
    });

    test('换源下载、写入清单，删除后回到未安装', () async {
      body = _miniXdb();
      expect(Ip2RegionStore.installed, isFalse);
      expect((await IpGeoLookup.offline('8.8.8.8')).located, isFalse);
      int? last, total;
      final manifest = await Ip2RegionStore.install(
        onProgress: (r, t) {
          last = r;
          total = t;
        },
      );
      expect(last, body.length);
      expect(total, body.length);
      expect(manifest.sha256, sha256.convert(body).toString());
      expect(manifest.url, url('xdb'));
      expect(manifest.segments, 1);
      expect(File('${Ip2RegionStore.file.path}.part').existsSync(), isFalse);
      expect((await Ip2RegionStore.verify()).verified, isTrue);
      expect((await IpGeoLookup.offline('8.8.8.8')).isp, 'Google LLC');
      await Ip2RegionStore.remove();
      expect(Ip2RegionStore.installed, isFalse);
      expect(Ip2RegionStore.status.health, Ip2RegionHealth.missing);
      expect((await IpGeoLookup.offline('8.8.8.8')).located, isFalse);
    });

    test('下载源附带的 SHA-256 不符时拒绝，一致时安装', () async {
      body = _miniXdb();
      await Ip2RegionStore.saveSources([Ip2RegionSource(url('xdb'), 'f' * 64)]);
      await expectLater(
        Ip2RegionStore.install(),
        throwsA(
          isA<HttpException>().having(
            (e) => e.message,
            'message',
            contains('SHA-256 不符'),
          ),
        ),
      );
      expect(Ip2RegionStore.installed, isFalse);
      await Ip2RegionStore.saveSources([
        Ip2RegionSource(url('xdb'), sha256.convert(body).toString()),
      ]);
      await Ip2RegionStore.install();
      expect((await Ip2RegionStore.verify()).verified, isTrue);
    });

    test('使用前校验：文件被篡改或缺少清单时停用', () async {
      body = _miniXdb();
      await Ip2RegionStore.install();
      expect(await Ip2RegionStore.load(), isNotNull);

      final bytes = Ip2RegionStore.file.readAsBytesSync();
      bytes[bytes.length - 1] ^= 0x01;
      Ip2RegionStore.file.writeAsBytesSync(bytes);
      final tampered = await Ip2RegionStore.verify();
      expect(tampered.health, Ip2RegionHealth.corrupted);
      expect(tampered.problem, contains('SHA-256'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      Ip2RegionStore.file.setLastModifiedSync(DateTime(2001));
      expect(await Ip2RegionStore.load(), isNull);
      expect((await IpGeoLookup.offline('8.8.8.8')).located, isFalse);

      Ip2RegionStore.file.writeAsBytesSync(bytes..[bytes.length - 1] ^= 0x01);
      File('${dir.path}/ip_geo/ip2region_v4.json').deleteSync();
      final orphan = await Ip2RegionStore.verify();
      expect(orphan.problem, contains('缺少校验清单'));
    });

    test('下载内容损坏或取消时不留下文件', () async {
      body = Uint8List(600000);
      await expectLater(
        Ip2RegionStore.install(),
        throwsA(
          isA<HttpException>().having(
            (e) => e.message,
            'message',
            contains('不是 ip2region'),
          ),
        ),
      );
      body = _miniXdb();
      Object? error;
      try {
        await Ip2RegionStore.install(cancelled: () => true);
      } catch (e) {
        error = e;
      }
      expect(isInstallCancelled(error!), isTrue);
      expect(Ip2RegionStore.installed, isFalse);
      expect(
        Ip2RegionStore.folder.listSync().map((f) => f.path.split('/').last),
        ['sources.json'],
      );
    });
  });

  test('合并：内地以离线为准补 AS，在线判定境外时以在线为准', () {
    const offline = IpGeo(
      scope: IpScope.public,
      country: '中国',
      region: '广东省',
      city: '深圳市',
      isp: '电信',
      countryCode: 'CN',
    );
    const cn = IpGeo(
      scope: IpScope.public,
      country: '中国',
      region: '广东',
      city: '广州',
      isp: '电信',
      asn: 'AS4134 CHINANET BACKBONE',
      countryCode: 'CN',
    );
    final merged = IpGeoLookup.merge(offline, cn);
    expect(merged.place, '中国 广东 深圳');
    expect(merged.network, '电信 · AS4134');

    const wrong = IpGeo(
      scope: IpScope.public,
      country: '中国',
      region: '福建省',
      countryCode: 'CN',
    );
    const hk = IpGeo(
      scope: IpScope.public,
      country: '香港',
      region: 'Kowloon',
      city: '香港',
      isp: 'CTHKI',
      countryCode: 'HK',
    );
    expect(IpGeoLookup.merge(wrong, hk).zone, '香港');
  });

  test('路线分析：网段、存疑定位、延迟突增和摘要', () {
    IpGeo cn(String region, String city) => IpGeo(
      scope: IpScope.public,
      country: '中国',
      region: region,
      city: city,
      isp: '电信',
      countryCode: 'CN',
    );
    const hk = IpGeo(
      scope: IpScope.public,
      country: '香港',
      city: '香港',
      isp: 'CTHKI',
      countryCode: 'HK',
      lat: 22.3,
      lon: 114.2,
    );
    const google = IpGeo(
      scope: IpScope.public,
      country: 'United States',
      region: 'California',
      isp: 'Google LLC',
      countryCode: 'US',
    );
    const lan = IpGeo(scope: IpScope.private);
    final nodes = [
      const RouteNode(1, '10.1.110.1', 4.4, lan),
      const RouteNode(2, '10.1.9.1', 2.7, lan),
      RouteNode(3, '14.153.255.1', 5.2, cn('广东省', '深圳市')),
      const RouteNode(4, null, null, null),
      RouteNode(5, '202.97.65.57', 6.1, cn('北京市', '北京市')),
      const RouteNode(6, '203.22.178.189', 22.3, hk),
      const RouteNode(7, '203.22.178.22', 163.9, hk),
      const RouteNode(8, '8.8.8.8', 166.3, google),
    ];
    final a = RouteAnalysis.of(nodes);
    expect(a.tags, ['局域网', '局域网', '国内', '', '国内', '出境', '境外', '目标网络']);
    expect(a.suspicious[4], isTrue, reason: '6 ms 到不了北京');
    expect(a.suspicious[2], isFalse);
    expect(a.suspicious[5], isFalse);
    expect(a.jumpIndex, 6);
    expect(a.jumpMs, closeTo(141.6, 0.1));
    expect(a.summary, contains('局域网 ×2 → 广东 深圳 电信 → 北京 电信 (存疑)'));
    expect(a.summary, contains('[出境] 香港 CTHKI ×2 → United States'));
    expect(a.summary, contains('共 8 跳（1 跳无响应）'));
    expect(a.summary, contains('第 7 跳 +142 ms'));
    final crossProvince = RouteAnalysis.of([
      RouteNode(1, '14.153.255.1', 3, cn('广东省', '深圳市')),
      RouteNode(2, '101.95.1.1', 28, cn('上海市', '上海市')),
    ]);
    expect(crossProvince.summary, isNot(contains('广东 深圳 电信 ×2')));
    expect(crossProvince.summary, contains('上海'));
    final merged = RouteAnalysis.of([
      RouteNode(1, '14.153.255.1', 3, cn('广东省', '深圳市')),
      RouteNode(2, '14.147.203.25', 3, cn('广东省', '广州市')),
    ]);
    expect(merged.summary, startsWith('广东 电信 ×2'));
  });

  final real = _realDb();
  test('完整离线库查询国内外地址', () {
    final bytes = real!.readAsBytesSync();
    expect(Ip2Region.validate(bytes), isNull);
    final db = Ip2Region.fromBytes(bytes);
    final sz = db.lookup('14.153.255.1')!;
    expect(sz.place, '中国 广东 深圳');
    expect(sz.isp, '电信');
    expect(sz.coordinates, isNotNull);
    expect(db.lookup('8.8.8.8')!.isp, 'Google LLC');
    expect(db.lookup('10.1.9.1'), isNull);
    expect(db.lookup('2001:4860:4860::8888'), isNull);
  }, skip: real == null ? '未找到完整离线库' : false);
}
