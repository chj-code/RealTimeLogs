import 'dart:convert';
import 'dart:io';
import 'translation_paths.dart';
import 'translation_preferences.dart';
import 'translation_project.dart';
import 'translation_placeholders.dart';

/// 优先读取当前 Dart 翻译逐项比较；历史快照仅作为旧生成格式的兼容基线。
class TranslationSyncState {
  TranslationSnapshot? baseline;
  Map<String, Map<String, String>>? translations;
  final Map<String, String> signatures = {};
  final Map<String, Set<String>> aliases = {};

  /// Compare JSON structurally: map order and omitted optional defaults are not edits.
  static Object? canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: canonical(value[key])};
    }
    if (value is List) return value.map(canonical).toList();
    return value;
  }

  static Map<String, dynamic>? normalizedEntry(dynamic entry) {
    if (entry is! Map) return null;
    final value = Map<String, dynamic>.from(entry);
    if (value['description'] == '') value.remove('description');
    if (value['parameters'] is Map && (value['parameters'] as Map).isEmpty) {
      value.remove('parameters');
    }
    return value;
  }

  /// Read only declared local parts; resolve constant map spreads without executing Dart.
  /// Returning the effective source also makes the cache sensitive to any part change.
  static Future<String> readSource(TranslationProject project) async {
    final main = project.file('lib/lang/generated/l10n.dart');
    final root = await main.readAsString();
    final directives = RegExp(
      r"^\s*part\s+'([^']+)';",
      multiLine: true,
    ).allMatches(root);
    if (directives.isEmpty) return root;
    final directory = await main.parent.resolveSymbolicLinks();
    final parts = <String>[];
    final paths = <String>{};
    final maps = <String, String>{};
    final declaration = RegExp(
      r'const\s+(\w+)\s*=\s*<String,\s*String>\s*\{([\s\S]*?)^\s*\};',
      multiLine: true,
    );
    for (final directive in directives) {
      final path = directive[1]!;
      if (!RegExp(r'^[a-z0-9_]+(?:/[a-z0-9_]+)*\.dart$').hasMatch(path) ||
          !paths.add(path)) {
        throw const FormatException('生成代码 part 路径无效或重复');
      }
      final file = File('${main.parent.path}/$path');
      final resolved = await file.resolveSymbolicLinks();
      if (!isPathInside(resolved, directory)) {
        throw const FormatException('生成代码 part 超出目录');
      }
      final code = await file.readAsString();
      parts.add(code);
      for (final match in declaration.allMatches(code)) {
        if (maps.containsKey(match[1])) throw const FormatException('生成词典重复');
        maps[match[1]!] = match[2]!;
      }
    }
    final expanded = root.replaceAllMapped(RegExp(r'\.\.\.(\w+)\s*,'), (match) {
      final body = maps[match[1]];
      if (body == null) throw FormatException('未找到生成词典 ${match[1]}');
      return body;
    });
    return '${parts.join('\n')}\n$expanded';
  }

  void readGenerated(String code) {
    translations = null;
    signatures.clear();
    aliases.clear();
    final marker = code.indexOf('const generatedTranslations =');
    if (marker < 0) return;
    final maps = <String, Map<String, String>>{};
    final locales = RegExp(
      r"^\s*'(zh_CN|en_US)':\s*\{([\s\S]*?)^\s*\},",
      multiLine: true,
    );
    final pair = RegExp(
      r'\s*("(?:\\.|[^"\\])*")\s*:\s*("(?:\\.|[^"\\])*")\s*,',
    );
    for (final locale in locales.allMatches(code.substring(marker))) {
      final name = locale[1]!;
      if (maps.containsKey(name)) return;
      final body = locale[2]!;
      final values = <String, String>{};
      var end = 0;
      for (final match in pair.allMatches(body)) {
        // Do not silently skip malformed expressions between valid pairs.
        if (body.substring(end, match.start).trim().isNotEmpty) return;
        String decode(String value) =>
            jsonDecode(value.replaceAll(r'\$', r'$')) as String;
        try {
          final key = decode(match[1]!);
          if (values.containsKey(key)) return;
          values[key] = decode(match[2]!);
        } on FormatException {
          return;
        }
        end = match.end;
      }
      if (body.substring(end).trim().isNotEmpty) return;
      maps[name] = values;
    }
    if (!maps.containsKey('zh_CN') || !maps.containsKey('en_US')) return;
    final accessors = RegExp(
      r'String\s+(?:get\s+\w+\s*=>\s*|\w+\s*\(\s*(\{[^}]*\}|[^)]*)\s*\)\s*\{\s*return\s+)"([^"\n]+)"\s*\.tr',
    );
    for (final match in accessors.allMatches(code.substring(0, marker))) {
      signatures[match[2]!] = (match[1] ?? '')
          .replaceAll(RegExp(r'[{}]'), '')
          .split(',')
          .map((parameter) => parameter.trim().replaceAll(RegExp(r'\s+'), ' '))
          .where((parameter) => parameter.isNotEmpty)
          .join(', ');
    }
    for (final map in maps.values) {
      String? key;
      for (final existingKey in map.keys) {
        if (signatures.containsKey(existingKey)) {
          key = existingKey;
        } else if (key != null) {
          aliases.putIfAbsent(key, () => {}).add(existingKey);
        }
      }
    }
    translations = maps;
  }

  File cache(String root) => File(
    '${TranslationPreferences.defaultFile.parent.path}/translation_sync/${base64Url.encode(utf8.encode(root))}.json',
  );
  Future<void> load(TranslationProject project) async {
    baseline = null;
    translations = null;
    signatures.clear();
    aliases.clear();
    final generated = project.file('lib/lang/generated/l10n.dart');
    String code;
    try {
      if (!await generated.exists()) return;
      code = await readSource(project);
      readGenerated(code);
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
    try {
      final data = jsonDecode(await cache(project.root).readAsString()) as Map;
      if (data['generated'] == code) {
        baseline = TranslationSnapshot.fromJson(
          Map<String, dynamic>.from(data['snapshot'] as Map),
        );
      }
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
  }

  Future<void> record(
    TranslationProject project,
    TranslationSnapshot snapshot,
  ) async {
    final code = await readSource(project);
    final file = cache(project.root);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({'snapshot': snapshot.toJson(), 'generated': code}),
      flush: true,
    );
    baseline = snapshot.clone();
    readGenerated(code);
  }

  static bool equal(
    TranslationSnapshot? a,
    TranslationSnapshot? b,
    String key,
  ) {
    return a != null &&
        b != null &&
        jsonEncode(canonical(normalizedEntry(a.entries[key]))) ==
            jsonEncode(canonical(normalizedEntry(b.entries[key]))) &&
        jsonEncode(canonical(a.reviews[key] ?? {'en': 'needs_review'})) ==
            jsonEncode(canonical(b.reviews[key] ?? {'en': 'needs_review'}));
  }

  /// Count keys, including additions, deletions and review-only edits.
  static Map<String, int> editCounts({
    required TranslationSnapshot pending,
    required TranslationSnapshot? saved,
    required TranslationSnapshot? submitted,
    String? invalidInputKey,
  }) {
    var unsaved = 0, ready = 0;
    final keys = {
      ...pending.entries.keys,
      ...?saved?.entries.keys,
      ...?submitted?.entries.keys,
      ...pending.reviews.keys,
      ...?saved?.reviews.keys,
      ...?submitted?.reviews.keys,
      ?invalidInputKey,
    };
    for (final key in keys) {
      if (key == invalidInputKey || !equal(pending, saved, key)) {
        unsaved++;
      } else if (!equal(pending, submitted, key)) {
        ready++;
      }
    }
    return {'total': unsaved + ready, 'unsaved': unsaved, 'saved': ready};
  }

  /// A text cell only reflects its own language, not review/description changes.
  String languageState({
    required String key,
    required String language,
    required TranslationSnapshot pending,
    required TranslationSnapshot? saved,
    required TranslationSnapshot? disk,
    TranslationSnapshot? remoteBase,
    bool remote = false,
  }) {
    final entry = pending.entries[key] as Map?;
    if (entry == null) return 'normal';
    final value = entry[language];
    if (value != saved?.entries[key]?[language] &&
        value != disk?.entries[key]?[language]) {
      return 'edited';
    }
    if (remote) {
      return value == remoteBase?.entries[key]?[language] ? 'normal' : 'saved';
    }
    if (baseline != null) {
      return value == baseline!.entries[key]?[language] ? 'normal' : 'saved';
    }
    final maps = translations;
    if (maps == null) return 'normal';
    final locale = language == 'zh' ? 'zh_CN' : 'en_US';
    // Empty English falls back to Chinese; a Chinese-only edit must not mark English.
    final expected =
        language == 'en' &&
            value == '' &&
            pending.entries[key]?['allowEmptyEnglish'] != true
        ? maps['zh_CN']![key]
        : value;
    return maps[locale]!.containsKey(key) && maps[locale]![key] == expected
        ? 'normal'
        : 'saved';
  }

  List<String> changes(TranslationSnapshot snapshot) {
    final maps = translations;
    if (maps != null) {
      return {...signatures.keys, ...snapshot.entries.keys}.where((key) {
        final entry = snapshot.entries[key];
        if (entry == null) return true;
        final en = entry['en'] == '' && entry['allowEmptyEnglish'] != true
            ? entry['zh']
            : entry['en'];
        final parameters = entry['parameters'] as Map? ?? {};
        final count = TranslationPlaceholders.count(entry['zh']);
        final signature = count > 0
            ? List.generate(
                count,
                (index) => 'Object arg${index + 1}',
              ).join(', ')
            : parameters.entries
                  .map((p) => "required ${p.value['type']} ${p.key}")
                  .join(', ');
        if (signatures[key] != signature) return true;
        for (final alias in [
          key,
          if (entry['legacyKey'] != null) entry['legacyKey'],
          ...?entry['legacyAliases'] as List?,
        ]) {
          final expectedZh = alias != entry['legacyKey']
              ? entry['zh']
              : TranslationPlaceholders.aliasText(entry, entry['zh']);
          final expectedEn = alias != entry['legacyKey']
              ? en
              : TranslationPlaceholders.aliasText(entry, en);
          if (maps['zh_CN']![alias] != expectedZh ||
              maps['en_US']![alias] != expectedEn) {
            return true;
          }
        }
        // 生成器把兼容别名紧随语义 Key 写入，移除别名也需要同步。
        if ((aliases[key] ?? {}).any(
          (alias) =>
              alias != entry['legacyKey'] &&
              !(entry['legacyAliases'] as List? ?? []).contains(alias),
        )) {
          return true;
        }
        return false;
      }).toList();
    }
    return {
      ...?baseline?.entries.keys,
      ...snapshot.entries.keys,
    }.where((key) => !equal(baseline, snapshot, key)).toList();
  }
}
