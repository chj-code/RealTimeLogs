import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../app_support_paths.dart';

/// GUI apps do not inherit the user's shell PATH. Resolve a compatible default,
/// while keeping an explicitly configured interpreter authoritative.
class TranslationPython {
  // Pipes on Windows may otherwise use the system code page (e.g. GBK).
  static const environment = {'PYTHONUTF8': '1', 'PYTHONIOENCODING': 'utf-8'};
  static Future<List<String>> command(
    String configured, {
    void Function(String)? onOutput,
  }) async {
    final shared = PythonEnvironment.shared;
    if (shared.loaded) return shared.command(onOutput: onOutput);
    final result = await probe(configured);
    onOutput?.call('Python ${result.version}：${result.path}\n');
    return [result.path, '-X', 'utf8'];
  }

  static Future<({String path, String version})> probe(
    String configured,
  ) async {
    final automatic = ['python', 'python3'].contains(configured);
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final programFiles = Platform.environment['ProgramFiles'];
    final programFilesX86 = Platform.environment['ProgramFiles(x86)'];
    // GUI App 不继承 shell PATH，官方 pkg / 安装器落地的解释器必须显式枚举，
    // 否则对方「明明装了 Python」却探测不到。
    final versions = ['3.16', '3.15', '3.14', '3.13', '3.12'];
    final candidates = <List<String>>[
      [configured],
      if (automatic && Platform.isWindows) ...[
        ['py', '-3'],
        ['python'],
        // 当前用户安装（python.org 安装包默认路径）。
        if (localAppData != null)
          for (final v in versions)
            [
              '$localAppData\\Programs\\Python\\Python${v.replaceAll('.', '')}\\python.exe',
            ],
        // 全用户安装（勾选 Install for all users 时的路径）。
        if (programFiles != null)
          for (final v in versions)
            ['$programFiles\\Python${v.replaceAll('.', '')}\\python.exe'],
        if (programFilesX86 != null)
          for (final v in versions)
            ['$programFilesX86\\Python${v.replaceAll('.', '')}\\python.exe'],
      ],
      if (automatic && Platform.isMacOS) ...[
        ['/opt/homebrew/bin/python3'],
        ['/usr/local/bin/python3'],
        if (home != null) ['$home/bin/python3'],
        // python.org 官方 pkg：/Library/Frameworks/Python.framework/...
        for (final v in versions)
          ['/Library/Frameworks/Python.framework/Versions/$v/bin/python3'],
      ],
      if (automatic) ...[
        for (final v in versions) ['python$v'],
      ],
    ];
    final failures = <String>[];
    for (final candidate in candidates) {
      try {
        final executable = File(candidate.first);
        // macOS 发布包启动不存在的程序时可能收到 SIGPIPE，无法靠 catch 恢复。
        if (executable.isAbsolute) {
          final stat = await executable.stat();
          if (stat.type != FileSystemEntityType.file) {
            failures.add('${candidate.first} 文件不存在或不可访问');
            continue;
          }
          if (!Platform.isWindows && stat.mode & 0x49 == 0) {
            failures.add('${candidate.first} 没有执行权限');
            continue;
          }
        }
        final result = await Process.run(
          candidate.first,
          [
            ...candidate.skip(1),
            '-c',
            'import sys,json; print(json.dumps([sys.executable,sys.version_info.major,sys.version_info.minor,sys.version_info.micro]))',
          ],
          environment: environment,
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        ).timeout(const Duration(seconds: 5));
        final data = result.exitCode == 0
            ? jsonDecode('${result.stdout}'.trim()) as List
            : null;
        if (data != null &&
            ((data[1] as int) > 3 || data[1] == 3 && (data[2] as int) >= 12)) {
          final executable = data[0] as String;
          return (path: executable, version: data.skip(1).join('.'));
        }
        final detail = data == null
            ? '${result.stderr}'.trim()
            : '版本 ${data[1]}.${data[2]}，需要 3.12+';
        failures.add('${candidate.join(' ')}: $detail');
      } catch (e) {
        failures.add('${candidate.join(' ')}: $e');
      }
    }
    if (!automatic && File(configured).isAbsolute) {
      throw StateError('请在顶部重新配置 Python 环境。\n${failures.first}');
    }
    throw StateError(
      '未找到可运行的 Python 3.12+。'
      '${automatic ? '' : '请在顶部重新配置 Python 环境。'}'
      '${Platform.isMacOS
          ? '（Homebrew: /opt/homebrew/bin/python3；python.org 官方包: /Library/Frameworks/Python.framework/Versions/3.12/bin/python3）。若仍失败，请确认解释器存在，或在系统设置中授予「完全磁盘访问权限」。'
          : Platform.isWindows
          ? '（勾选 Add Python to PATH，或安装后使用 py -3；也支持 Program Files 全用户安装）。'
          : '。'}\n${failures.join('\n')}',
    );
  }
}

/// All desktop tools use the same validated executable, including virtual environments.
class PythonEnvironment extends ChangeNotifier {
  PythonEnvironment(this.directory);
  static final shared = PythonEnvironment(Directory(AppSupportPaths.root));
  final Directory directory;
  File _file(String name) => File('${directory.path}/$name.json');
  String path = '', version = '', error = '';
  bool loaded = false;
  int _revision = 0;

  Future<String> _read(String name) async {
    final file = _file(name);
    if (!await file.exists()) return '';
    final value = jsonDecode(await file.readAsString())['python'] as String?;
    return value?.trim() ?? '';
  }

  Future<void> load() async {
    loaded = true;
    version = error = path = '';
    try {
      if (await _file('python').exists()) {
        path = await _read('python');
      } else {
        final legacy = {
          await _read('translation_preferences'),
          await _read('packaging'),
        }..removeAll(['', 'python', 'python3']);
        if (legacy.length > 1) {
          error = '翻译和打包使用了不同的 Python 路径，请选择共用环境。';
        } else if (legacy.isNotEmpty) {
          path = legacy.single;
          await _persist(path);
        }
      }
      if (path.isNotEmpty) await refresh();
    } catch (e) {
      error = '$e';
    }
  }

  Future<void> _persist(String executable) async {
    await directory.create(recursive: true);
    final target = _file('python');
    final temp = File('${target.path}.$pid.tmp');
    await temp.writeAsString(jsonEncode({'python': executable}), flush: true);
    await temp.rename(target.path);
  }

  Future<void> save(String input) async {
    if (input.trim().isEmpty) throw StateError('请选择 Python 可执行文件');
    final result = await TranslationPython.probe(input.trim());
    await _persist(result.path);
    ++_revision;
    path = result.path;
    version = result.version;
    error = '';
    loaded = true;
    notifyListeners();
  }

  Future<void>? _checking;
  Future<void> refresh() => _checking ??= _validate().whenComplete(() {
    _checking = null;
  });

  Future<void> _validate() async {
    if (path.isEmpty) return;
    final revision = _revision;
    try {
      final result = await TranslationPython.probe(path);
      if (revision != _revision || version == result.version) return;
      version = result.version;
      error = '';
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      if (revision != _revision || version.isEmpty && error == message) return;
      version = '';
      error = message;
    }
    notifyListeners();
  }

  Future<List<String>> command({void Function(String)? onOutput}) async {
    await refresh();
    if (version.isEmpty) {
      throw StateError(error.isEmpty ? '请在顶部配置 Python 环境' : error);
    }
    onOutput?.call('Python $version：$path\n');
    return [path, '-X', 'utf8'];
  }
}
