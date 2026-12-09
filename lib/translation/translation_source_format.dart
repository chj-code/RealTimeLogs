import 'dart:convert';

/// Disk groups are presentation only; collaboration and generated code use full keys.
class TranslationSourceFormat {
  static Map<String, dynamic> flatten(Map<String, dynamic> source) {
    final result = <String, dynamic>{};
    for (final group in source.entries) {
      final value = group.value;
      if (value is! Map) {
        throw FormatException('${group.key}: 翻译或分组必须为对象');
      }
      final isEntry = [
        'zh',
        'en',
      ].any((name) => value.containsKey(name) && value[name] is! Map);
      final entries = isEntry
          ? {group.key: value}
          : {
              for (final item in value.entries)
                '${group.key}.${item.key}': item.value,
            };
      for (final entry in entries.entries) {
        if (result.containsKey(entry.key)) {
          throw FormatException('展开后重复Key: ${entry.key}');
        }
        if (entry.value is! Map) {
          throw FormatException('${entry.key}: 翻译必须为对象');
        }
        result[entry.key] = entry.value;
      }
    }
    return result;
  }

  static String encode(Map<String, dynamic> entries, Iterable<String> pages) {
    final groups = <String, Map<String, dynamic>>{};
    for (final entry in entries.entries) {
      final separator = entry.key.lastIndexOf('.');
      final group = entry.key.substring(0, separator);
      final name = entry.key.substring(separator + 1);
      groups.putIfAbsent(group, () => {})[name] = entry.value;
    }
    final ordered = {
      for (final page in pages)
        if (groups.containsKey(page)) page: groups[page],
      ...groups,
    };
    return '${const JsonEncoder.withIndent('  ').convert(ordered)}\n';
  }
}
