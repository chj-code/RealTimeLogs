import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'replay_signer.dart';
import 'replay_vars.dart';

/// 签名方式：app 按 App 算法刷新签名；raw 原样发送；none 去掉 X-Sign。
enum ReplaySignMode { app, raw, none }

class ReplayRequestSpec {
  const ReplayRequestSpec({
    required this.method,
    required this.url,
    this.headers = const [],
    this.body = '',
    this.signMode = ReplaySignMode.app,
    this.vars = const [],
    this.timeoutMs = 30000,
  });

  final String method;
  final String url;

  /// 只包含启用的请求头。
  final ReplayHeaders headers;
  final String body;
  final ReplaySignMode signMode;
  final List<ReplayVar> vars;
  final int timeoutMs;

  static ReplayRequestSpec fromJson(Map<dynamic, dynamic> json) {
    final headers = <MapEntry<String, String>>[];
    for (final h in (json['headers'] as List? ?? const [])) {
      if (h is! Map || h['enabled'] == false) continue;
      final name = h['name']?.toString().trim() ?? '';
      if (name.isEmpty) continue;
      headers.add(MapEntry(name, h['value']?.toString() ?? ''));
    }
    return ReplayRequestSpec(
      method: (json['method']?.toString() ?? 'GET').trim().toUpperCase(),
      url: json['url']?.toString().trim() ?? '',
      headers: headers,
      body: json['body']?.toString() ?? '',
      signMode: ReplaySignMode.values.firstWhere(
        (m) => m.name == json['signMode'],
        orElse: () => ReplaySignMode.app,
      ),
      vars: [
        for (final v in (json['vars'] as List? ?? const []))
          if (v is Map) ReplayVar.fromJson(v),
      ],
      timeoutMs: ((json['timeoutMs'] as num?)?.toInt() ?? 30000).clamp(
        1000,
        120000,
      ),
    );
  }
}

/// 批量计划。服务端再做一次上限约束，避免误操作压垮接口。
class ReplayPlan {
  const ReplayPlan({
    this.count = 1,
    this.intervalMs = 0,
    this.concurrency = 1,
    this.durationMs = 0,
    this.stopOnFail = false,
  });

  static const maxCount = 1000;
  static const maxConcurrency = 10;
  static const minIntervalMs = 50;
  static const maxDurationMs = 10 * 60 * 1000;

  final int count;
  final int intervalMs;
  final int concurrency;

  /// 0 表示不限（仍受 [maxDurationMs] 约束）。
  final int durationMs;
  final bool stopOnFail;

  static ReplayPlan fromJson(Map<dynamic, dynamic>? json) {
    int n(String k, int d) => (json?[k] as num?)?.toInt() ?? d;
    final count = n('count', 1).clamp(1, maxCount);
    final interval = n('intervalMs', 0);
    final duration = n('durationMs', 0);
    return ReplayPlan(
      count: count,
      intervalMs: count > 1 ? max(interval, minIntervalMs) : 0,
      concurrency: n('concurrency', 1).clamp(1, maxConcurrency),
      durationMs: duration <= 0 ? maxDurationMs : min(duration, maxDurationMs),
      stopOnFail: json?['stopOnFail'] == true,
    );
  }
}

class ReplayResult {
  ReplayResult({
    required this.index,
    required this.startedAt,
    required this.method,
    required this.url,
    required this.requestHeaders,
    required this.requestBody,
  });

  final int index;
  final DateTime startedAt;
  final String method;
  final String url;
  final ReplayHeaders requestHeaders;
  final String requestBody;
  int ms = 0;
  int? status;
  Object? bizCode;
  String? bizMessage;
  int bytes = 0;
  String? error;
  ReplayHeaders responseHeaders = const [];
  String? responseBody;
  bool responseTruncated = false;

  /// HTTP 2xx，且响应里的业务码（code / errno / biz_code）缺失或为 0 / 200。
  bool get ok {
    final s = status;
    if (error != null || s == null || s < 200 || s >= 300) return false;
    final code = bizCode;
    if (code == null) return true;
    final v = code is num ? code.toInt() : int.tryParse(code.toString());
    return v == 0 || v == 200;
  }

  Map<String, dynamic> toJson({bool detail = true}) => {
    'index': index,
    'startedAt': startedAt.millisecondsSinceEpoch,
    'ms': ms,
    'status': status,
    'bizCode': bizCode,
    'bizMessage': bizMessage,
    'bytes': bytes,
    'ok': ok,
    'error': error,
    if (detail) ...{
      'method': method,
      'url': url,
      'requestHeaders': [
        for (final h in requestHeaders) {'name': h.key, 'value': h.value},
      ],
      'requestBody': requestBody,
      'responseHeaders': [
        for (final h in responseHeaders) {'name': h.key, 'value': h.value},
      ],
      'responseBody': responseBody,
      'responseTruncated': responseTruncated,
    },
  };
}

/// 一次运行的句柄：可停止，结果按完成顺序推送。
class ReplayJob {
  ReplayJob(this.id);

  final String id;
  bool _stopped = false;
  bool _aborted = false;
  String? stopReason;
  final List<void Function()> _onAbort = [];

  bool get stopped => _stopped;
  bool get aborted => _aborted;

  void onAbort(void Function() cb) => _onAbort.add(cb);

  void stop([String reason = '已手动停止', bool abort = false]) {
    if (!_stopped) {
      _stopped = true;
      stopReason = reason;
    }
    if (abort && !_aborted) {
      _aborted = true;
      for (final cb in _onAbort) {
        cb();
      }
    }
  }
}

/// 桌面端直接发请求，不经手机；不跟随重定向，原样返回 3xx。
class ReplayRunner {
  ReplayRunner({HttpClient? client, Random? random, DateTime Function()? clock})
    : _client = client ?? (HttpClient()..autoUncompress = true),
      _random = random ?? Random.secure(),
      _clock = clock ?? DateTime.now;

  final HttpClient _client;
  final Random _random;
  final DateTime Function() _clock;

  static const _skipHeaders = {
    'host',
    'content-length',
    'connection',
    'transfer-encoding',
    'keep-alive',
  };

  /// 构造第 [index] 次请求（渲染变量、按需签名），不发送。
  ReplayResult prepare(
    ReplayRequestSpec spec,
    int index, {
    String? secret,
    String? Function(String url)? secretForUrl,
    ReplayTemplate? template,
  }) {
    final render = (template ?? ReplayTemplate(vars: spec.vars)).at(index);
    final url = render.url(spec.url);
    var headers = <MapEntry<String, String>>[
      for (final h in spec.headers) MapEntry(h.key, render(h.value)),
    ];
    final body = render(spec.body);
    // 动态 URL 在发送时可能变化，所有模式都要复核实际目标。
    final resolved = secretForUrl != null ? secretForUrl(url) : secret;
    switch (spec.signMode) {
      case ReplaySignMode.app:
        if (resolved == null || resolved.isEmpty) {
          throw StateError('App 签名缺少密钥');
        }
        headers = applyAppSign(
          headers,
          resolved,
          now: render.now,
          random: _random,
        );
      case ReplaySignMode.none:
        headers = removeHeader(headers, 'X-Sign');
      case ReplaySignMode.raw:
        break;
    }
    return ReplayResult(
      index: index,
      startedAt: render.now,
      method: spec.method,
      url: url,
      requestHeaders: headers,
      requestBody: body,
    );
  }

  Future<ReplayResult> send(
    ReplayResult r, {
    int timeoutMs = 30000,
    int keepBodyBytes = 256 * 1024,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final uri = Uri.parse(r.url);
      if (uri.scheme != 'http' && uri.scheme != 'https') {
        throw const FormatException('URL 必须以 http:// 或 https:// 开头');
      }
      final req = await _client
          .openUrl(r.method, uri)
          .timeout(Duration(milliseconds: timeoutMs));
      req.followRedirects = false;
      var hasType = false;
      for (final h in r.requestHeaders) {
        final key = h.key.toLowerCase();
        if (_skipHeaders.contains(key)) continue;
        if (key == 'content-type') hasType = true;
        req.headers.add(h.key, h.value, preserveHeaderCase: true);
      }
      final body = r.requestBody;
      if (body.isNotEmpty && r.method != 'GET' && r.method != 'HEAD') {
        if (!hasType) {
          final t = body.trimLeft();
          req.headers.contentType = t.startsWith('{') || t.startsWith('[')
              ? ContentType.json
              : ContentType.text;
        }
        final bytes = utf8.encode(body);
        req.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(Duration(milliseconds: timeoutMs));
      r.status = resp.statusCode;
      final headers = <MapEntry<String, String>>[];
      resp.headers.forEach((name, values) {
        for (final v in values) {
          headers.add(MapEntry(name, v));
        }
      });
      r.responseHeaders = headers;
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(
        Duration(milliseconds: timeoutMs),
      )) {
        r.bytes += chunk.length;
        if (chunks.length < keepBodyBytes) chunks.add(chunk);
      }
      final kept = chunks.takeBytes();
      final text = utf8.decode(
        kept.length > keepBodyBytes ? kept.sublist(0, keepBodyBytes) : kept,
        allowMalformed: true,
      );
      r.responseTruncated = r.bytes > keepBodyBytes;
      r.responseBody = text;
      _readBizCode(r, text);
    } on TimeoutException {
      r.error = '超时（${timeoutMs}ms）';
    } catch (error) {
      r.error = error.toString();
    } finally {
      r.ms = sw.elapsedMilliseconds;
    }
    return r;
  }

  static void _readBizCode(ReplayResult r, String text) {
    final t = text.trimLeft();
    if (!t.startsWith('{')) return;
    try {
      final data = jsonDecode(text);
      if (data is! Map) return;
      r.bizCode = data['biz_code'] ?? data['code'] ?? data['errno'];
      final msg = data['message'] ?? data['msg'];
      if (msg != null) r.bizMessage = msg.toString();
    } catch (_) {}
  }

  /// 按计划发送：第 i 次在 `开始 + (i-1)×间隔` 之后发出，同时进行的请求不超过并发数。
  Stream<ReplayResult> run(
    ReplayRequestSpec spec,
    ReplayPlan plan,
    ReplayJob job, {
    String? secret,
    String? Function(String url)? secretForUrl,
  }) {
    final out = StreamController<ReplayResult>();
    final template = ReplayTemplate(
      vars: spec.vars,
      random: _random,
      clock: _clock,
    );
    () async {
      final elapsed = Stopwatch()..start();
      final inflight = <Future<void>>{};
      final keep = plan.count == 1 ? 256 * 1024 : 16 * 1024;
      final limitMs = plan.durationMs > 0
          ? min(plan.durationMs, ReplayPlan.maxDurationMs)
          : ReplayPlan.maxDurationMs;
      job.onAbort(close);
      void expire() => job.stop('已达到时长上限', true);
      final deadline = Timer(Duration(milliseconds: limitMs), expire);
      try {
        for (var i = 1; i <= plan.count; i++) {
          if (job.stopped) break;
          if (i > 1 && plan.intervalMs > 0) {
            final due = min((i - 1) * plan.intervalMs, limitMs);
            while (!job.stopped) {
              final remaining = due - elapsed.elapsedMilliseconds;
              if (remaining <= 0) break;
              await Future<void>.delayed(
                Duration(milliseconds: min(remaining, 50)),
              );
            }
          }
          while (inflight.length >= plan.concurrency && !job.stopped) {
            await Future.any(inflight);
          }
          if (job.stopped) break;
          if (elapsed.elapsedMilliseconds >= limitMs) {
            expire();
            break;
          }
          final ReplayResult prepared;
          try {
            prepared = prepare(
              spec,
              i,
              secret: secret,
              secretForUrl: secretForUrl,
              template: template,
            );
          } catch (error) {
            job.stop(error.toString());
            break;
          }
          late final Future<void> task;
          task = send(prepared, timeoutMs: spec.timeoutMs, keepBodyBytes: keep)
              .then((r) {
                if (job.aborted && r.status == null) return;
                if (!out.isClosed) out.add(r);
                if (plan.stopOnFail && !r.ok) job.stop('第 ${r.index} 次失败，已停止');
              })
              .whenComplete(() => inflight.remove(task));
          inflight.add(task);
        }
        await Future.wait(inflight.toList());
      } finally {
        deadline.cancel();
        await out.close();
      }
    }();
    return out.stream;
  }

  void close() => _client.close(force: true);
}
