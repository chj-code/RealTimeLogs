import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'replay_runner.dart';
import 'replay_settings.dart';
import 'replay_signer.dart';
import 'replay_vars.dart';

/// 日志页「重写请求」的本机接口，挂在分析器服务的 `/api/replay/*` 下。
///
/// - `GET  /api/replay/config`：环境列表（不含密钥）
/// - `POST /api/replay/sign`：按当前时间重新签名，返回新请求头（复制 cURL 用）
/// - `POST /api/replay/run`：发送；响应为 NDJSON 流（start / result / done）
/// - `POST /api/replay/stop`：停止运行中的任务
class ReplayApi {
  ReplayApi({ReplaySettingsStore? store, ReplayRunner Function()? runner})
    : store = store ?? ReplaySettingsStore(),
      _newRunner = runner ?? ReplayRunner.new;

  final ReplaySettingsStore store;
  final ReplayRunner Function() _newRunner;
  final Map<String, ReplayJob> _jobs = {};
  int _nextJob = 0;

  /// 详情（请求头、响应体）只回传前若干条和失败的条目，避免批量时页面内存过大。
  static const detailHead = 20;
  static const detailFailures = 200;

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/api/replay/config') {
      if (request.method != 'GET') return _error(request, 405, '只支持 GET');
      final settings = await store.load();
      return _json(request, 200, {
        'envs': [for (final e in settings.envs) e.toPublicJson()],
        'limits': {
          'maxCount': ReplayPlan.maxCount,
          'maxConcurrency': ReplayPlan.maxConcurrency,
          'minIntervalMs': ReplayPlan.minIntervalMs,
          'maxDurationMs': ReplayPlan.maxDurationMs,
        },
      });
    }
    if (request.method != 'POST') return _error(request, 405, '只支持 POST');
    final Map<dynamic, dynamic> body;
    try {
      final decoded = jsonDecode(await utf8.decodeStream(request));
      if (decoded is! Map) throw const FormatException();
      body = decoded;
    } catch (_) {
      return _error(request, 400, '请求体必须是 JSON 对象');
    }
    switch (path) {
      case '/api/replay/sign':
        return _sign(request, body);
      case '/api/replay/run':
        return _run(request, body);
      case '/api/replay/stop':
        final job = _jobs[body['job']?.toString()];
        job?.stop('已手动停止', true);
        return _json(request, 200, {'stopped': job != null});
      default:
        return _error(request, 404, 'not found');
    }
  }

  /// 环境匹配；签名模式下要求已配置密钥。
  static ({ReplayEnv? env, String? error}) _resolveWith(
    ReplaySettings settings,
    String url,
    bool needSecret,
  ) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return (env: null, error: 'URL 无效：$url');
    }
    final env = settings.matchHost(uri.host);
    if (!needSecret) return (env: env, error: null);
    if (env == null) {
      return (
        env: null,
        error: '域名 ${uri.host} 没有匹配到环境，请在「设置 → 接口重放签名」里给环境添加该域名',
      );
    }
    if (!env.hasSecret) {
      return (env: env, error: '环境 ${env.name} 还没填签名密钥，请在「设置 → 接口重放签名」里填写');
    }
    return (env: env, error: null);
  }

  Future<void> _sign(HttpRequest request, Map<dynamic, dynamic> body) async {
    final vars = [
      for (final v in (body['vars'] as List? ?? const []))
        if (v is Map) ReplayVar.fromJson(v),
    ];
    final render = ReplayTemplate(vars: vars).at(1);
    final url = render.url(body['url']?.toString() ?? '');
    final settings = await store.load();
    final r = _resolveWith(settings, url, true);
    if (r.error != null) return _error(request, 400, r.error!);
    final headers = <MapEntry<String, String>>[
      for (final h in (body['headers'] as List? ?? const []))
        if (h is Map && h['name'] != null)
          MapEntry(h['name'].toString(), render(h['value']?.toString() ?? '')),
    ];
    final signed = applyAppSign(headers, r.env!.secret, now: render.now);
    return _json(request, 200, {
      'env': r.env!.name,
      'url': url,
      'missing': missingSignHeaders(headers),
      'headers': [
        for (final h in signed) {'name': h.key, 'value': h.value},
      ],
    });
  }

  Future<void> _run(HttpRequest request, Map<dynamic, dynamic> body) async {
    final raw = body['request'];
    if (raw is! Map) return _error(request, 400, '缺少 request');
    final spec = ReplayRequestSpec.fromJson(raw);
    final plan = ReplayPlan.fromJson(body['plan'] as Map?);
    if (spec.url.isEmpty) return _error(request, 400, '缺少 URL');

    final settings = await store.load();
    final needSecret = spec.signMode == ReplaySignMode.app;
    final probe = ReplayTemplate(vars: spec.vars);
    final samples = ReplayTemplate.hasPlaceholder(spec.url) ? plan.count : 1;
    ReplayEnv? firstEnv;
    ReplayEnv? prodEnv;
    for (var i = 1; i <= samples; i++) {
      final r = _resolveWith(settings, probe.at(i).url(spec.url), needSecret);
      if (r.error != null) return _error(request, 400, r.error!);
      firstEnv ??= r.env;
      if (r.env != null && r.env!.production) prodEnv ??= r.env;
    }
    final confirmed = body['confirmed'] == true;
    final risky = spec.method != 'GET' || plan.count > 1;
    if (prodEnv != null && risky && !confirmed) {
      return _json(request, 409, {
        'needConfirm': true,
        'env': prodEnv.name,
        'error': '目标是生产环境 ${prodEnv.name}，需要确认后再发送',
      });
    }

    final job = ReplayJob('j${++_nextJob}');
    _jobs[job.id] = job;
    final runner = _newRunner();
    final resp = request.response
      ..statusCode = 200
      ..bufferOutput = false
      ..headers.contentType = ContentType(
        'application',
        'x-ndjson',
        charset: 'utf-8',
      )
      ..headers.set('Cache-Control', 'no-store');
    var alive = true;
    Future<void> emit(Map<String, dynamic> line) async {
      if (!alive) return;
      try {
        resp.write('${jsonEncode(line)}\n');
        await resp.flush();
      } catch (_) {
        alive = false;
        job.stop('页面已断开', true);
      }
    }

    String? secretForUrl(String url) {
      final r = _resolveWith(settings, url, needSecret);
      if (r.error != null) throw StateError(r.error!);
      if (r.env != null && r.env!.production && risky && !confirmed) {
        throw StateError('请求命中生产环境 ${r.env!.name}，未确认已拦截');
      }
      return r.env?.secret;
    }

    final sw = Stopwatch()..start();
    var sent = 0, ok = 0, failures = 0;
    try {
      await emit({
        'type': 'start',
        'job': job.id,
        'env': firstEnv?.name,
        'signMode': spec.signMode.name,
        'plan': {
          'count': plan.count,
          'intervalMs': plan.intervalMs,
          'concurrency': plan.concurrency,
          'durationMs': plan.durationMs,
          'stopOnFail': plan.stopOnFail,
        },
      });
      await for (final res in runner.run(
        spec,
        plan,
        job,
        secretForUrl: secretForUrl,
      )) {
        sent++;
        if (res.ok) {
          ok++;
        } else {
          failures++;
        }
        final detail =
            plan.count == 1 ||
            res.index <= detailHead ||
            (!res.ok && failures <= detailFailures);
        await emit({'type': 'result', ...res.toJson(detail: detail)});
      }
      await emit({
        'type': 'done',
        'sent': sent,
        'ok': ok,
        'failed': failures,
        'elapsedMs': sw.elapsedMilliseconds,
        'stopReason': job.stopReason,
      });
    } finally {
      _jobs.remove(job.id);
      runner.close();
      try {
        await resp.close();
      } catch (_) {}
    }
  }

  Future<void> _json(HttpRequest request, int status, Object body) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..headers.set('Cache-Control', 'no-store')
      ..write(jsonEncode(body));
    await request.response.close();
  }

  Future<void> _error(HttpRequest request, int status, String message) =>
      _json(request, status, {'error': message});
}
