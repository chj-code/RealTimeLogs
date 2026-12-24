import 'dart:convert';
import 'dart:io';

/// 项目 `build_iot` 归档目录的扫描与删除。
///
/// 安装包与同名 `.json` 构建记录视为一项；日志、报告、符号按平台子目录聚合。
/// 删除只接受位于 `build_iot` 内部的路径，拒绝目录本身和经符号链接逃逸到外部的路径。
class BuildIotStore {
  BuildIotStore(this.projectRoot);

  final String projectRoot;

  static const _packageExts = {'ipa', 'apk', 'aab'};
  static const _groupDirs = {'logs', 'reports', 'symbols'};

  Directory get directory =>
      Directory('$projectRoot${Platform.pathSeparator}build_iot');

  Future<Map<String, dynamic>> scan({Set<String> inUse = const {}}) async {
    final root = directory;
    if (!await root.exists()) {
      return {'exists': false, 'root': root.path, 'items': [], 'totals': {}};
    }
    final items = <Map<String, dynamic>>[];
    await for (final entity in root.list(followLinks: false)) {
      final name = _name(entity.path);
      if (name.startsWith('.')) continue;
      if (entity is Directory && name == 'packages') {
        items.addAll(await _scanPackages(entity, inUse));
      } else if (entity is Directory) {
        final category = _groupDirs.contains(name) ? name : 'other';
        final children = <FileSystemEntity>[];
        await for (final child in entity.list(followLinks: false)) {
          if (!_name(child.path).startsWith('.')) children.add(child);
        }
        if (children.isEmpty) {
          items.add(await _folderItem(entity, category, '$name/'));
        }
        for (final child in children) {
          items.add(
            child is Directory
                ? await _folderItem(
                    child,
                    category,
                    '$name/${_name(child.path)}',
                  )
                : await _fileItem(
                    child,
                    category,
                    '$name/${_name(child.path)}',
                  ),
          );
        }
      } else {
        items.add(await _fileItem(entity, 'other', name));
      }
    }
    final totals = <String, int>{};
    for (final item in items) {
      final category = item['category'] as String;
      totals[category] = (totals[category] ?? 0) + (item['size'] as int);
    }
    return {
      'exists': true,
      'root': root.path,
      'items': items,
      'totals': totals,
    };
  }

  Future<List<Map<String, dynamic>>> _scanPackages(
    Directory dir,
    Set<String> inUse,
  ) async {
    final files = <String, File>{};
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) files[_name(entity.path)] = entity;
    }
    final items = <Map<String, dynamic>>[];
    final claimed = <String>{};
    for (final entry in files.entries) {
      final name = entry.key;
      final partial = name.endsWith('.partial');
      final base = partial ? name.substring(0, name.length - 8) : name;
      final ext = base.contains('.') ? base.split('.').last.toLowerCase() : '';
      if (!_packageExts.contains(ext)) continue;
      final file = entry.value;
      final stat = await file.stat();
      final sidecar = partial ? null : files['$name.json'];
      Map<String, dynamic> meta = {};
      var size = stat.size;
      if (sidecar != null) {
        claimed.add('$name.json');
        size += (await sidecar.stat()).size;
        meta = await _readMeta(sidecar);
      }
      final version = RegExp(
        r'-(\d+\.\d+\.\d+\+\d+)\.(?:ipa|apk|aab)$',
      ).firstMatch(base)?.group(1);
      items.add({
        'path': file.path,
        'name': name,
        'category': partial ? 'partial' : 'package',
        'kind': ext,
        'size': size,
        'modified': stat.modified.millisecondsSinceEpoch,
        'sidecar': sidecar?.path,
        'version': ?version,
        'inUse': inUse.contains(file.path),
        'meta': meta,
      });
    }
    for (final entry in files.entries) {
      final name = entry.key;
      if (!name.endsWith('.json') || claimed.contains(name)) continue;
      final ext = name
          .substring(0, name.length - 5)
          .split('.')
          .last
          .toLowerCase();
      if (!_packageExts.contains(ext)) continue;
      final stat = await entry.value.stat();
      items.add({
        'path': entry.value.path,
        'name': name,
        'category': 'orphan',
        'kind': ext,
        'size': stat.size,
        'modified': stat.modified.millisecondsSinceEpoch,
        'inUse': false,
        'meta': await _readMeta(entry.value),
      });
    }
    return items;
  }

  Future<Map<String, dynamic>> _readMeta(File sidecar) async {
    try {
      final raw = jsonDecode(await sidecar.readAsString());
      if (raw is! Map) return {};
      String? text(String key) {
        final value = raw[key];
        return value == null ? null : '$value';
      }

      final notes = text('notes');
      final commit = text('commit');
      return {
        'environment': ?text('environment'),
        'channel': ?text('channel'),
        'branch': ?text('branch'),
        'commit': ?commit?.substring(0, commit.length < 8 ? commit.length : 8),
        'buildId': ?text('internal_build_id'),
        'status': ?text('status'),
        'startedAt': ?text('started_at'),
        'finishedAt': ?text('finished_at'),
        'notes': ?(notes == null
            ? null
            : (notes.length > 600 ? '${notes.substring(0, 600)}…' : notes)),
      };
    } catch (_) {
      return {};
    }
  }

  Future<Map<String, dynamic>> _folderItem(
    Directory dir,
    String category,
    String label,
  ) async {
    var size = 0, count = 0;
    var latest = (await dir.stat()).modified;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final stat = await entity.stat();
      size += stat.size;
      count++;
      if (stat.modified.isAfter(latest)) latest = stat.modified;
    }
    return {
      'path': dir.path,
      'name': label,
      'category': category,
      'kind': 'dir',
      'size': size,
      'files': count,
      'modified': latest.millisecondsSinceEpoch,
      'inUse': false,
    };
  }

  Future<Map<String, dynamic>> _fileItem(
    FileSystemEntity entity,
    String category,
    String label,
  ) async {
    final stat = await entity.stat();
    return {
      'path': entity.path,
      'name': label,
      'category': category,
      'kind': 'file',
      'size': stat.size,
      'modified': stat.modified.millisecondsSinceEpoch,
      'inUse': false,
    };
  }

  /// 返回位于 `build_iot` 内部的规范路径；不在内部时返回 null。
  String? contained(String path) {
    final root = directory;
    final name = _name(path);
    if (name.isEmpty || name == '.' || name == '..') return null;
    if (!root.existsSync() || FileSystemEntity.isLinkSync(root.path)) {
      return null;
    }
    final rootReal = root.resolveSymbolicLinksSync();
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    // 链接本身可删除，但其所在目录必须真实位于 build_iot 内。
    final parent = File(path).parent;
    if (!parent.existsSync()) return null;
    final parentReal = parent.resolveSymbolicLinksSync();
    final sep = Platform.pathSeparator;
    final inside =
        parentReal == rootReal || parentReal.startsWith('$rootReal$sep');
    if (!inside) return null;
    return '$parentReal$sep$name';
  }

  Future<Map<String, dynamic>> delete(Iterable<String> paths) async {
    var deleted = 0, freed = 0;
    final failed = <Map<String, String>>[];
    for (final path in {...paths}) {
      final target = contained(path);
      if (target == null) {
        failed.add({'path': path, 'error': '不在 build_iot 目录内或已不存在'});
        continue;
      }
      try {
        final type = FileSystemEntity.typeSync(target, followLinks: false);
        if (type == FileSystemEntityType.directory) {
          await for (final entity in Directory(
            target,
          ).list(recursive: true, followLinks: false)) {
            if (entity is File) freed += await entity.length();
          }
          await Directory(target).delete(recursive: true);
        } else if (type == FileSystemEntityType.link) {
          await Link(target).delete();
        } else {
          freed += await File(target).length();
          await File(target).delete();
          final ext = target.split('.').last.toLowerCase();
          final sidecar = File('$target.json');
          if (_packageExts.contains(ext) && await sidecar.exists()) {
            freed += await sidecar.length();
            await sidecar.delete();
          }
        }
        deleted++;
      } catch (error) {
        failed.add({'path': path, 'error': '$error'});
      }
    }
    return {'deleted': deleted, 'freed': freed, 'failed': failed};
  }

  static String _name(String path) {
    // macOS 文件名可包含反斜杠，删除时不能把它后面的文本当成另一个文件名。
    final native = Platform.isWindows
        ? path.replaceAll('/', Platform.pathSeparator)
        : path;
    return native.substring(native.lastIndexOf(Platform.pathSeparator) + 1);
  }
}
