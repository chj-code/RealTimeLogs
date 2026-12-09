import 'translation_project.dart';

/// Suggestions are advisory; callers apply them only after an explicit user action.
class TranslationGlossary {
  static List<Map<String, String>> suggest(
    TranslationSnapshot snapshot,
    String? key,
    Map<String, String> terms,
  ) {
    final zh = snapshot.entries[key]?['zh'] as String? ?? '';
    if (zh.isEmpty) return [];
    final result = <Map<String, String>>[];
    final seen = <String>{};
    for (final row in snapshot.entries.entries) {
      final en = row.value['en'] as String? ?? '';
      if (row.key != key &&
          row.value['zh'] == zh &&
          en.isNotEmpty &&
          seen.add(en)) {
        result.add({'zh': zh, 'en': en, 'source': row.key, 'kind': '译文'});
      }
      if (result.length >= 10) break;
    }
    for (final term in terms.entries) {
      if (term.key.isNotEmpty && zh.contains(term.key) && seen.add(term.value)) {
        result.add({
          'zh': term.key,
          'en': term.value,
          'source': '本地术语',
          'kind': term.key == zh ? '译文' : '术语',
        });
      }
      if (result.length >= 10) break;
    }
    return result;
  }
}
