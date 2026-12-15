import 'dart:io';
import 'dart:convert';

/// GUI apps do not inherit the user's shell PATH. Resolve a compatible default,
/// while keeping an explicitly configured interpreter authoritative.
class TranslationPython {
  // Pipes on Windows may otherwise use the system code page (e.g. GBK).
  static const environment = {'PYTHONUTF8': '1', 'PYTHONIOENCODING': 'utf-8'};
  static Future<List<String>> command(
    String configured, {
    void Function(String)? onOutput,
  }) async {
    final automatic = ['python', 'python3'].contains(configured);
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final candidates = <List<String>>[
      [configured],
      if (automatic && Platform.isWindows) ...[
        ['py', '-3'],
        ['python'],
        if (localAppData != null)
          ['$localAppData\\Programs\\Python\\Python312\\python.exe'],
        if (localAppData != null)
          ['$localAppData\\Programs\\Python\\Python313\\python.exe'],
        if (localAppData != null)
          ['$localAppData\\Programs\\Python\\Python314\\python.exe'],
        if (localAppData != null)
          ['$localAppData\\Programs\\Python\\Python315\\python.exe'],
      ],
      if (automatic && Platform.isMacOS) ...[
        ['/opt/homebrew/bin/python3'],
        ['/usr/local/bin/python3'],
        if (home != null) ['$home/bin/python3'],
      ],
      if (automatic) ...[
        ['python3.15'],
        ['python3.14'],
        ['python3.13'],
        ['python3.12'],
      ],
    ];
    final failures = <String>[];
    for (final candidate in candidates) {
      try {
        final result = await Process.run(candidate.first, [
          ...candidate.skip(1),
          '-c',
          'import sys,json; print(json.dumps([sys.executable,sys.version_info.major,sys.version_info.minor]))',
        ]);
        final data = result.exitCode == 0
            ? jsonDecode('${result.stdout}'.trim()) as List
            : null;
        if (data != null &&
            ((data[1] as int) > 3 || data[1] == 3 && (data[2] as int) >= 12)) {
          final executable = data[0] as String;
          onOutput?.call('Python ${data[1]}.${data[2]}：$executable\n');
          return [executable, '-X', 'utf8'];
        }
        final detail = data == null
            ? '${result.stderr}'.trim()
            : '版本 ${data[1]}.${data[2]}，需要 3.12+';
        failures.add('${candidate.join(' ')}: $detail');
      } catch (e) {
        failures.add('${candidate.join(' ')}: $e');
      }
    }
    throw StateError(
      '未找到可运行的 Python 3.12+。'
      '${automatic ? '' : '当前配置的解释器不可用；桌面端将尝试改回自动探测。若仍失败，请安装 Python 3.12+。'}'
      '${Platform.isMacOS
          ? '（如 /opt/homebrew/bin/python3）。若仍失败，请确认解释器存在，或在系统设置中授予「完全磁盘访问权限」。'
          : Platform.isWindows
          ? '（如 %LocalAppData%\\Programs\\Python\\Python3xx\\python.exe，或安装后使用 py -3）。'
          : '。'}\n${failures.join('\n')}',
    );
  }
}
