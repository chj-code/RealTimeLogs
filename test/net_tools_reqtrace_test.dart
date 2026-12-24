import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/http_request.dart';
import 'package:flutter_app_console/net_tools/ip_geo.dart';
import 'package:flutter_app_console/net_tools/net_ui.dart';
import 'package:flutter_app_console/net_tools/req_trace.dart';
import 'package:flutter_app_console/net_tools/req_trace_cdn.dart';
import 'package:flutter_app_console/net_tools/req_trace_tls.dart';
import 'package:flutter_app_console/net_tools/tools_reqtrace.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _serverHello({
  int cipher = 0x1301,
  String? alpn = 'h2',
  bool tls13 = true,
  List<int>? random,
}) {
  final ext = <int>[
    if (tls13) ...[0x00, 0x2B, 0x00, 0x02, 0x03, 0x04],
    if (alpn != null) ...[
      0x00,
      0x10,
      0x00,
      alpn.length + 3,
      0x00,
      alpn.length + 1,
      alpn.length,
      ...ascii.encode(alpn),
    ],
  ];
  final body = <int>[
    0x03,
    0x03,
    ...random ?? List.filled(32, 7),
    0x00,
    cipher >> 8,
    cipher & 0xff,
    0x00,
    ext.length >> 8,
    ext.length & 0xff,
    ...ext,
  ];
  final handshake = [0x02, 0x00, body.length >> 8, body.length & 0xff, ...body];
  return Uint8List.fromList([
    0x16,
    0x03,
    0x03,
    handshake.length >> 8,
    handshake.length & 0xff,
    ...handshake,
  ]);
}

Future<ServerSocket> _raw(FutureOr<void> Function(Socket) handle) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((s) async {
    await s.first;
    await handle(s);
    await s.close();
  });
  return server;
}

void main() {
  setUpAll(() => HttpOverrides.global = null);

  group('TLS ServerHello', () {
    test('解析 TLS 1.3、密码套件和 ALPN', () {
      final hello = TlsHelloProbe.parse(_serverHello())!;
      expect(hello.version, 'TLS 1.3');
      expect(hello.cipher, 'TLS_AES_128_GCM_SHA256');
      expect(hello.alpn, 'h2');
      expect(hello.retry, isFalse);
      expect(hello.alert, isNull);
    });

    test('TLS 1.2、未知套件、数据不足与告警', () {
      final hello = TlsHelloProbe.parse(
        _serverHello(tls13: false, alpn: null, cipher: 0xABCD),
      )!;
      expect(hello.version, 'TLS 1.2');
      expect(hello.cipher, '0xabcd');
      final full = _serverHello();
      expect(TlsHelloProbe.parse(full.sublist(0, 20)), isNull);
      final alert = TlsHelloProbe.parse(
        Uint8List.fromList([0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28]),
      )!;
      expect(alert.alert, contains('服务器拒绝握手'));
      expect(
        () => TlsHelloProbe.parse(
          Uint8List.fromList([0x17, 3, 3, 0, 4, 1, 2, 3, 4]),
        ),
        throwsFormatException,
      );
    });

    test('ClientHello 带 SNI 与 ALPN', () {
      final hello = TlsHelloProbe.clientHello('example.com');
      expect(hello[0], 0x16);
      expect(hello[5], 0x01);
      final text = latin1.decode(hello);
      expect(text, contains('example.com'));
      expect(text, contains('h2'));
      expect(text, contains('http/1.1'));
    });
  });

  group('CDN 识别', () {
    test('Cloudflare 边缘与缓存', () {
      final info = CdnDetector.detect([
        ('CF-Ray', 'a6e6583f9d535024-HKG'),
        ('CF-Cache-Status', 'HIT'),
        ('Server', 'cloudflare'),
        ('Age', '12'),
      ]);
      expect(info.vendor, 'Cloudflare');
      expect(info.layers.single.pop, 'HKG 香港');
      expect(info.layers.single.cache, 'HIT');
      expect(info.summary, contains('已缓存 12 秒'));
    });

    test('Fastly 多层节点按客户端到源站排列', () {
      final info = CdnDetector.detect([
        ('X-Served-By', 'cache-iad-kiad7000001-IAD, cache-nrt-rjtf7700042-NRT'),
        ('X-Cache', 'MISS, HIT'),
      ]);
      expect(info.vendor, 'Fastly');
      expect(info.layers.map((l) => l.pop), ['NRT 东京', 'IAD 华盛顿']);
      expect(info.layers.map((l) => l.cache), ['HIT', 'MISS']);
    });

    test('CloudFront、CNAME 与 Via', () {
      expect(
        CdnDetector.detect([
          ('X-Amz-Cf-Pop', 'SIN2-P1'),
          ('X-Cache', 'Hit from cloudfront'),
        ]).layers.single.toString(),
        'CloudFront 边缘 · SIN 新加坡 · 缓存 HIT',
      );
      expect(
        CdnDetector.detect(
          [],
          cnames: ['www.example.com.w.kunlunsl.com.'],
        ).vendor,
        '阿里云 CDN',
      );
      final via = CdnDetector.detect([('Via', '1.1 varnish, 1.1 squid (HIT)')]);
      expect(via.vendor, isNull);
      expect(via.layers.map((l) => l.name), ['代理 squid', '代理 varnish']);
      expect(CdnDetector.detect([('Server', 'nginx')]).isEmpty, isTrue);
    });
  });

  group('请求追踪', () {
    late HttpServer a;
    late HttpServer b;
    final seen = <String, HttpHeaders>{};
    final bodies = <String, String>{};

    setUpAll(() async {
      b = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      a = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      Future<void> handle(HttpRequest r, String origin) async {
        final key = '$origin ${r.method} ${r.uri.path}';
        seen[key] = r.headers;
        bodies[key] = await utf8.decodeStream(r);
        final res = r.response;
        switch (r.uri.path) {
          case '/start':
            res
              ..statusCode = 302
              ..headers.set('location', 'http://127.0.0.1:${b.port}/next');
          case '/next':
            res
              ..statusCode = 301
              ..headers.set('location', '/final');
          case '/final':
            res.headers
              ..set('content-type', 'text/plain')
              ..set('content-encoding', 'gzip')
              ..set('cf-ray', '123-NRT');
            res.add(gzip.encode(utf8.encode('你好，链路')));
          case '/see-other':
            res
              ..statusCode = 303
              ..headers.set('location', '/final');
          case '/temp':
            res
              ..statusCode = 307
              ..headers.set('location', '/echo');
          case '/echo':
            res.write(bodies[key]);
          case '/loop':
            res
              ..statusCode = 302
              ..headers.set('location', '/loop');
        }
        await res.close();
      }

      a.listen((r) => handle(r, 'a'));
      b.listen((r) => handle(r, 'b'));
    });

    tearDownAll(() async {
      await a.close(force: true);
      await b.close(force: true);
    });

    test('跨源跳转链：去掉认证头、解压正文、识别 CDN 和事件', () async {
      seen.clear();
      final tracer = RequestTracer(
        ProbeRequest(
          'http://127.0.0.1:${a.port}/start',
          headers: 'Authorization: Bearer x\nX-Trace: 1',
        ),
      );
      final trace = await tracer.run();
      expect(trace.hops.map((h) => h.status), [302, 301, 200]);
      expect(trace.hops.map((h) => h.uri.path), ['/start', '/next', '/final']);
      expect(seen['a GET /start']!.value('authorization'), 'Bearer x');
      expect(seen['b GET /next']!.value('authorization'), isNull);
      expect(seen['b GET /next']!.value('x-trace'), '1');
      final last = trace.hops.last;
      expect(utf8.decode(last.decodedBody.bytes), '你好，链路');
      expect(last.decodedBody.note, '已解压 gzip');
      expect(last.cdn!.vendor, 'Cloudflare');
      expect(last.dnsMs, isNotNull);
      expect(last.connectMs! >= last.dnsMs!, isTrue);
      expect(last.firstByteMs! >= last.sentMs!, isTrue);
      expect(
        trace.hops.first.redirect.toString(),
        'http://127.0.0.1:${b.port}/next',
      );
      final layers = trace.events.map((e) => e.layer).toSet();
      expect(
        layers,
        containsAll([TraceLayer.tcp, TraceLayer.http, TraceLayer.info]),
      );
      expect(
        trace.events.where((e) => e.summary.contains('已移除 1 个请求头')),
        hasLength(1),
      );
      final sent = trace.events.firstWhere(
        (e) => e.direction == '→' && e.layer == TraceLayer.http,
      );
      expect(latin1.decode(sent.data!), startsWith('GET /start HTTP/1.1\r\n'));

      final har = jsonDecode(traceToHar(trace)) as Map;
      final entries = har['log']['entries'] as List;
      expect(entries, hasLength(3));
      expect(entries.first['response']['redirectURL'], contains('/next'));
      expect(entries.last['response']['content']['text'], '你好，链路');
      expect(
        (entries.last['timings'] as Map).keys,
        containsAll(['dns', 'connect', 'send', 'wait', 'receive']),
      );
      expect(traceReport(trace), contains('CDN / 代理：Cloudflare'));
    });

    test('关闭跨源跳转时停在其他源', () async {
      final trace = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${a.port}/start'),
        crossOrigin: false,
      ).run();
      expect(trace.hops, hasLength(1));
      expect(trace.stopped, contains('其他源'));
    });

    test('303 改为 GET，307 保留方法和正文，循环跳转停止', () async {
      bodies.clear();
      final seeOther = await RequestTracer(
        ProbeRequest(
          'http://127.0.0.1:${a.port}/see-other',
          method: 'POST',
          headers: 'Content-Type: text/plain',
          body: 'data',
        ),
      ).run();
      expect(seeOther.hops.map((h) => h.request.method), ['POST', 'GET']);
      expect(seeOther.hops.last.request.headers, isEmpty);

      final temp = await RequestTracer(
        ProbeRequest(
          'http://127.0.0.1:${a.port}/temp',
          method: 'PUT',
          body: 'keep',
        ),
      ).run();
      expect(temp.hops.map((h) => h.request.method), ['PUT', 'PUT']);
      expect(utf8.decode(temp.hops.last.body), 'keep');

      final loop = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${a.port}/loop'),
      ).run();
      expect(loop.hops, hasLength(1));
      expect(loop.stopped, contains('循环'));
    });

    test('分块正文、中间响应与提前中断', () async {
      final chunked = await _raw((s) async {
        s.add(
          latin1.encode(
            'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWi',
          ),
        );
        await s.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        s.add(latin1.encode('ki\r\n5;x=1\r\npedia\r\n0\r\nX-T: 1\r\n\r\n'));
      });
      final ok = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${chunked.port}/'),
      ).run();
      expect(ok.hops.single.interim, ['HTTP/1.1 100 Continue']);
      expect(utf8.decode(ok.hops.single.body), 'Wikipedia');
      expect(ok.hops.single.error, isNull);
      await chunked.close();

      final short = await _raw(
        (s) => s.add(
          latin1.encode('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabc'),
        ),
      );
      final bad = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${short.port}/'),
      ).run();
      expect(bad.hops.single.error, contains('提前中断'));
      expect(bad.events.last.layer, TraceLayer.error);
      await short.close();
    });

    test('连接失败记录错误', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();
      final trace = await RequestTracer(
        ProbeRequest('http://127.0.0.1:$port/'),
        timeout: const Duration(seconds: 3),
      ).run();
      expect(trace.hops.single.connects.single.error, isNotNull);
      expect(trace.hops.single.error, contains('连接失败'));
    });
  });

  group('多 IP 对比', () {
    late HttpServer server;
    setUpAll(() async {
      server = await HttpServer.bind(InternetAddress.anyIPv6, 0);
      server.listen((r) async {
        await r.drain<void>();
        r.response
          ..headers.set('content-type', 'text/plain')
          ..headers.set('set-cookie', 'a=1; Path=/')
          ..write('same body');
        await r.response.close();
      });
    });
    tearDownAll(() => server.close(force: true));

    test('对比进度不把进行中或停止当失败，HTTP 失败不参与最快排名', () {
      final request = ProbeRequest('http://example.test');
      final trace = RequestTrace(request);
      final main = ChainHop(0, request, 0);
      trace.hops.add(main);
      final targets = trace.compareTargets[0] = [
        '192.0.2.1',
        '192.0.2.2',
        '::1',
        '::2',
      ];
      final active = ChainHop(0, request, 200, pinned: targets[0]);
      final list = trace.variants[0] = [active];
      String summary() => compareSummary(main, list, trace);
      expect(summary(), contains('3 个等待中'));
      expect(summary(), contains('1 个请求中'));
      expect(summary(), isNot(contains('失败')));
      active
        ..totalMs = 1
        ..status = 503;
      list.add(
        ChainHop(0, request, 202, pinned: targets[1])
          ..status = 200
          ..totalMs = 21,
      );
      list.add(
        ChainHop(0, request, 230, pinned: targets[2])
          ..status = 200
          ..totalMs = 32,
      );
      expect(summary(), contains('最快 192.0.2.2'));
      expect(summary(), contains('1 个 HTTP 错误'));
      expect(summary(), contains('状态码不一致'));
      list.last.error = '已停止';
      trace.compareStopped = true;
      expect(summary(), contains('1 个已停止'));
      expect(summary(), contains('1 个未执行'));
      expect(summary(), isNot(contains('失败')));
      expect(trace.allHops.map((h) => h.pinned), isNot(contains(targets.last)));
    });

    test('localhost 的每个地址都直连请求一次并对比', () async {
      final addresses = await InternetAddress.lookup('localhost');
      final trace = await RequestTracer(
        ProbeRequest('http://localhost:${server.port}/'),
        dnsServer: '127.0.0.1',
        timeout: const Duration(seconds: 3),
      ).run();
      expect(trace.hops.single.status, 200);
      if (addresses.map((a) => a.address).toSet().length < 2) {
        expect(trace.variants, isEmpty);
        return;
      }
      final list = trace.variants[0]!;
      expect(
        list.map((v) => v.pinned).toSet(),
        containsAll(['127.0.0.1', '::1']),
      );
      for (final v in list) {
        expect(v.status, 200, reason: v.pinned);
        expect(v.remoteAddress, v.pinned);
        expect(v.label, '#1 @${v.pinned}');
        expect(v.digest, list.first.digest);
      }
      expect(trace.compareDone, list.length);
      expect(trace.compareTargets[0], list.map((h) => h.pinned));
      expect(trace.events.map((e) => e.label), contains('#1 @::1'));
      final summary = compareSummary(trace.hops.first, list, trace);
      expect(summary, contains('状态码一致 200'));
      expect(summary, contains('正文一致'));
      final har = jsonDecode(traceToHar(trace)) as Map;
      expect(har['log']['entries'], hasLength(1 + list.length));
      expect(traceReport(trace), contains('多 IP 对比 [1] localhost'));
    });

    test('仅监听 IPv4 时，IPv6 连接失败显示具体原因，IPv4 仍然成功', () async {
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => local.close(force: true));
      local.listen((r) => r.response.close());
      final trace = await RequestTracer(
        ProbeRequest('http://localhost:${local.port}/'),
        dnsServer: '127.0.0.1',
        timeout: const Duration(seconds: 3),
      ).run();
      expect(trace.hops.single.status, 200);
      final variants = trace.variants[0];
      if (variants == null) {
        expect(trace.hops.single.dns.systemAddresses.toSet(), hasLength(1));
        return;
      }
      expect(variants.firstWhere((v) => v.pinned == '127.0.0.1').status, 200);
      for (final v in variants.where((v) => v.isIpv6)) {
        expect(v.connects.single.error, isNotNull);
        expect(v.error, v.connects.single.error);
        expect(v.error, isNot(contains('全部地址')));
      }
    });

    test('非 GET / HEAD 不重复发送；关闭后不对比', () async {
      final post = await RequestTracer(
        ProbeRequest(
          'http://localhost:${server.port}/',
          method: 'POST',
          body: 'x',
        ),
        dnsServer: '127.0.0.1',
        timeout: const Duration(seconds: 3),
      ).run();
      expect(post.variants, isEmpty);
      if ((await InternetAddress.lookup('localhost')).length > 1) {
        expect(post.compareNote, contains('未对多个地址重复发送'));
      }
      final off = await RequestTracer(
        ProbeRequest('http://localhost:${server.port}/'),
        compareAddresses: false,
        dnsServer: '127.0.0.1',
        timeout: const Duration(seconds: 3),
      ).run();
      expect(off.variants, isEmpty);
    });

    test('请求细节：时延分解、传输、安全', () async {
      final trace = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${server.port}/'),
      ).run();
      final details = hopDetails(trace.hops.single, trace);
      String? value(String label) =>
          details.where((d) => d.label == label).firstOrNull?.value;
      expect(value('TCP 握手'), contains('网络往返'));
      expect(value('服务器处理（估算）'), isNotNull);
      expect(value('长度方式'), isNotNull);
      expect(value('Set-Cookie'), contains('未设 HttpOnly'));
      expect(details.firstWhere((d) => d.label == '传输').tone, 'warn');
      expect(value('正文摘要'), startsWith('SHA-256 '));
      expect(
        details.map((d) => d.group).toSet(),
        containsAll(['连接', '时延分解', '传输', 'HTTP', '安全']),
      );
    });
  });

  group('多次追踪', () {
    late HttpServer server;
    var hits = 0;
    setUpAll(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        await r.drain<void>();
        if (r.uri.path == '/go') {
          r.response
            ..statusCode = 302
            ..headers.set('location', '/');
        } else if (++hits == 2) {
          r.response.statusCode = 503;
        } else {
          r.response.write('ok');
        }
        await r.response.close();
      });
    });
    tearDownAll(() => server.close(force: true));

    test('每轮摘要累计跳转链各阶段，统计成功率、状态和错误', () async {
      hits = 0;
      final rounds = <TraceRound>[];
      for (var i = 0; i < 3; i++) {
        final tracer = RequestTracer(
          ProbeRequest('http://127.0.0.1:${server.port}/go'),
        );
        final round = TraceRound(i, DateTime.now(), tracer.trace);
        await tracer.run();
        round.finish();
        rounds.add(round);
      }
      final refused = RequestTracer(
        ProbeRequest('http://127.0.0.1:1/'),
        timeout: const Duration(seconds: 2),
      );
      rounds.add(TraceRound(3, DateTime.now(), refused.trace));
      await refused.run();
      rounds.last.finish();

      final first = rounds.first;
      expect(first.done, isTrue);
      expect(first.requests, 2);
      expect(first.status, 200);
      expect(first.ok, isTrue);
      expect(first.address, '127.0.0.1');
      expect(first.phases.keys, containsAll(['DNS', '连接', '等待首字节']));
      expect(first.phases.containsKey('TLS'), isFalse);
      final sum = first.phases.values.reduce((a, b) => a + b);
      expect(sum, lessThanOrEqualTo(first.totalMs! + 1));

      expect(rounds[1].status, 503);
      expect(rounds[1].ok, isFalse);
      expect(rounds[1].statusText, '503');
      expect(rounds[3].statusText, '失败');
      expect(rounds[3].error, isNotNull);

      final summary = roundsSummary(rounds);
      expect(summary.first, startsWith('完成 4 轮，成功 2 轮（50.0%）'));
      expect(summary.join('\n'), contains('合计耗时 最低'));
      expect(summary.join('\n'), contains('各阶段平均 DNS'));
      expect(summary.join('\n'), contains('状态 200 × 2，503 × 1，失败 × 1'));
      expect(summary.join('\n'), contains('错误 '));
      expect(summary.join('\n'), contains('服务器地址始终为 127.0.0.1'));

      final tsv = roundsTsv(rounds).split('\n');
      expect(tsv, hasLength(5));
      expect(tsv.first.split('\t'), contains('等待首字节'));
      expect(tsv[2].split('\t')[2], '503');

      expect(roundsSummary([TraceRound(0, DateTime.now(), null)]), ['暂无完成的轮次']);
    });
  });

  group('取消与耗时', () {
    test('连接建立后立刻停止，不再发送请求', () async {
      var requests = 0;
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sub = server.listen((c) {
        c.listen((_) => requests++);
      });
      final tracer = RequestTracer(
        ProbeRequest('http://127.0.0.1:${server.port}/'),
        timeout: const Duration(seconds: 5),
      );
      final run = tracer.run();
      tracer.cancel();
      final trace = await run.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(requests, 0);
      expect(
        trace.hops.every((h) => h.error == null || h.error == '已停止'),
        isTrue,
      );
      await sub.cancel();
      await server.close();
    });

    test('非 ASCII 请求头在「请求与响应」中不乱码', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        await r.drain<void>();
        await r.response.close();
      });
      final trace = await RequestTracer(
        ProbeRequest('http://127.0.0.1:${server.port}/', headers: 'X-Name: 值'),
      ).run();
      final har = jsonDecode(traceToHar(trace)) as Map;
      final names = [
        for (final h in har['log']['entries'][0]['request']['headers'] as List)
          '${h['name']}: ${h['value']}',
      ];
      expect(names, contains('X-Name: 值'));
      await server.close(force: true);
    });
  });

  testWidgets('矮窗口打开瀑布图不会纵向溢出', (tester) async {
    tester.view.physicalSize = const Size(980, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late HttpServer server;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        request.response.write('ok');
        await request.response.close();
      });
    });
    addTearDown(() => server.close(force: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: const Scaffold(body: RequestTraceTool()),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'http://127.0.0.1:${server.port}/',
    );
    await tester.tap(find.text('节点追踪'));
    await tester.pump();
    await tester.tap(find.text('多 IP 对比'));
    await tester.pump();
    final start = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '开始追踪'),
    );
    await tester.runAsync(() async {
      await Future<void>.sync(
        start.onPressed!,
      ).timeout(const Duration(seconds: 12));
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('瀑布图'), findsOneWidget);
    await tester.ensureVisible(find.text('瀑布图'));
    await tester.tap(find.text('瀑布图'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('时间轴', skipOffstage: false), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('单 IP 详情联动瀑布图、事件和节点路径，按跳转隔离，返回主链路恢复全部', (tester) async {
    tester.view.physicalSize = const Size(980, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const v4 = '192.0.2.1', v6 = '2001:db8:1234:5678:abcd:abcd:abcd:1234';
    final request = ProbeRequest('http://example.test/');
    final trace = RequestTrace(request);
    ChainHop result(int index, String ip, double start, double ms) =>
        ChainHop(index, request, start, pinned: ip)
          ..remoteAddress = ip
          ..status = 200
          ..statusLine = 'HTTP/1.1 200 OK'
          ..dnsMs = 0
          ..connectMs = 4
          ..sentMs = 5
          ..firstByteMs = 10
          ..totalMs = ms;
    for (final index in [0, 1]) {
      trace.hops.add(
        ChainHop(index, request, index * 100.0)
          ..remoteAddress = v4
          ..status = 200
          ..totalMs = 100,
      );
      trace.compareTargets[index] = [v4, v6];
      trace.variants[index] = [
        result(index, v4, 300, 30),
        result(index, v6, 400, 60),
      ];
    }
    for (final h in trace.allHops) {
      trace.events.add(
        TraceEvent(
          h.index,
          h.startMs + 5,
          TraceLayer.http,
          '←',
          '响应 ${h.label}',
          label: h.label,
          bytes: 21,
        ),
      );
    }
    for (final address in [v4, v6]) {
      trace.routes[address] = ServerRoute(address, 80)
        ..running = false
        ..hops.add(RouteNode(1, address, 10, null));
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: Scaffold(body: RequestTraceTool(initialTrace: trace)),
      ),
    );
    Future<void> tab(String name) async {
      final target = find.widgetWithText(Tab, name);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tab('IP 对比');
    final detail = find.widgetWithText(TextButton, '详情').last;
    await tester.ensureVisible(detail);
    await tester.tap(detail);
    await tester.pumpAndSettle();
    expect(find.textContaining('#2 @$v6 · 单 IP 直连'), findsOneWidget);
    await tab('瀑布图');
    expect(find.text('时间轴 0 – 60.0 ms'), findsOneWidget);
    await tab('事件');
    expect(find.text('响应 #2 @$v6'), findsOneWidget);
    expect(find.text('响应 #1 @$v6'), findsNothing);
    expect(find.text('响应 #2 @$v4'), findsNothing);
    expect(find.text('5.0 ms'), findsOneWidget);
    expect(find.textContaining('接收 21 B'), findsOneWidget);
    await tester.tap(find.text('响应 #2 @$v6'));
    await tester.pumpAndSettle();
    final other = find.text(v4).first;
    await tester.ensureVisible(other);
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(find.text('响应 #1 @$v4'), findsOneWidget);
    expect(find.textContaining('响应 #2 @$v6'), findsNothing);
    await tab('节点路径');
    expect(find.text('→ $v4'), findsOneWidget);
    expect(find.text('→ $v6'), findsNothing);
    await tester.tap(find.text('返回主链路'));
    await tester.pumpAndSettle();
    expect(find.text('→ $v6'), findsOneWidget);
    await tab('事件');
    expect(find.textContaining('接收 126 B'), findsOneWidget);
    tester.view.physicalSize = const Size(820, 540);
    await tester.pumpAndSettle();
    await tab('IP 对比');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test('十六进制转储', () {
    final dump = hexDump(
      Uint8List.fromList([...ascii.encode('GET / HTTP/1.1'), 13, 10, 0]),
    );
    expect(
      dump.split('\n').first,
      startsWith('000000  47 45 54 20 2f 20 48 54  54 50 2f 31 2e 31 0d 0a'),
    );
    expect(dump, contains('GET / HTTP/1.1..'));
    expect(dump.split('\n')[1], startsWith('000010  00'));
  });
}
