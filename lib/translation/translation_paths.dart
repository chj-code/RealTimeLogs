import 'dart:io';

/// 判断 [path] 是否位于 [root] 内（含自身）。
/// Windows 路径大小写不敏感，避免 resolveSymbolicLinks 后误报「越出项目目录」。
bool isPathInside(String path, String root) {
  final sep = Platform.pathSeparator;
  var resolved = path;
  var base = root.replaceFirst(RegExp(r'[\\/]+$'), '');
  if (Platform.isWindows) {
    resolved = resolved.toLowerCase();
    base = base.toLowerCase();
  }
  return resolved == base || resolved.startsWith('$base$sep');
}
