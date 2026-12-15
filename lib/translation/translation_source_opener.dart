import 'dart:io';
import 'translation_paths.dart';

/// Opens only Dart source within the selected project, without shell interpolation.
class TranslationSourceOpener {
  static const editors = {
    'cursor': '/Applications/Cursor.app/Contents/Resources/app/bin/cursor',
    'vscode':
        '/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code',
    'studio': '/Applications/Android Studio.app/Contents/MacOS/studio',
  };

  static Future<String> validate(String root, String relative, int line) async {
    final parts = relative.replaceAll('\\', '/').split('/');
    if (line < 1 ||
        parts.any((part) => part.isEmpty || part == '..' || part == '.') ||
        !relative.endsWith('.dart')) {
      throw ArgumentError('无效的源码位置');
    }
    final base = await Directory(root).resolveSymbolicLinks();
    final file = await File('$base/${parts.join('/')}').resolveSymbolicLinks();
    if (!isPathInside(file, base)) throw ArgumentError('文件不在当前项目内');
    return file;
  }

  static Future<void> open(
    String root,
    String relative,
    int line,
    String editor,
  ) async {
    final executable = editors[editor];
    if (executable == null) throw ArgumentError('不支持的编辑器');
    final file = await validate(root, relative, line);
    if (!Platform.isMacOS || !await File(executable).exists()) {
      throw StateError('未找到所选编辑器，请选择已安装的 Cursor、VS Code 或 Android Studio');
    }
    await Process.start(
      executable,
      editor == 'studio'
          ? ['--line', '$line', file]
          : ['--reuse-window', '--goto', '$file:$line'],
      mode: ProcessStartMode.detached,
    );
  }
}
