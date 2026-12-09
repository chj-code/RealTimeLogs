import 'translation_project.dart';
import 'translation_placeholders.dart';

/// Advisory checks never change translations; empty English is an intentional fallback.
class TranslationQuality {
  static List<Map<String, String>> inspect(TranslationSnapshot snapshot) {
    final result = <Map<String, String>>[];
    final translations = <String, Set<String>>{};
    Set<String> parameters(String text) => RegExp(
      r'@([A-Za-z_][A-Za-z0-9_]*)',
    ).allMatches(text).map((m) => m[1]!).toSet();
    for (final row in snapshot.entries.entries) {
      final zh = '${row.value['zh'] ?? ''}', en = '${row.value['en'] ?? ''}';
      void warn(String message) =>
          result.add({'key': row.key, 'message': message});
      if (zh.trim().isEmpty) warn('中文为空');
      if (zh != zh.trim() || en != en.trim()) warn('存在首尾空白，请确认是否有意保留');
      if (en.isNotEmpty) {
        final optional = (row.value['optionalParameters'] as List? ?? [])
            .cast<String>()
            .toSet();
        final a = parameters(zh).difference(optional),
            b = parameters(en).difference(optional);
        if (a.length != b.length ||
            !a.containsAll(b) ||
            TranslationPlaceholders.count(zh) !=
                TranslationPlaceholders.count(en)) {
          warn('中英文占位符不一致');
        }
        if ('\n'.allMatches(zh).length != '\n'.allMatches(en).length) {
          warn('中英文换行数量不一致');
        }
        translations.putIfAbsent(zh, () => {}).add(en);
      }
    }
    for (final row in snapshot.entries.entries) {
      if ((translations[row.value['zh']]?.length ?? 0) > 1) {
        result.add({'key': row.key, 'message': '相同中文存在不同英文，请核对场景或术语'});
      }
    }
    return result;
  }
}
