import 'dart:io';

/// 不执行 git 子进程，避免 macOS 沙箱及 GUI 的 PATH 导致分支误判。
class TranslationGitBranch {
  static Future<({String branch, String? error})> read(
    String projectPath,
  ) async {
    try {
      var directory = Directory(projectPath).absolute;
      while (true) {
        FileSystemEntity? metadata;
        // exists/type 在部分平台会把访问失败当成不存在；列目录能保留真实权限错误。
        await for (final entry in directory.list(followLinks: false)) {
          if (entry.path.split(Platform.pathSeparator).last == '.git') {
            metadata = entry;
            break;
          }
        }
        if (metadata != null) {
          var gitDirectory = Directory(metadata.path);
          final type = await FileSystemEntity.type(metadata.path);
          if (type == FileSystemEntityType.file) {
            final pointer = (await File(metadata.path).readAsString()).trim();
            if (!pointer.startsWith('gitdir:')) {
              throw const FormatException('.git 文件不是有效的 gitdir 引用');
            }
            final target = pointer.substring(7).trim();
            if (target.isEmpty) throw const FormatException('gitdir 路径为空');
            final absolute =
                target.startsWith('/') ||
                target.startsWith(r'\\') ||
                RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(target);
            gitDirectory = Directory(
              absolute
                  ? target
                  : '${directory.path}${Platform.pathSeparator}$target',
            );
          } else if (type != FileSystemEntityType.directory) {
            throw const FileSystemException('无法访问 .git 元数据');
          }
          final head = (await File(
            '${gitDirectory.path}${Platform.pathSeparator}HEAD',
          ).readAsString()).trim();
          if (head.startsWith('ref:')) {
            final ref = head.substring(4).trim();
            if (ref.isEmpty) throw const FormatException('HEAD 引用为空');
            return (
              branch: ref.startsWith('refs/heads/') ? ref.substring(11) : ref,
              error: null,
            );
          }
          if (RegExp(r'^(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})$').hasMatch(head)) {
            return (
              branch: 'detached HEAD · ${head.substring(0, 8)}',
              error: null,
            );
          }
          throw const FormatException('HEAD 内容无效');
        }
        final parent = directory.parent;
        if (parent.path == directory.path) {
          return (branch: '非 Git 项目', error: null);
        }
        directory = parent;
      }
    } catch (e) {
      return (branch: '分支读取失败', error: '$e');
    }
  }
}
