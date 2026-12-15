import 'dart_translation_collaboration.dart';

String translationExcelModule(String key, Map entry) {
  final path = '${entry['source']?['file'] ?? ''}'.replaceAll('\\', '/');
  final relative = path.replaceFirst(
    RegExp(r'^\.?/?lib/lang/(texts|text|generated)/'),
    '',
  );
  if (relative.isEmpty) return key.split('.').first;
  return relative.split('/').first.replaceFirst(RegExp(r'\.dart$'), '');
}

/// Debug / Unused 始终单独成 sheet，不受合并导出影响。
bool translationExcelSpecialModule(String module) =>
    const {'debug', 'unused'}.contains(module.toLowerCase());

List<Map<String, dynamic>> translationExcelSheets(
  Map entries,
  Map drafts,
  Set<String> modules, {
  required bool split,
}) {
  final grouped = <String, List<Map<String, dynamic>>>{};
  final keys = entries.keys.cast<String>().toList()..sort();
  for (final key in keys) {
    final entry = entries[key] as Map;
    final module = translationExcelModule(key, entry);
    if (!modules.contains(module)) continue;
    final values = drafts[key]?['values'] ?? translationValues(entry);
    // 特殊模块永远分 sheet；业务模块才跟随 merge / split。
    final sheet = (split || translationExcelSpecialModule(module))
        ? module
        : 'translations';
    grouped.putIfAbsent(sheet, () => []).add({
      'module': module,
      'key': key,
      'mode': entry['mode'],
      ...Map<String, dynamic>.from(values as Map),
    });
  }
  final names = grouped.keys.toList()
    ..sort((a, b) {
      final as = translationExcelSpecialModule(a);
      final bs = translationExcelSpecialModule(b);
      if (as != bs) return as ? 1 : -1;
      if (a == 'translations') return -1;
      if (b == 'translations') return 1;
      return a.toLowerCase().compareTo(b.toLowerCase());
    });
  return [
    for (final name in names) {'name': name, 'rows': grouped[name]},
  ];
}

/// Build import differences without mutating drafts or source files.
List<Map<String, dynamic>> translationExcelChanges(
  List<Map<String, dynamic>> rows,
  Map disk,
  Map drafts,
) {
  final result = <Map<String, dynamic>>[];
  for (final row in rows) {
    final key = row['key'] as String;
    final entry = disk[key] as Map?;
    String? error;
    Map<String, dynamic> values = {};
    try {
      if (entry == null) {
        throw const FormatException('代码中不存在此 key，不能导入新增或已删除条目');
      }
      if (row['module'] != translationExcelModule(key, entry) ||
          row['mode'] != entry['mode']) {
        throw const FormatException('模块或翻译类型与代码不一致');
      }
      final fields = (entry['templates'] as Map).keys;
      for (final field in ['zh', 'en', 'one', 'other']) {
        if (!fields.contains(field) && row[field] != '') {
          throw FormatException('不适用的字段不能填写：$field');
        }
      }
      values = {for (final field in fields) '$field': row[field]};
      if ((entry['templates'] as Map).values.any(
        (parts) => (parts as List).any(
          (part) => RegExp(r'\{\{[^{}]+\}\}').hasMatch('${part['text'] ?? ''}'),
        ),
      )) {
        throw const FormatException('原文包含参数标记形状的字面量，请在源码中编辑');
      }
      validateTranslationValues(entry, values);
    } catch (e) {
      error = '$e';
    }
    final base = entry == null ? null : translationValues(entry);
    final local = drafts[key]?['values'] ?? base;
    if (error == null && translationEqual(values, local)) continue;
    result.add({
      'key': key,
      'base': base,
      'current': local,
      'incoming': values,
      'error': error,
      'conflict':
          drafts.containsKey(key) &&
          !translationEqual(base, local) &&
          !translationEqual(values, local),
    });
  }
  return result;
}

/// Refuse stale previews and return a new draft map; caller persists it atomically.
Map<String, dynamic> translationExcelDrafts(
  Map review,
  Map disk,
  Map drafts,
  Set<String> keys,
) {
  if (!translationEqual(disk, review['disk']) ||
      !translationEqual(drafts, review['drafts'])) {
    throw StateError('代码或本地草稿已变化，请重新导入后比较');
  }
  final rows = {for (final row in review['rows'] as List) row['key']: row};
  final next = translationCopy(drafts);
  for (final key in keys) {
    final row = rows[key];
    if (row == null || row['error'] != null) throw StateError('条目不能同步：$key');
    final entry = disk[key] as Map;
    validateTranslationValues(entry, row['incoming'] as Map);
    next[key] = {
      'base': translationCopy(entry),
      'values': translationCopy(row['incoming'] as Map),
    };
  }
  return next;
}
