/// Source placeholders use GetX's native positional syntax; named syntax is legacy.
class TranslationPlaceholders {
  static int count(String text) => '%s'.allMatches(text).length;

  static List<String> names(String text) => RegExp(
    r'@([A-Za-z_][A-Za-z_0-9]*)',
  ).allMatches(text).map((match) => match[1]!).toList();

  static String aliasText(Map entry, String text) {
    if (count('${entry['zh']}') == 0) return text;
    final legacy =
        (entry['legacyParameters'] as List?)?.cast<String>() ??
        names('${entry['legacyKey'] ?? ''}');
    if (legacy.isEmpty || legacy.length != count(text)) return text;
    var index = 0;
    return text.replaceAllMapped(RegExp('%s'), (_) => '@${legacy[index++]}');
  }
}
