import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../app_process_registry.dart';
import '../translation/translation_python.dart';

/// Local stdio MCP client. Commands are exposed only through named MCP tools.
class PackagingMcpClient {
  Process? _process;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  int _sequence = 0;
  String _stderr = '';

  bool get connected => _process != null;

  /// 服务启动后一直沿用当时加载的脚本；切分支或脚本更新后指纹会变，需重启服务。
  static Future<String> toolsFingerprint(String root) async {
    final buf = StringBuffer();
    try {
      buf.writeln(await File('$root/.git/HEAD').readAsString());
    } catch (_) {}
    final dir = Directory('$root/tool');
    if (await dir.exists()) {
      final files = <File>[
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        ))
          if (entity is File &&
              entity.path.endsWith('.py') &&
              !entity.path.contains('__pycache__'))
            entity,
      ]..sort((a, b) => a.path.compareTo(b.path));
      for (final file in files) {
        try {
          final stat = await file.stat();
          buf.writeln(
            '${file.path}|${stat.size}|${stat.modified.microsecondsSinceEpoch}',
          );
        } catch (_) {}
      }
    }
    return buf.toString();
  }

  Future<void> connect(
    String root, {
    String python = 'python3',
    String? sdk,
  }) async {
    if (_process != null) throw StateError('已连接项目');
    final script = File('$root/tool/mcp/server.py');
    if (!await script.exists()) throw StateError('此项目缺少 tool/mcp/server.py');
    final command = await TranslationPython.command(python);
    final environment = Map<String, String>.from(Platform.environment);
    if (sdk != null && sdk.trim().isNotEmpty) {
      final directory = Directory(sdk.trim()).absolute;
      final binary = Platform.isWindows ? 'flutter.bat' : 'flutter';
      if (!await File('${directory.path}/bin/$binary').exists()) {
        throw StateError('指定的 Flutter SDK 无效，请选择包含 bin/$binary 的目录');
      }
      environment['IOT_FLUTTER_SDK'] = directory.path;
    } else {
      environment.remove('IOT_FLUTTER_SDK');
    }
    final bins = <String>[
      if (sdk != null && sdk.trim().isNotEmpty) '${sdk.trim()}/bin',
      '$root/.fvm/flutter_sdk/bin',
      if (Platform.isMacOS) ...[
        '/opt/homebrew/bin',
        '/usr/local/bin',
        '/usr/bin',
        '/bin',
      ],
    ];
    environment['PATH'] = [
      ...bins,
      environment['PATH'] ?? '',
    ].join(Platform.isWindows ? ';' : ':');
    final process = await Process.start(
      command.first,
      [...command.skip(1), '-u', '-X', 'utf8', script.path],
      workingDirectory: root,
      environment: environment,
    );
    AppProcessRegistry.instance.register(process, 'packaging-mcp');
    _process = process;
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          try {
            final reply = jsonDecode(line) as Map<String, dynamic>;
            final completion = _pending.remove(reply['id']);
            if (completion == null) return;
            if (reply['error'] != null) {
              completion.completeError(
                StateError('${reply['error']['message']}'),
              );
            } else {
              completion.complete(
                Map<String, dynamic>.from(reply['result'] as Map? ?? {}),
              );
            }
          } catch (error) {
            _fail(StateError('MCP 协议输出异常：$error'));
          }
        }, onError: _fail);
    process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
      text,
    ) {
      _stderr += text;
      if (_stderr.length > 6000) {
        _stderr = _stderr.substring(_stderr.length - 6000);
      }
    });
    unawaited(
      process.exitCode.then((code) {
        if (identical(_process, process)) _process = null;
        _fail(StateError('打包服务已退出（$code）$_stderr'));
      }),
    );
    await _request('initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': {},
      'clientInfo': {'name': 'FlutterAppConsole', 'version': '1.0'},
    });
    process.stdin.writeln(
      jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
    );
  }

  Future<Map<String, dynamic>> _request(
    String method,
    Map<String, dynamic> params,
  ) async {
    final process = _process;
    if (process == null) throw StateError('打包服务未连接，请重新连接项目');
    final id = ++_sequence;
    final completion = Completer<Map<String, dynamic>>();
    _pending[id] = completion;
    try {
      process.stdin.writeln(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'method': method,
          'params': params,
        }),
      );
      return await completion.future.timeout(const Duration(minutes: 3));
    } finally {
      _pending.remove(id);
    }
  }

  Future<Map<String, dynamic>> call(
    String name, [
    Map<String, dynamic> arguments = const {},
  ]) async {
    final response = await _request('tools/call', {
      'name': name,
      'arguments': arguments,
    });
    final data = response['structuredContent'];
    final content = response['content'] as List? ?? [];
    final text = content
        .whereType<Map>()
        .where((item) => item['type'] == 'text')
        .map((item) => item['text'])
        .join('\n');
    if (response['isError'] == true) throw StateError(text);
    return data is Map
        ? Map<String, dynamic>.from(data)
        : Map<String, dynamic>.from(jsonDecode(text) as Map);
  }

  void _fail(Object error) {
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completion in pending) {
      if (!completion.isCompleted) completion.completeError(error);
    }
  }

  Future<void> close() async {
    final process = _process;
    if (process == null) return;
    await process.stdin
        .close(); // Server cancels owned jobs and restores entry selectors.
    try {
      await process.exitCode.timeout(const Duration(seconds: 50));
    } on TimeoutException {
      process.kill();
    }
    AppProcessRegistry.instance.unregister(process.pid);
  }
}
