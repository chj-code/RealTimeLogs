import 'dart:convert';
import 'dart:io';
import 'translation_project.dart';
import 'translation_sync_state.dart';

/// 按项目隔离未保存草稿。恢复以磁盘最新版本为底，不覆盖外部的新修改。
class TranslationLocalDraft {
  TranslationLocalDraft(this.directory);
  final Directory directory;
  Future<void> _pending = Future.value();
  File file(String root) =>
      File('${directory.path}/${base64Url.encode(utf8.encode(root))}.json');

  Future<void> write(
    String root,
    TranslationSnapshot base,
    TranslationSnapshot draft,
    String? selected,
    Map<String, dynamic>? input,
  ) {
    final text = jsonEncode({
      'base': base.toJson(),
      'draft': draft.toJson(),
      'selected': selected,
      'input': input,
    });
    final operation = _pending.then((_) async {
      final target = file(root);
      await target.parent.create(recursive: true);
      final temporary = File('${target.path}.tmp');
      await temporary.writeAsString(text, flush: true);
      // Windows 不覆盖已有文件；保留上一版供异常写入时回退。
      final backup = File('${target.path}.bak');
      if (await target.exists()) {
        if (await backup.exists()) await backup.delete();
        await target.rename(backup.path);
      }
      await temporary.rename(target.path);
    });
    _pending = operation.catchError((Object _) {});
    return operation;
  }

  Future<
    ({
      TranslationSnapshot snapshot,
      String? selected,
      Map<String, dynamic>? input,
      String? warning,
    })
  >
  restore(String root, TranslationSnapshot latest) async {
    try {
      return await _restore(root, latest);
    } catch (e) {
      return (
        snapshot: latest,
        selected: null,
        input: null,
        warning: '已读取最新代码，但本机草稿读取失败，原文件保留：${file(root).path}\n$e',
      );
    }
  }

  Future<
    ({
      TranslationSnapshot snapshot,
      String? selected,
      Map<String, dynamic>? input,
      String? warning,
    })
  >
  _restore(String root, TranslationSnapshot latest) async {
    await _pending;
    var source = file(root);
    if (!await source.exists()) source = File('${source.path}.bak');
    if (!await source.exists()) {
      return (snapshot: latest, selected: null, input: null, warning: null);
    }
    final data = jsonDecode(await source.readAsString()) as Map;
    final base = TranslationSnapshot.fromJson(
      Map<String, dynamic>.from(data['base'] as Map),
    );
    final draft = TranslationSnapshot.fromJson(
      Map<String, dynamic>.from(data['draft'] as Map),
    );
    final result = latest.clone();
    final conflicts = <String>{};
    for (final key in {...base.entries.keys, ...draft.entries.keys}) {
      if (TranslationSyncState.equal(base, draft, key)) continue;
      if (!TranslationSyncState.equal(base, latest, key) &&
          !TranslationSyncState.equal(draft, latest, key)) {
        conflicts.add(key);
        continue;
      }
      if (draft.entries.containsKey(key)) {
        result.entries[key] = draft.entries[key];
      } else {
        result.entries.remove(key);
      }
      if (draft.reviews.containsKey(key)) {
        result.reviews[key] = draft.reviews[key];
      } else {
        result.reviews.remove(key);
      }
    }
    String? selected = data['selected'] as String?;
    Map<String, dynamic>? input = data['input'] == null
        ? null
        : Map<String, dynamic>.from(data['input'] as Map);
    if (selected != null &&
        input != null &&
        !TranslationSyncState.equal(base, latest, selected)) {
      conflicts.add(selected);
    }
    if (conflicts.contains(selected) || !result.entries.containsKey(selected)) {
      selected = null;
      input = null;
    }
    String? warning;
    if (conflicts.isNotEmpty) {
      final archive = File(
        '${file(root).path}.conflict-${DateTime.now().microsecondsSinceEpoch}.json',
      );
      await source.copy(archive.path);
      warning =
          '以下条目在代码和草稿中均有改动，已保留磁盘内容，未自动覆盖：${conflicts.join('、')}\n完整草稿备份：${archive.path}';
    }
    return (
      snapshot: result,
      selected: selected,
      input: input,
      warning: warning,
    );
  }
}
