import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 各业务页由 home 组装。协议分析结果可写入共享报告，但不能依赖网络页面。
void main() {
  test('独立工作模块只引用自身和公共层，公共层不反向引用业务页', () {
    const common = {'core', 'shared', 'ui', 'webview'};
    const features = {
      'net_tools',
      'protocol_tools',
      'device_log',
      'tools',
      'notes',
      'packaging',
      'translation',
      'analytics',
      'replay',
    };
    const package = 'package:flutter_app_console/';
    final directives = RegExp(
      r'''^\s*(?:import|export|part(?:\s+of)?)\s+['"]([^'"]+\.dart)['"]''',
      multiLine: true,
    );
    final problems = <String>[];
    final root = Directory('lib').absolute.uri;
    final files = Directory('lib').listSync(recursive: true).whereType<File>();
    for (final source in files) {
      if (!source.path.endsWith('.dart')) continue;
      final file = source.absolute.uri;
      final name = file.path.substring(root.path.length);
      final owner = name.split('/').first;
      if (!features.contains(owner) && !common.contains(owner)) continue;
      for (final match in directives.allMatches(source.readAsStringSync())) {
        final uri = match[1]!;
        if (uri.startsWith('dart:') ||
            (uri.startsWith('package:') && !uri.startsWith(package))) {
          continue;
        }
        final path = uri.startsWith(package)
            ? root.resolve(uri.substring(package.length))
            : file.resolve(uri);
        final destination = path.path.startsWith(root.path)
            ? path.path.substring(root.path.length).split('/').first
            : null;
        if (destination != owner && !common.contains(destination)) {
          problems.add('$name → $uri');
        }
      }
    }
    expect(problems, isEmpty, reason: '跨模块跳转由 home 处理，复用代码放入公共层');
  });
}
