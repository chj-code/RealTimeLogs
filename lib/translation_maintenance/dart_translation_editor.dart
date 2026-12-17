import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import '../app_support_paths.dart';
import '../translation/translation_python.dart';
import 'dart_translation_collaboration.dart';

/// Drafts and saved drafts stay local; save writes source only for manual or enabled direct sync.
class DartTranslationEditor {
  DartTranslationEditor({File? storage})
    : file = storage ?? AppSupportPaths.file('dart_translation_drafts.json');

  final File file;
  Future<void> _writes = Future.value();
  Map<String, dynamic> drafts = {};
  String? root;
  String? _storageKey;
  String? notice;
  bool hasLegacyDrafts = false;

  Future<Map<String, dynamic>> _read() async {
    final backup = File('${file.path}.bak');
    if (!await file.exists() && await backup.exists()) {
      await backup.rename(file.path);
    }
    if (!await file.exists()) return {};
    try {
      return Map<String, dynamic>.from(
        jsonDecode(await file.readAsString()) as Map,
      );
    } on FormatException {
      return _restoreBackup(backup);
    } on TypeError {
      return _restoreBackup(backup);
    }
  }

  Future<Map<String, dynamic>> _restoreBackup(File backup) async {
    // Validate the backup before moving either file; never replace data with an empty map.
    final content = await backup.readAsString();
    final restored = Map<String, dynamic>.from(jsonDecode(content) as Map);
    final damaged =
        '${file.path}.corrupt-${DateTime.now().microsecondsSinceEpoch}';
    await file.rename(damaged);
    await file.writeAsString(content, flush: true);
    notice = '草稿文件损坏，已从备份恢复；损坏文件保留在 $damaged';
    return restored;
  }

  Future<void> load(
    String path, {
    String? branch,
    bool notifyLegacyDrafts = true,
  }) async {
    await _writes;
    notice = null;
    final all = await _read();
    final key = branch == null ? path : jsonEncode([path, branch]);
    drafts = Map<String, dynamic>.from(all[key] as Map? ?? {});
    hasLegacyDrafts = branch != null && (all[path] as Map? ?? {}).isNotEmpty;
    if (hasLegacyDrafts && notifyLegacyDrafts) {
      notice = [
        ?notice,
        '旧版草稿未记录分支，已保留在 ${file.path}，未自动载入；请使用“恢复旧版草稿”，核对所属分支后再恢复。',
      ].join('\n');
    }
    root = path;
    _storageKey = key;
  }

  /// Copy only valid, still-existing entries; keep the original legacy record intact.
  Future<int> restoreLegacy(Map entries) async {
    await _writes;
    final all = await _read();
    final legacy = all[root] as Map? ?? {};
    final next = translationCopy(drafts);
    var count = 0;
    for (final item in legacy.entries) {
      if (next.containsKey(item.key) || entries[item.key] is! Map) continue;
      final draft = item.value;
      if (draft is! Map || draft['base'] is! Map || draft['values'] is! Map) {
        continue;
      }
      try {
        validateTranslationValues(
          entries[item.key] as Map,
          draft['values'] as Map,
        );
      } on FormatException {
        continue;
      }
      // Keep the original base so source conflicts still require explicit review.
      next[item.key as String] = {...translationCopy(draft), 'saved': false};
      count++;
    }
    if (count > 0) await _replaceDrafts(next);
    return count;
  }

  Future<void> persist() {
    final path = _storageKey!;
    final snapshot = jsonDecode(jsonEncode(drafts));
    final operation = _writes.then((_) async {
      final all = await _read();
      all[path] = snapshot;
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      final backup = File('${file.path}.bak');
      await temp.writeAsString(jsonEncode(all), flush: true);
      if (await backup.exists()) await backup.delete();
      if (await file.exists()) await file.rename(backup.path);
      try {
        await temp.rename(file.path);
      } catch (_) {
        if (await backup.exists()) await backup.rename(file.path);
        rethrow;
      }
    });
    _writes = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> saveDrafts(List<String> keys, Map entries) async {
    final next = translationCopy(drafts);
    for (final key in keys) {
      final draft = next[key];
      if (draft == null || entries[key] == null) {
        throw StateError('翻译或草稿已移除：$key');
      }
      validateTranslationValues(entries[key] as Map, draft['values'] as Map);
      draft['saved'] = true;
    }
    await _replaceDrafts(next);
  }

  Future<void> discardAll() => _replaceDrafts({});

  Future<void> _replaceDrafts(Map<String, dynamic> next) async {
    final before = drafts;
    drafts = next;
    try {
      await persist();
    } catch (_) {
      drafts = before;
      rethrow;
    }
  }

  /// Bundled save tools; rewritten when the app embeds a newer script version.
  static const _toolsVersion = '4';

  Future<Directory> _toolsDir() async {
    final dir = AppSupportPaths.directory('translation_edit_tools');
    await dir.create(recursive: true);
    final stamp = File('${dir.path}/.version');
    final current = await stamp.exists() ? await stamp.readAsString() : '';
    if (current.trim() != _toolsVersion) {
      for (final name in ['save.py', 'patch.dart']) {
        await File('${dir.path}/$name').writeAsString(
          await rootBundle.loadString('tool/translation_edit/$name'),
          flush: true,
        );
      }
      await stamp.writeAsString(_toolsVersion, flush: true);
    }
    return dir;
  }

  /// [baselineEntries] skips the first full project extract (direct auto-sync).
  /// [verify] false skips the post-write full extract; manual sync keeps true.
  Future<Map<String, dynamic>> save(
    List<String> keys, {
    required String python,
    String? sdk,
    Map? baselineEntries,
    bool verify = true,
  }) async {
    await _writes;
    Process? process;
    try {
      final folder = await _toolsDir();
      final command = await TranslationPython.command(python);
      process = await Process.start(
        command.first,
        [...command.skip(1), '${folder.path}/save.py'],
        environment: TranslationPython.environment,
        workingDirectory: root,
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      process.stdin.write(
        jsonEncode({
          'root': root,
          'sdk': sdk,
          'verify': verify,
          if (baselineEntries != null) 'baseline': baselineEntries,
          'changes': [
            for (final key in keys)
              {'key': key, ...Map<String, dynamic>.from(drafts[key] as Map)},
          ],
        }),
      );
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(minutes: 5));
      final out = await output, error = await errors;
      if (code != 0) throw StateError(error.trim().isEmpty ? out : error);
      return Map<String, dynamic>.from(jsonDecode(out) as Map);
    } finally {
      process?.kill();
    }
  }
}
