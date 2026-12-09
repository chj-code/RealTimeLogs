import 'dart:convert';
import 'translation_project.dart';
import 'translation_sync_state.dart';

/// Three-way refresh: saved is the common base, draft is ours, disk is theirs.
/// Refresh only changes the editor; writing files remains an explicit save.
class TranslationRefreshMerge {
  TranslationRefreshMerge(this.base, this.local, this.disk) {
    merged = disk.clone();
    final common = base.entries.keys.where(disk.entries.containsKey).toList();
    final diskOrder = disk.entries.keys
        .where(base.entries.containsKey)
        .toList();
    final moved = <String>{
      for (var i = 0; i < common.length; i++)
        if (common[i] != diskOrder[i]) common[i],
    };
    for (final key in {...base.entries.keys, ...local.entries.keys}) {
      if (TranslationSyncState.equal(base, local, key) ||
          TranslationSyncState.equal(local, disk, key)) {
        continue;
      }
      final locationChanged =
          moved.contains(key) || base.page(key) != disk.page(key);
      if (!TranslationSyncState.equal(base, disk, key) || locationChanged) {
        conflicts.add(key);
        reasons[key] = !disk.entries.containsKey(key)
            ? '磁盘已删除或改名，本地仍有修改'
            : !local.entries.containsKey(key)
            ? '本地已删除，磁盘仍有修改'
            : !base.entries.containsKey(key)
            ? '双方新增了相同 Key'
            : locationChanged
            ? '磁盘调整了位置，本地也有修改'
            : '双方修改了同一条翻译';
      } else {
        _copy(local, merged, key);
      }
    }
  }

  final TranslationSnapshot base, local, disk;
  late final TranslationSnapshot merged;
  final List<String> conflicts = [];
  final Map<String, String> reasons = {};

  static bool sameFiles(TranslationSnapshot a, TranslationSnapshot b) =>
      jsonEncode(a.entries.keys.toList()) ==
          jsonEncode(b.entries.keys.toList()) &&
      jsonEncode(TranslationSyncState.canonical(a.entries)) ==
          jsonEncode(TranslationSyncState.canonical(b.entries)) &&
      jsonEncode(TranslationSyncState.canonical(a.reviews)) ==
          jsonEncode(TranslationSyncState.canonical(b.reviews)) &&
      jsonEncode(a.pages) == jsonEncode(b.pages);

  List<Map<String, dynamic>> get details => [
    for (final key in conflicts)
      {
        'key': key,
        'reason': reasons[key],
        'base': base.entries[key],
        'local': local.entries[key],
        'disk': disk.entries[key],
        'baseReview': base.reviews[key],
        'localReview': local.reviews[key],
        'diskReview': disk.reviews[key],
        'basePage': base.page(key),
        'localPage': local.page(key),
        'diskPage': disk.page(key),
        'canKeepBoth':
            local.entries.containsKey(key) && disk.entries.containsKey(key),
      },
  ];

  TranslationSnapshot resolve(Map<String, dynamic> decisions) {
    final result = merged.clone();
    for (final key in conflicts) {
      final decision = decisions[key];
      if (decision is! Map) throw FormatException('请选择 $key 的处理方式');
      switch (decision['choice']) {
        case 'disk':
          break;
        case 'local':
          _copy(local, result, key);
          _restoreOrder(result, key);
        case 'both':
          final newKey = (decision['newKey'] as String? ?? '').trim();
          if (!local.entries.containsKey(key) ||
              !disk.entries.containsKey(key)) {
            throw FormatException('$key 的一方已删除，请选择保留的一方');
          }
          if (newKey.isEmpty ||
              result.entries.containsKey(newKey) ||
              local.entries.containsKey(newKey) ||
              disk.entries.containsKey(newKey)) {
            throw FormatException('$key 需要一个未使用的新 Key');
          }
          result.entries[newKey] = Map<String, dynamic>.from(local.entries[key])
            ..remove('legacyKey');
          if (local.reviews.containsKey(key)) {
            result.reviews[newKey] = local.reviews[key];
          }
        default:
          throw FormatException('请选择 $key 的处理方式');
      }
    }
    TranslationProject.validate(result);
    return result;
  }

  static void _copy(
    TranslationSnapshot from,
    TranslationSnapshot to,
    String key,
  ) {
    if (from.entries.containsKey(key)) {
      to.entries[key] = copyJson(Map<String, dynamic>.from(from.entries[key]));
    } else {
      to.entries.remove(key);
    }
    if (from.reviews.containsKey(key) && from.entries.containsKey(key)) {
      to.reviews[key] = copyJson(Map<String, dynamic>.from(from.reviews[key]));
    } else {
      to.reviews.remove(key);
    }
  }

  void _restoreOrder(TranslationSnapshot result, String key) {
    if (!result.entries.containsKey(key)) return;
    final localKeys = local.entries.keys.toList();
    final index = localKeys.indexOf(key);
    final before = localKeys
        .take(index)
        .where(result.entries.containsKey)
        .toList();
    final after = localKeys
        .skip(index + 1)
        .where(result.entries.containsKey)
        .toList();
    final entry = result.entries.remove(key);
    final reordered = <String, dynamic>{};
    if (before.isEmpty && after.isEmpty) reordered[key] = entry;
    for (final item in result.entries.entries) {
      if (before.isEmpty && after.isNotEmpty && item.key == after.first) {
        reordered[key] = entry;
      }
      reordered[item.key] = item.value;
      if (before.isNotEmpty && item.key == before.last) reordered[key] = entry;
    }
    result.entries
      ..clear()
      ..addAll(reordered);
  }
}
