import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/replay/replay_api.dart';
import 'package:flutter_app_console/replay/replay_runner.dart';
import 'package:flutter_app_console/replay/replay_settings.dart';
import 'package:flutter_app_console/replay/replay_signer.dart';
import 'package:flutter_app_console/replay/replay_vars.dart';
import 'package:flutter_test/flutter_test.dart';

const _appHeaders = <MapEntry<String, String>>[
  MapEntry('User-Agent', 'BIQUHub/1.2.3'),
  MapEntry('x-app-version', '1.2.3'),
  MapEntry('X-App-Build', '45'),
  MapEntry('X-Platform', 'iOS'),
  MapEntry('X-OS-Version', '17.5'),
  MapEntry('X-Device-Model', 'iPhone15,2'),
  MapEntry('X-Device-ID', 'dev-001'),
  MapEntry('X-Language', 'zh-CN'),
  MapEntry('X-Timezone', 'Asia/Shanghai'),
  MapEntry('X-Request-ID', 'old'),
  MapEntry('X-Timestamp', '1'),
  MapEntry('X-Sign', 'old'),
  MapEntry('Authorization', 'Bearer t'),
];

void main() {
  group('签名', () {
    test('与 App 算法逐字节一致（Python hmac 独立计算的期望值）', () {
      final signed = applyAppSign(
        _appHeaders,
        'test-secret',
        now: DateTime.fromMillisecondsSinceEpoch(1766400000000),
        requestId: '11111111-2222-4333-8444-555555555555',
      );
      expect(
        appSignPayload(signed),
        'app_version=1.2.3&app_build=45&platform=iOS&os_version=17.5&'
        'device_model=iPhone15,2&device_id=dev-001&language=zh-CN&'
        'request_id=11111111-2222-4333-8444-555555555555&timestamp=1766400000',
      );
      expect(
        headerValue(signed, 'x-sign'),
        '56d4aa3f8fa71d070dbcfade825791f99e9870002f41e9e47d14a354ec0a4b4f',
      );
      expect(headerValue(signed, 'X-Timestamp'), '1766400000');
      expect(signed.length, _appHeaders.length, reason: '原位替换，不重复追加');
      expect(signed[1].key, 'x-app-version', reason: '保留原始大小写');
    });

    test('缺少设备头时可提示，uuid 为 v4 格式', () {
      expect(missingSignHeaders(const [MapEntry('X-Platform', 'iOS')]), [
        'X-App-Version',
        'X-App-Build',
        'X-OS-Version',
        'X-Device-Model',
        'X-Device-ID',
        'X-Language',
      ]);
      expect(
        uuidV4(Random(1)),
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
    });
  });

  group('动态变量', () {
    test('内置变量、自定义变量与未知占位符', () {
      final t = ReplayTemplate(
        vars: const [
          ReplayVar(name: 'sn', mode: 'list', value: 'A, B\nC'),
          ReplayVar(name: 'n', mode: 'increment', value: '100'),
          ReplayVar(name: 'fix', value: 'v'),
        ],
        random: Random(7),
        clock: () => DateTime.fromMillisecondsSinceEpoch(1766400000123),
      );
      final r1 = t.at(1), r4 = t.at(4);
      expect(
        r1('{{\$timestamp}}-{{ \$timestampMs }}'),
        '1766400000-1766400000123',
      );
      expect(r1(r'{{$iso}}'), '2025-12-22T10:40:00.123Z');
      expect(r1('{{sn}}{{n}}{{fix}}{{\$index}}'), 'A100v1');
      expect(r4('{{sn}}{{n}}'), 'A103');
      expect(t.at(3)('{{sn}}'), 'C');
      final ri = int.parse(r1(r'{{$randomInt 5 7}}'));
      expect(ri, inInclusiveRange(5, 7));
      expect(r1(r'{{$randomStr 12}}'), matches(RegExp(r'^[A-Za-z0-9]{12}$')));
      expect(r1(r'{{$uuid}}') == r1(r'{{$uuid}}'), isFalse);
      expect(r1('{{nope}} {x}'), '{{nope}} {x}');
      expect(t.unknown, {'nope'});
    });

    test('URL 渲染：Query 组件编码、含空格内置变量与基础地址变量', () {
      final t = ReplayTemplate(
        vars: const [
          ReplayVar(name: 'base', value: 'http://127.0.0.1:8080'),
          ReplayVar(name: 'path', value: '客厅 a'),
          ReplayVar(name: 'kw', value: 'a&b=1 2'),
        ],
        random: Random(3),
      );
      final u = t
          .at(1)
          .url('{{base}}/v1/{{path}}?r={{\$randomInt 5 5}}&kw={{kw}}');
      expect(
        u,
        'http://127.0.0.1:8080/v1/%E5%AE%A2%E5%8E%85%20a?r=5&kw=a%26b%3D1%202',
      );
      expect(Uri.parse(u).pathSegments, ['v1', '客厅 a']);
      expect(Uri.parse(u).queryParameters, {'r': '5', 'kw': 'a&b=1 2'});
    });
  });

  test('批量计划上限', () {
    final p = ReplayPlan.fromJson({
      'count': 99999,
      'intervalMs': 1,
      'concurrency': 99,
      'durationMs': 99999999,
    });
    expect(p.count, ReplayPlan.maxCount);
    expect(p.intervalMs, ReplayPlan.minIntervalMs);
    expect(p.concurrency, ReplayPlan.maxConcurrency);
    expect(p.durationMs, ReplayPlan.maxDurationMs);
    expect(ReplayPlan.fromJson({'count': 1}).intervalMs, 0);
  });

  group('发送', () {
    late HttpServer target;
    final seen = <HttpRequest>[];
    final bodies = <String>[];
    var active = 0, peak = 0;
    var delayMs = 0;

    setUp(() async {
      seen.clear();
      bodies.clear();
      active = peak = 0;
      delayMs = 0;
      target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      target.listen((req) async {
        active++;
        peak = max(peak, active);
        seen.add(req);
        bodies.add(await utf8.decodeStream(req));
        if (delayMs > 0) {
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }
        final fail = req.uri.path == '/fail';
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'code': fail ? 500 : 200, 'message': 'm'}));
        await req.response.close();
        active--;
      });
    });

    tearDown(() => target.close(force: true));

    String url(String path) => 'http://127.0.0.1:${target.port}$path';

    test('单次：变量渲染、App 签名、JSON 默认类型、业务码', () async {
      final runner = ReplayRunner();
      final spec = ReplayRequestSpec(
        method: 'POST',
        url: url('/a?i={{\$index}}'),
        headers: _appHeaders,
        body: '{"n":"{{\$index}}"}',
      );
      final results = await runner
          .run(spec, const ReplayPlan(), ReplayJob('t'), secret: 's')
          .toList();
      runner.close();
      expect(results.single.ok, isTrue);
      expect(results.single.bizCode, 200);
      final req = seen.single;
      expect(req.uri.query, 'i=1');
      expect(bodies.single, '{"n":"1"}');
      expect(req.headers.contentType?.mimeType, 'application/json');
      final sent = results.single.requestHeaders;
      expect(
        req.headers.value('X-Sign'),
        hmacSha256Hex('s', appSignPayload(sent)),
      );
      expect(req.headers.value('X-Request-ID'), isNot('old'));
    });

    test('批量：次数、并发上限、失败即停', () async {
      delayMs = 60;
      final runner = ReplayRunner();
      final results = await runner
          .run(
            ReplayRequestSpec(
              method: 'GET',
              url: url('/ok'),
              signMode: ReplaySignMode.raw,
            ),
            const ReplayPlan(count: 8, intervalMs: 0, concurrency: 3),
            ReplayJob('t'),
          )
          .toList();
      expect(results.length, 8);
      expect(peak, lessThanOrEqualTo(3));
      expect(peak, greaterThan(1));

      seen.clear();
      final job = ReplayJob('t2');
      final failed = await runner
          .run(
            ReplayRequestSpec(
              method: 'GET',
              url: url('/fail'),
              signMode: ReplaySignMode.none,
            ),
            const ReplayPlan(count: 5, intervalMs: 50, stopOnFail: true),
            job,
          )
          .toList();
      runner.close();
      expect(failed.length, 1);
      expect(failed.single.ok, isFalse);
      expect(job.stopReason, contains('失败'));
    });

    test('所有签名模式都在发送前检查实际目标', () {
      final runner = ReplayRunner();
      addTearDown(runner.close);
      for (final mode in ReplaySignMode.values) {
        expect(
          () => runner.prepare(
            ReplayRequestSpec(
              method: 'POST',
              url: url('/target'),
              signMode: mode,
            ),
            1,
            secretForUrl: (_) => throw StateError('未确认'),
          ),
          throwsStateError,
        );
      }
    });

    test('时长上限打断间隔等待和挂起的请求', () async {
      for (final hang in [false, true]) {
        final runner = ReplayRunner();
        addTearDown(runner.close);
        final job = ReplayJob('limit');
        final stalled = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        stalled.listen((_) {});
        addTearDown(() => stalled.close(force: true));
        final results = await runner
            .run(
              ReplayRequestSpec(
                method: 'GET',
                url: hang ? 'http://127.0.0.1:${stalled.port}/' : url('/ok'),
                signMode: ReplaySignMode.raw,
              ),
              ReplayPlan(
                count: hang ? 1 : 2,
                intervalMs: 3000,
                durationMs: 250,
              ),
              job,
            )
            .toList()
            .timeout(const Duration(seconds: 2));
        expect(job.stopReason, '已达到时长上限');
        expect(results.length, hang ? 0 : 1);
      }
    });

    test('间隔与手动停止', () async {
      final runner = ReplayRunner();
      final job = ReplayJob('t');
      final sw = Stopwatch()..start();
      final got = <ReplayResult>[];
      await for (final r in runner.run(
        ReplayRequestSpec(
          method: 'GET',
          url: url('/ok'),
          signMode: ReplaySignMode.raw,
        ),
        const ReplayPlan(count: 50, intervalMs: 100),
        job,
      )) {
        got.add(r);
        if (got.length == 3) job.stop();
      }
      runner.close();
      expect(got.length, inInclusiveRange(3, 4));
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(200));
    });

    test('签名模式缺少密钥时不发送', () async {
      final runner = ReplayRunner();
      final job = ReplayJob('t');
      final r = await runner
          .run(
            ReplayRequestSpec(method: 'GET', url: url('/ok')),
            const ReplayPlan(),
            job,
          )
          .toList();
      runner.close();
      expect(r, isEmpty);
      expect(seen, isEmpty);
      expect(job.stopReason, contains('密钥'));
    });
  });

  group('本机接口', () {
    late Directory dir;
    late RelayServer server;
    late HttpServer target;
    late ReplaySettingsStore store;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('replay_api');
      store = ReplaySettingsStore(file: File('${dir.path}/s.json'));
      await store.save(
        const ReplaySettings([
          ReplayEnv(
            name: 'local',
            hosts: ['127.0.0.1'],
            secret: 'sec',
            production: true,
          ),
          ReplayEnv(name: 'nosecret', hosts: ['*.example.test']),
        ]),
      );
      target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      target.listen((req) async {
        req.response.write('{"code":200}');
        await req.response.close();
      });
      server = RelayServer(
        loadViewer: () async => '<html></html>',
        replayApi: ReplayApi(store: store),
      );
      await server.startViewer();
    });

    tearDown(() async {
      await server.dispose();
      await target.close(force: true);
      await dir.delete(recursive: true);
    });

    Future<(int, String)> call(
      String method,
      String path, {
      Object? body,
      String? origin,
    }) async {
      final client = HttpClient();
      final req = await client.open(
        method,
        '127.0.0.1',
        server.viewerPort!,
        path,
      );
      if (origin != null) req.headers.set('origin', origin);
      if (body != null) req.write(jsonEncode(body));
      final resp = await req.close();
      final text = await utf8.decodeStream(resp);
      client.close();
      return (resp.statusCode, text);
    }

    test('配置不暴露密钥，跨站来源被拒绝', () async {
      final (code, text) = await call('GET', '/api/replay/config');
      expect(code, 200);
      expect(text, isNot(contains('sec"')));
      expect(jsonDecode(text)['envs'][0]['hasSecret'], isTrue);
      final (denied, _) = await call(
        'GET',
        '/api/replay/config',
        origin: 'https://evil.example',
      );
      expect(denied, 403);
    });

    test('刷新签名：匹配环境；未配置密钥时给出提示', () async {
      final (code, text) = await call(
        'POST',
        '/api/replay/sign',
        body: {
          'url': 'http://127.0.0.1:1/x',
          'headers': [
            {'name': 'X-Platform', 'value': 'iOS'},
          ],
        },
      );
      expect(code, 200);
      final data = jsonDecode(text);
      expect(data['env'], 'local');
      final headers = {for (final h in data['headers']) h['name']: h['value']};
      expect(headers['X-Sign'], hasLength(64));
      final (bad, msg) = await call(
        'POST',
        '/api/replay/sign',
        body: {'url': 'https://api.example.test/x', 'headers': []},
      );
      expect(bad, 400);
      expect(msg, contains('签名密钥'));
    });

    test('运行中可通过 /stop 停止，流以 done 结束', () async {
      final client = HttpClient();
      final req = await client.post(
        '127.0.0.1',
        server.viewerPort!,
        '/api/replay/run',
      );
      req.write(
        jsonEncode({
          'request': {
            'method': 'GET',
            'url': 'http://127.0.0.1:${target.port}/x',
            'signMode': 'raw',
          },
          'plan': {'count': 200, 'intervalMs': 50},
          'confirmed': true,
        }),
      );
      final resp = await req.close();
      final lines = <Map<dynamic, dynamic>>[];
      var stopped = false;
      await for (final line
          in resp
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 5))) {
        lines.add(jsonDecode(line) as Map);
        if (!stopped && lines.length == 3) {
          stopped = true;
          final (code, _) = await call(
            'POST',
            '/api/replay/stop',
            body: {'job': lines.first['job']},
          );
          expect(code, 200);
        }
      }
      client.close();
      expect(
        lines.last['type'],
        'done',
        reason: '${lines.length} ${lines.last}',
      );
      expect(lines.last['stopReason'], '已手动停止');
      expect(lines.last['sent'], lessThan(20));
    });

    test('第 33 个目标为生产环境时所有模式都在批量开始前确认', () async {
      await store.save(
        const ReplaySettings([
          ReplayEnv(name: 'dev', hosts: ['localhost'], secret: 's'),
          ReplayEnv(
            name: 'prod',
            hosts: ['127.0.0.1'],
            secret: 's',
            production: true,
          ),
        ]),
      );
      final hosts = [...List.filled(32, 'localhost'), '127.0.0.1'].join(',');
      for (final mode in ReplaySignMode.values) {
        final (status, _) = await call(
          'POST',
          '/api/replay/run',
          body: {
            'request': {
              'method': 'GET',
              'url': 'http://{{h}}:${target.port}/',
              'signMode': mode.name,
              'vars': [
                {'name': 'h', 'mode': 'list', 'value': hosts},
              ],
            },
            'plan': {'count': 33},
          },
        );
        expect(status, 409);
      }
    });

    test('生产环境非 GET 需要确认；确认后以 NDJSON 返回结果', () async {
      final payload = {
        'request': {
          'method': 'POST',
          'url': 'http://127.0.0.1:${target.port}/x',
          'headers': [
            {'name': 'X-Platform', 'value': 'iOS', 'enabled': true},
          ],
          'body': '{}',
        },
        'plan': {'count': 2, 'intervalMs': 50},
      };
      final (need, _) = await call('POST', '/api/replay/run', body: payload);
      expect(need, 409);
      final (code, text) = await call(
        'POST',
        '/api/replay/run',
        body: {...payload, 'confirmed': true},
      );
      expect(code, 200);
      final lines = [
        for (final l in const LineSplitter().convert(text)) jsonDecode(l),
      ];
      expect(lines.first['type'], 'start');
      expect(lines.first['env'], 'local');
      expect(lines.where((l) => l['type'] == 'result').length, 2);
      expect(lines.last['type'], 'done');
      expect(lines.last['ok'], 2);
    });

    test('列表变量在中途命中生产环境时提前要求确认；挂起请求点停止立即中断', () async {
      await store.save(
        const ReplaySettings([
          ReplayEnv(name: 'dev', hosts: ['localhost'], secret: 's1'),
          ReplayEnv(
            name: 'prod',
            hosts: ['127.0.0.1', '[::1]'],
            secret: 's2',
            production: true,
          ),
        ]),
      );
      expect((await store.load()).matchHost('::1')?.name, 'prod');
      final (need, _) = await call(
        'POST',
        '/api/replay/run',
        body: {
          'request': {
            'method': 'GET',
            'url': 'http://{{h}}:${target.port}/x?r={{\$randomInt 1 10}}',
            'vars': [
              {'name': 'h', 'mode': 'list', 'value': 'localhost, 127.0.0.1'},
            ],
          },
          'plan': {'count': 2, 'intervalMs': 50},
        },
      );
      expect(need, 409);

      final hang = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      hang.listen((_) {}); // 故意不响应，模拟接口卡住
      try {
        final sw = Stopwatch()..start();
        final client = HttpClient();
        final req = await client.post(
          '127.0.0.1',
          server.viewerPort!,
          '/api/replay/run',
        );
        req.write(
          jsonEncode({
            'request': {
              'method': 'GET',
              'url': 'http://localhost:${hang.port}/slow',
              'signMode': 'raw',
              'timeoutMs': 30000,
            },
          }),
        );
        final resp = await req.close();
        final lines = <Map<dynamic, dynamic>>[];
        await for (final line
            in resp.transform(utf8.decoder).transform(const LineSplitter())) {
          final m = jsonDecode(line) as Map;
          lines.add(m);
          if (m['type'] == 'start') {
            await Future<void>.delayed(const Duration(milliseconds: 60));
            await call('POST', '/api/replay/stop', body: {'job': m['job']});
          }
        }
        client.close();
        expect(sw.elapsedMilliseconds, lessThan(2000));
        expect(lines.last['type'], 'done');
        expect(lines.last['stopReason'], '已手动停止');
        expect(lines.last['sent'], 0);
      } finally {
        await hang.close(force: true);
      }
    });
  });
}
