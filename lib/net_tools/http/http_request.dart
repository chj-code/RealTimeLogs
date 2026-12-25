import 'dart:convert';

typedef CurlParser = Future<Map> Function(String text);
typedef HeaderPair = ({String name, String value});

/// 直接构造 HTTP/1.1 请求，不运行命令，不从导入内容读取本机文件。
class ProbeRequest {
  static const methods = [
    'GET',
    'HEAD',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  ];
  static const managed = {
    'host',
    'content-length',
    'connection',
    'keep-alive',
    'transfer-encoding',
    'te',
    'upgrade',
    'expect',
    'trailer',
    'proxy-authorization',
    'proxy-connection',
    'accept-encoding',
  };
  static final _token = RegExp(r"^[!#$%&'*+.^_|~0-9A-Za-z\x60-]+$");
  static final _control = RegExp(r'[\x00-\x08\x0a-\x1f\x7f]');
  final Uri uri;
  final String method;
  final List<HeaderPair> headers;
  final String body;
  final bool follow;
  bool get readOnly => method == 'GET' || method == 'HEAD';
  String get headerText =>
      headers.map((h) => '${h.name}: ${h.value}').join('\n');
  List<int> get bytes => utf8.encode(body);
  ProbeRequest._(this.uri, this.method, this.headers, this.body, this.follow);

  factory ProbeRequest(
    String url, {
    String method = 'GET',
    String headers = '',
    String body = '',
    bool follow = false,
  }) {
    final raw = url.trim();
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    if (raw.isEmpty ||
        raw.startsWith('/') ||
        RegExp(r'[\x00-\x20\\\x7f]').hasMatch(raw) ||
        uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.host.contains('%') ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw const FormatException('请填写完整的 HTTP 或 HTTPS 地址，空格请编码，账号密码请勿放入网址');
    }
    if (!methods.contains(method)) throw const FormatException('不支持该请求方法');
    final readOnly = method == 'GET' || method == 'HEAD';
    if (readOnly && body.isNotEmpty) {
      throw const FormatException('GET 和 HEAD 请把参数放入网址，或切换请求方法');
    }
    if (utf8.encode(body).length > 4 * 1024 * 1024) {
      throw const FormatException('请求体不能超过 4 MiB');
    }
    if (utf8.encode(headers).length > 64 * 1024) {
      throw const FormatException('请求头不能超过 64 KiB');
    }
    final pairs = <HeaderPair>[];
    for (final line in const LineSplitter().convert(headers)) {
      if (line.trim().isEmpty) continue;
      final colon = line.indexOf(':');
      if (colon <= 0 ||
          !_token.hasMatch(line.substring(0, colon)) ||
          _control.hasMatch(line)) {
        throw const FormatException('请求头格式错误，每行填写一个「名称: 值」');
      }
      final name = line.substring(0, colon);
      if (managed.contains(name.toLowerCase())) {
        throw FormatException('$name 由工具管理，请删除此行');
      }
      pairs.add((name: name, value: line.substring(colon + 1).trim()));
    }
    return ProbeRequest._(
      uri.removeFragment(),
      method,
      List.unmodifiable(pairs),
      body,
      follow && readOnly,
    );
  }

  String wireHeaders(int length) {
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final path = uri.path.isEmpty ? '/' : uri.path;
    bool has(String key) => headers.any((h) => h.name.toLowerCase() == key);
    return [
      '$method $path${uri.hasQuery ? "?${uri.query}" : ""} HTTP/1.1',
      'Host: $host${uri.hasPort ? ":${uri.port}" : ""}',
      if (!has('user-agent')) 'User-Agent: FlutterAppConsole-NetTools',
      if (!has('accept')) 'Accept: */*',
      for (final h in headers) '${h.name}: ${h.value}',
      if (length > 0 || ['POST', 'PUT', 'PATCH'].contains(method))
        'Content-Length: $length',
      'Connection: close',
      '',
      '',
    ].join('\r\n');
  }

  ProbeRequest redirect(Uri next) => ProbeRequest(
    next.toString(),
    method: method,
    headers: headerText,
    follow: follow,
  );
}

/// 输入可能来自日志、cURL 解析结果或用户粘贴的 JSON。先显示草稿，再校验和应用。
class RequestDraft {
  RequestDraft(this.url, this.method, this.headers, this.body, this.notes);
  final String url, method, headers, body;
  final List<String> notes;
  factory RequestDraft.fromMap(Map data) {
    var url = (data['url'] ?? '').toString().trim();
    if (url.isEmpty) throw const FormatException('缺少 url');
    final notes = [
      if (data['notes'] is List)
        for (final note in data['notes']) note.toString(),
    ];
    final query = data['query'];
    if (query != null) {
      if (query is! Map) throw const FormatException('query 应为键值对象');
      final params = <String>[];
      query.forEach((k, v) {
        for (final val in v is List ? v : [v]) {
          params.add(
            '${Uri.encodeQueryComponent(k.toString())}=${Uri.encodeQueryComponent(val?.toString() ?? "")}',
          );
        }
      });
      url = url.split('#').first;
      if (params.isNotEmpty) {
        url += '${url.contains("?") ? "&" : "?"}${params.join("&")}';
      }
    }
    final lines = <String>[];
    final skipped = <String>{};
    void add(Object? key, Object? value) {
      final name = key.toString();
      if (ProbeRequest.managed.contains(name.toLowerCase())) {
        skipped.add(name);
        return;
      }
      if (!ProbeRequest._token.hasMatch(name) ||
          ProbeRequest._control.hasMatch(value.toString())) {
        throw const FormatException('请求头名称或值包含非法字符');
      }
      lines.add('$name: ${value ?? ""}');
    }

    final headers = data['headers'];
    if (headers is List) {
      for (final h in headers) {
        if (h is! Map || h['k'] is! String) {
          throw const FormatException('请求头格式错误');
        }
        if (h['on'] != false) add(h['k'], h['v']);
      }
    } else if (headers is Map) {
      headers.forEach(add);
    } else if (headers != null) {
      throw const FormatException('headers 应为键值对象');
    }
    if (skipped.isNotEmpty) notes.add('工具自动处理或移除 ${skipped.join(", ")}');
    final body = data['body'];
    if (body != null &&
        body is! String &&
        !lines.any((s) => s.toLowerCase().startsWith('content-type:'))) {
      add('Content-Type', 'application/json');
    }
    final method = (data['method'] ?? (body == null ? 'GET' : 'POST'))
        .toString()
        .toUpperCase();
    if (!ProbeRequest.methods.contains(method)) {
      throw FormatException('暂不支持 $method');
    }
    return RequestDraft(
      url,
      method,
      lines.join('\n'),
      body == null
          ? ''
          : body is String
          ? body
          : jsonEncode(body),
      notes,
    );
  }
}
