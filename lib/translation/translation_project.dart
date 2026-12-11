import 'dart:convert';
import 'dart:io';
import 'reference_search.dart';
import 'translation_git_branch.dart';
import 'translation_python.dart';
import 'translation_paths.dart';
import 'translation_transaction.dart';
import 'translation_source_format.dart';
import 'translation_placeholders.dart';

Map<String, dynamic> copyJson(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

class TranslationSnapshot {
  TranslationSnapshot({
    required this.name,
    required this.branch,
    this.branchError,
    required this.entries,
    required this.pages,
    required this.reviews,
  });
  final String name;
  final String branch;
  final String? branchError;
  final Map<String, dynamic> entries;
  final Map<String, dynamic> pages;
  final Map<String, dynamic> reviews;
  Map<String, dynamic> toJson() => {
    'name': name,
    'branch': branch,
    if (branchError != null) 'branchError': branchError,
    'entries': entries,
    'pages': pages,
    'reviews': reviews,
  };
  factory TranslationSnapshot.fromJson(Map<String, dynamic> json) =>
      TranslationSnapshot(
        name: json['name'] as String,
        branch: json['branch'] as String,
        branchError: json['branchError'] as String?,
        entries: Map<String, dynamic>.from(json['entries'] as Map),
        pages: Map<String, dynamic>.from(json['pages'] as Map),
        reviews: Map<String, dynamic>.from(json['reviews'] as Map),
      );
  TranslationSnapshot clone() =>
      TranslationSnapshot.fromJson(copyJson(toJson()));
  String page(String key) {
    final prefixes = pages.keys.where((p) => key.startsWith('$p.')).toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    return prefixes.isEmpty ? '未归属' : pages[prefixes.first]['name'].toString();
  }
}

class TranslationProject {
  TranslationProject(String path)
    : root = path.length > 3 ? path.replaceFirst(RegExp(r'[\\/]+$'), '') : path;
  final String root;
  Map<String, String> _baseline = {};
  File file(String path) => File(
    '$root${Platform.pathSeparator}${path.replaceAll('/', Platform.pathSeparator)}',
  );
  Future<Map<String, dynamic>> _read(String path) async {
    final f = file(path);
    if (!await f.exists()) return {};
    final resolved = await f.resolveSymbolicLinks();
    final base = await Directory(root).resolveSymbolicLinks();
    if (!isPathInside(resolved, base)) {
      throw StateError('文件越出项目目录');
    }
    final text = await f.readAsString();
    _baseline[path] = text;
    return Map<String, dynamic>.from(jsonDecode(text) as Map);
  }

  Future<void> _requireJsonSource() async {
    final marker = file('localization/dart_source.json');
    if (await marker.exists()) {
      final data = jsonDecode(await marker.readAsString()) as Map;
      if (data['mode'] == 'dart') {
        throw StateError('此项目已改为 Dart 翻译源，请切换顶部「翻译维护」。旧 JSON 仅为历史快照，已禁止编辑和同步。');
      }
    }
  }

  Future<TranslationSnapshot> load() => TranslationTransaction.run(root, _load);

  Future<TranslationSnapshot> _load() async {
    await _requireJsonSource();
    final dir = Directory('$root/localization');
    if (!await dir.exists()) throw StateError('所选目录没有 localization');
    _baseline = {};
    final entries = <String, dynamic>{};
    final files = await dir
        .list(followLinks: false)
        .where((e) => e is File && e.path.endsWith('.json'))
        .toList();
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final f in files) {
      final name = f.uri.pathSegments.last;
      final data = TranslationSourceFormat.flatten(
        await _read('localization/$name'),
      );
      for (final entry in data.entries) {
        if (!entry.key.startsWith('${name.substring(0, name.length - 5)}.') ||
            entries.containsKey(entry.key)) {
          throw FormatException('模块或重复Key错误: ${entry.key}');
        }
        entries[entry.key] = entry.value;
      }
    }
    final reviews = await _read('localization/metadata/reviews.json');
    final pages = await _read('localization/metadata/pages.json');
    final git = await TranslationGitBranch.read(root);
    final snap = TranslationSnapshot(
      name: Directory(root).uri.pathSegments.where((p) => p.isNotEmpty).last,
      branch: git.branch,
      branchError: git.error,
      entries: entries,
      pages: pages,
      reviews: reviews,
    );
    validate(snap);
    return snap;
  }

  static final _reserved =
      'abstract as assert async await augment base break case catch class const continue covariant default deferred do dynamic else enum export extends extension external factory false final finally for Function get hide if implements import in interface is late library mixin native new null of on operator part required rethrow return sealed set show static super switch sync this throw true try typedef var void when while with yield hashCode runtimeType noSuchMethod toString'
          .split(' ')
          .toSet();

  static void validate(TranslationSnapshot snapshot) {
    final classes = <String, String>{};
    final keyPattern = RegExp(r'^[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)+$');
    Set<String> parameters(String text) => RegExp(
      r'@([A-Za-z_][A-Za-z_0-9]*)',
    ).allMatches(text).map((m) => m[1]!).toSet();
    for (final e in snapshot.entries.entries) {
      if (!keyPattern.hasMatch(e.key) || e.value is! Map) {
        throw FormatException('无效Key: ${e.key}');
      }
      final parts = e.key.split('.');
      if (parts.any(_reserved.contains)) {
        throw FormatException('${e.key}: Key包含Dart保留名称');
      }
      for (var i = 1; i < parts.length; i++) {
        final path = parts.take(i).join('.');
        if (snapshot.entries.containsKey(path)) {
          throw FormatException('$path / ${e.key}: 翻译Key不能同时作为页面分组');
        }
        final name = parts
            .take(i)
            .map((p) => '${p[0].toUpperCase()}${p.substring(1)}')
            .join();
        if (classes.containsKey(name) && classes[name] != path) {
          throw FormatException('$path / ${classes[name]}: 生成类名冲突');
        }
        classes[name] = path;
      }
      final v = e.value as Map;
      if (v['zh'] is! String ||
          (v['zh'] as String).trim().isEmpty ||
          v['en'] is! String) {
        throw FormatException('${e.key}: 中文必填，英文允许空字符串');
      }
      for (final field in ['legacyAliases', 'legacyParameters']) {
        final values = v[field];
        if (values != null &&
            (values is! List || values.any((a) => a is! String || a.isEmpty))) {
          throw FormatException('${e.key}: $field 格式无效');
        }
      }
      final parameterDefinitions = v['parameters'];
      if (parameterDefinitions != null && parameterDefinitions is! Map) {
        throw FormatException('${e.key}: 参数定义必须为对象');
      }
      for (final parameter in (parameterDefinitions as Map? ?? {}).entries) {
        if (parameter.key is! String ||
            !RegExp(r'^[a-z][A-Za-z0-9]*$').hasMatch(parameter.key as String) ||
            _reserved.contains(parameter.key) ||
            parameter.value is! Map ||
            !['String', 'int', 'double'].contains(parameter.value['type'])) {
          throw FormatException('${e.key}: 参数类型仅支持 String/int/double');
        }
      }
      final declared = (v['parameters'] as Map? ?? {}).keys
          .cast<String>()
          .toSet();
      final zh = parameters(v['zh']);
      final en = parameters(v['en']);
      final count = TranslationPlaceholders.count(v['zh']);
      if (count > 0 || TranslationPlaceholders.count(v['en']) > 0) {
        if (declared.isNotEmpty || zh.isNotEmpty || en.isNotEmpty) {
          throw FormatException('${e.key}: 不可混用 %s 与命名参数');
        }
        if ((v['en'] as String).isNotEmpty &&
            count != TranslationPlaceholders.count(v['en'])) {
          throw FormatException('${e.key}: 中英文 %s 数量不一致');
        }
        final legacy =
            (v['legacyParameters'] as List?)?.cast<String>() ??
            TranslationPlaceholders.names('${v['legacyKey'] ?? ''}');
        if (legacy.isNotEmpty && legacy.length != count) {
          throw FormatException('${e.key}: 兼容Key参数数量不一致');
        }
      }
      final optionalValue = v['optionalParameters'] ?? [];
      if (optionalValue is! List ||
          optionalValue.any((n) => n is! String || !declared.contains(n))) {
        throw FormatException('${e.key}: 可选参数无效');
      }
      final optional = optionalValue.cast<String>().toSet();
      if (!declared.containsAll(zh) ||
          !zh.union(optional).containsAll(declared) ||
          ((v['en'] as String).isNotEmpty &&
              (!declared.containsAll(en) ||
                  !en.union(optional).containsAll(declared)))) {
        throw FormatException('${e.key}: 参数定义或中英文占位符不一致');
      }
      if (v.containsKey('allowEmptyEnglish') &&
          v['allowEmptyEnglish'] is! bool) {
        throw FormatException('${e.key}: 空英文选项必须为布尔值');
      }
    }
    final aliases = <String, String>{};
    for (final row in snapshot.entries.entries) {
      final entry = row.value as Map;
      for (final alias in [
        if (entry.containsKey('legacyKey')) entry['legacyKey'],
        ...?entry['legacyAliases'] as List?,
      ]) {
        if (alias is! String ||
            alias.isEmpty ||
            snapshot.entries.containsKey(alias) ||
            aliases.containsKey(alias)) {
          throw FormatException('${row.key}: 无效或重复兼容 Key $alias');
        }
        aliases[alias] = row.key;
      }
    }
    final linked = <String, String>{};
    for (final item in snapshot.entries.entries) {
      final entry = item.value as Map;
      if (!entry.containsKey('pluralOf')) continue;
      final target = entry['pluralOf'];
      if (target is! String ||
          target.isEmpty ||
          target == item.key ||
          !snapshot.entries.containsKey(target)) {
        throw FormatException('${item.key}: pluralOf 必须指向已有的其它单数条目');
      }
      final singular = snapshot.entries[target] as Map;
      if (target.split('.').first != item.key.split('.').first ||
          singular.containsKey('pluralOf')) {
        throw FormatException('${item.key}: 单复数必须在同一模块，不能链式或循环关联');
      }
      if (linked.containsKey(target)) {
        throw FormatException('${item.key}: $target 已有关联复数 ${linked[target]}');
      }
      final count = TranslationPlaceholders.count(entry['zh']);
      if (count < 1 || count != TranslationPlaceholders.count(singular['zh'])) {
        throw FormatException('${item.key}: 单复数需具有相同数量的 %s，第一个参数为数量');
      }
      linked[target] = item.key;
    }
    for (final review in snapshot.reviews.values) {
      if (review is! Map ||
          review.values.any(
            (v) => ![
              'needs_review',
              'approved',
              'translated',
              'untranslated',
            ].contains(v),
          )) {
        throw const FormatException('审核状态无效');
      }
    }
  }

  Future<void> save(TranslationSnapshot snapshot) =>
      TranslationTransaction.run(root, () => _save(snapshot));

  Future<void> _save(TranslationSnapshot snapshot) async {
    await _requireJsonSource();
    validate(snapshot);
    // 外部修改不静默覆盖；用户刷新后再进行明确合并。
    for (final entry in _baseline.entries) {
      if (!await file(entry.key).exists() ||
          await file(entry.key).readAsString() != entry.value) {
        throw StateError('项目文件已被外部修改，请刷新后重新应用草稿');
      }
    }
    final modules = <String, Map<String, dynamic>>{};
    for (final path in _baseline.keys.where(
      (p) => p.startsWith('localization/') && !p.substring(13).contains('/'),
    )) {
      modules[path.split('/').last.replaceAll('.json', '')] = {};
    }
    for (final e in snapshot.entries.entries) {
      modules.putIfAbsent(e.key.split('.').first, () => {})[e.key] = e.value;
    }
    final writes = <String, String>{
      for (final m in modules.entries)
        'localization/${m.key}.json': TranslationSourceFormat.encode(
          m.value,
          snapshot.pages.keys,
        ),
    };
    writes['localization/metadata/reviews.json'] =
        '{\n${snapshot.reviews.entries.map((e) => '  ${jsonEncode(e.key)}: ${jsonEncode(e.value)}').join(',\n')}\n}\n';
    for (final path in writes.keys) {
      if (!_baseline.containsKey(path) && await file(path).exists()) {
        throw StateError('文件在编辑期间被创建，请刷新');
      }
    }
    await TranslationTransaction.write(root, writes);
    await _load();
  }

  Future<List<Map<String, dynamic>>> references(String key, String? legacy) {
    return ReferenceSearch().start(root, key, legacy);
  }

  Future<List<Map<String, dynamic>>> scanReferences(
    String key,
    String? legacy,
  ) async {
    final result = <Map<String, dynamic>>[];
    final accessor = RegExp(
      r'\bL10n\s*\.\s*' +
          key.split('.').map(RegExp.escape).join(r'\s*\.\s*') +
          r'(?![A-Za-z0-9_])',
    );
    final base = await Directory(root).resolveSymbolicLinks();
    for (final folder in ['lib', 'test']) {
      final dir = Directory('$root/$folder');
      if (!await dir.exists()) continue;
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File ||
            !entity.path.endsWith('.dart') ||
            entity.path.contains(
              '${Platform.pathSeparator}generated${Platform.pathSeparator}',
            ) ||
            entity.path.contains(
              '${Platform.pathSeparator}lang${Platform.pathSeparator}',
            )) {
          continue;
        }
        if (!isPathInside(await entity.resolveSymbolicLinks(), base)) {
          continue;
        }
        if (await entity.length() > 2 * 1024 * 1024) continue;
        final source = await entity.readAsString();
        final lines = const LineSplitter().convert(source);
        final lineStarts = _lineStartOffsets(source, lines);
        // line -> first match offset on that line
        final hits = <int, int>{};
        var offset = 0, line = 0;
        for (final match in accessor.allMatches(source)) {
          while (offset < match.start) {
            if (source.codeUnitAt(offset) == 10) line++;
            offset++;
          }
          hits.putIfAbsent(line, () => match.start);
        }
        for (var i = 0; i < lines.length; i++) {
          if (hits.containsKey(i)) continue;
          final index = _quotedKeyIndex(lines[i], key, legacy);
          if (index != null) hits[i] = lineStarts[i] + index;
        }
        final ordered = hits.keys.toList()..sort();
        for (final i in ordered) {
          result.add({
            'file': entity.path.substring(root.length + 1),
            'line': i + 1,
            'code': _referenceSnippet(source, lines, i, hits[i]!),
          });
          if (result.length >= 200) return result;
        }
      }
    }
    return result;
  }

  /// Scan each source once; declarations and generated translation resources are excluded.
  /// Results are static candidates: dynamically assembled keys still need manual review.
  Future<List<Map<String, dynamic>>> scanUnusedTranslations(
    Map<String, dynamic> entries,
  ) async {
    final used = <String>{};
    final aliases = <String, Set<String>>{};
    for (final item in entries.entries) {
      aliases.putIfAbsent(item.key, () => {}).add(item.key);
      for (final legacy in [
        item.value['legacyKey'],
        ...?item.value['legacyAliases'] as List?,
      ]) {
        if (legacy is String && legacy.isNotEmpty) {
          aliases.putIfAbsent(legacy, () => {}).add(item.key);
        }
      }
    }
    void markAccessor(String accessor) {
      var key = accessor.replaceAll(RegExp(r'\s'), '');
      while (!entries.containsKey(key) && key.contains('.')) {
        key = key.substring(0, key.lastIndexOf('.'));
      }
      if (entries.containsKey(key)) used.add(key);
    }

    final interpolatedAccessor = RegExp(
      r'\bL10n\s*\.\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)',
    );
    // Match comments and strings before accessors, so commented code is not a use.
    final tokens = RegExp(
      r'''//[^\r\n]*|/\*[\s\S]*?\*/|r?(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|\bL10n\s*\.\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)''',
    );
    final base = await Directory(root).resolveSymbolicLinks();
    for (final folder in ['lib', 'test']) {
      final directory = Directory('$root/$folder');
      if (!await directory.exists()) continue;
      await for (final entity in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File ||
            !entity.path.endsWith('.dart') ||
            entity.path.contains(
              '${Platform.pathSeparator}generated${Platform.pathSeparator}',
            ) ||
            entity.path.contains(
              '${Platform.pathSeparator}lang${Platform.pathSeparator}',
            )) {
          continue;
        }
        if (!isPathInside(await entity.resolveSymbolicLinks(), base)) {
          continue;
        }
        final source = await entity.readAsString();
        for (final match in tokens.allMatches(source)) {
          final accessor = match[1];
          if (accessor != null) {
            markAccessor(accessor);
            continue;
          }
          final token = match[0]!;
          if (token.startsWith('//') || token.startsWith('/*')) continue;
          final raw = token.startsWith('r');
          final literal = token.substring(raw ? 2 : 1, token.length - 1);
          if (!raw && literal.contains(r'${')) {
            for (final embedded in interpolatedAccessor.allMatches(literal)) {
              markAccessor(embedded[1]!);
            }
          }
          final value = raw
              ? literal
              : literal.replaceAllMapped(
                  RegExp(
                    r'\\(?:u\{([0-9a-fA-F]+)\}|u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|(.))',
                  ),
                  (m) {
                    final hex = m[1] ?? m[2] ?? m[3];
                    if (hex != null) {
                      return String.fromCharCode(int.parse(hex, radix: 16));
                    }
                    return {'n': '\n', 'r': '\r', 't': '\t'}[m[4]] ?? m[4]!;
                  },
                );
          used.addAll(aliases[value] ?? {});
        }
      }
    }
    return [
      for (final key in entries.keys)
        if (!used.contains(key)) {'key': key},
    ];
  }

  Future<String> run(
    String python,
    String action, {
    String? importPath,
    bool applyImport = false,
    void Function(String)? onOutput,
  }) async {
    if (!['check', 'generate', 'export', 'import'].contains(action)) {
      throw ArgumentError('不支持的命令');
    }
    final script = file('tool/l10n/cli.py');
    if (!await script.exists()) throw StateError('项目没有 tool/l10n/cli.py');
    final args = [
      'tool/l10n/cli.py',
      action,
      if (action == 'export') '--all',
      if (action == 'import') ...[
        importPath!,
        applyImport ? '--yes' : '--dry-run',
      ],
    ];
    final command = await TranslationPython.command(python, onOutput: onOutput);
    final arguments = [...command.skip(1), '-u', ...args];
    final context =
        '工作目录：$root\n命令：${jsonEncode([command.first, ...arguments])}';
    onOutput?.call('$context\n');
    late final Process process;
    try {
      process = await Process.start(
        command.first,
        arguments,
        workingDirectory: root,
        environment: TranslationPython.environment,
      );
    } on ProcessException catch (e) {
      throw StateError('$context\n无法启动 Python：$e');
    }
    final buffer = StringBuffer();
    Future<void> collect(Stream<List<int>> stream) async {
      await for (final chunk in stream.transform(
        const Utf8Decoder(allowMalformed: true),
      )) {
        buffer.write(chunk);
        onOutput?.call(chunk);
      }
    }

    final streams = Future.wait([
      collect(process.stdout),
      collect(process.stderr),
    ]);
    final code = await process.exitCode.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        process.kill();
        throw StateError('$context\n命令超时（120 秒）\n$buffer');
      },
    );
    await streams;
    final output = buffer.toString();
    onOutput?.call('\n退出码：$code\n');
    if (code != 0) throw StateError('$context\n退出码：$code\n$output');
    return output;
  }
}

const _snippetMaxChars = 8000;
const _snippetMaxLines = 120;
const _snippetFallbackRadius = 12;

List<int> _lineStartOffsets(String source, List<String> lines) {
  final starts = List<int>.filled(lines.length, 0);
  var offset = 0;
  for (var i = 0; i < lines.length; i++) {
    starts[i] = offset;
    offset += lines[i].length;
    if (offset < source.length && source.codeUnitAt(offset) == 10) offset++;
  }
  return starts;
}

int? _quotedKeyIndex(String line, String key, String? legacy) {
  for (final needle in [
    "'$key'",
    '"$key"',
    if (legacy != null && legacy.isNotEmpty) ...["'$legacy'", '"$legacy"'],
  ]) {
    final index = line.indexOf(needle);
    if (index >= 0) return index;
  }
  return null;
}

String _referenceSnippet(
  String source,
  List<String> lines,
  int lineIndex,
  int matchStart,
) {
  final code = _codeMask(source);
  final call = _enclosingConstructorCall(source, code, matchStart);
  if (call != null && call.trim().isNotEmpty) return _clipSnippet(call);
  final block = _enclosingBraceBlock(source, code, matchStart);
  if (block != null && block.trim().isNotEmpty) return _clipSnippet(block);
  final start = lineIndex > _snippetFallbackRadius
      ? lineIndex - _snippetFallbackRadius
      : 0;
  final end = lineIndex + _snippetFallbackRadius + 1 < lines.length
      ? lineIndex + _snippetFallbackRadius + 1
      : lines.length;
  return lines.sublist(start, end).join('\n');
}

String _clipSnippet(String text) {
  var out = text;
  final parts = const LineSplitter().convert(out);
  if (parts.length > _snippetMaxLines) {
    out = '${parts.take(_snippetMaxLines).join('\n')}\n…';
  }
  if (out.length > _snippetMaxChars) {
    out = '${out.substring(0, _snippetMaxChars)}\n…';
  }
  return out;
}

String? _enclosingConstructorCall(
  String source,
  List<bool> code,
  int matchStart,
) {
  for (var i = matchStart; i >= 0; i--) {
    if (!code[i] || source.codeUnitAt(i) != 0x28) continue; // (
    final close = _matchingDelimiter(source, code, i, 0x28, 0x29);
    if (close == null || close < matchStart) continue;
    final start = _widgetCallStart(source, code, i);
    if (start == null) continue;
    return source.substring(start, close + 1);
  }
  return null;
}

String? _enclosingBraceBlock(String source, List<bool> code, int matchStart) {
  for (var i = matchStart; i >= 0; i--) {
    if (!code[i] || source.codeUnitAt(i) != 0x7B) continue; // {
    final close = _matchingDelimiter(source, code, i, 0x7B, 0x7D);
    if (close == null || close < matchStart) continue;
    return source.substring(i, close + 1);
  }
  return null;
}

int? _matchingDelimiter(
  String source,
  List<bool> code,
  int open,
  int openUnit,
  int closeUnit,
) {
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (!code[i]) continue;
    final unit = source.codeUnitAt(i);
    if (unit == openUnit) {
      depth++;
    } else if (unit == closeUnit) {
      depth--;
      if (depth == 0) return i;
    }
  }
  return null;
}

int? _widgetCallStart(String source, List<bool> code, int openParen) {
  var i = openParen - 1;
  while (i >= 0 && _isSpaceUnit(source.codeUnitAt(i))) i--;
  if (i >= 0 && source.codeUnitAt(i) == 0x3E) {
    // >
    final afterGenerics = _skipTypeArgsBackward(source, code, i);
    if (afterGenerics == null) return null;
    i = afterGenerics;
    while (i >= 0 && _isSpaceUnit(source.codeUnitAt(i))) i--;
  }
  if (i < 0 || !_isIdentUnit(source.codeUnitAt(i))) return null;
  final nameEnd = i;
  while (i >= 0 && _isIdentUnit(source.codeUnitAt(i))) i--;
  final name = source.substring(i + 1, nameEnd + 1);
  if (!RegExp(r'^[A-Z][A-Za-z0-9_]*$').hasMatch(name)) return null;
  var start = i + 1;
  var j = i;
  while (j >= 0 && _isSpaceUnit(source.codeUnitAt(j))) j--;
  for (final keyword in ['const', 'new']) {
    final from = j - keyword.length + 1;
    if (from < 0) continue;
    if (source.substring(from, j + 1) != keyword) continue;
    if (from > 0 && _isIdentUnit(source.codeUnitAt(from - 1))) continue;
    start = from;
    break;
  }
  return start;
}

int? _skipTypeArgsBackward(String source, List<bool> code, int closeAngle) {
  var depth = 0;
  for (var i = closeAngle; i >= 0; i--) {
    if (!code[i]) continue;
    final unit = source.codeUnitAt(i);
    if (unit == 0x3E) {
      depth++;
    } else if (unit == 0x3C) {
      depth--;
      if (depth == 0) return i - 1;
    }
  }
  return null;
}

bool _isSpaceUnit(int unit) =>
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D;

bool _isIdentUnit(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A) ||
    (unit >= 0x30 && unit <= 0x39) ||
    unit == 0x5F;

/// Marks positions that are real code (not comments/strings).
List<bool> _codeMask(String source) {
  final mask = List<bool>.filled(source.length, true);
  var i = 0;
  while (i < source.length) {
    final unit = source.codeUnitAt(i);
    if (unit == 0x2F && i + 1 < source.length) {
      final next = source.codeUnitAt(i + 1);
      if (next == 0x2F) {
        while (i < source.length && source.codeUnitAt(i) != 0x0A) {
          mask[i++] = false;
        }
        continue;
      }
      if (next == 0x2A) {
        mask[i] = false;
        mask[i + 1] = false;
        i += 2;
        while (i < source.length) {
          mask[i] = false;
          if (source.codeUnitAt(i) == 0x2A &&
              i + 1 < source.length &&
              source.codeUnitAt(i + 1) == 0x2F) {
            mask[i + 1] = false;
            i += 2;
            break;
          }
          i++;
        }
        continue;
      }
    }
    final raw = unit == 0x72 &&
        i + 1 < source.length &&
        (source.codeUnitAt(i + 1) == 0x27 || source.codeUnitAt(i + 1) == 0x22);
    final quoteStart = raw ? i + 1 : i;
    if ((!raw && (unit == 0x27 || unit == 0x22)) || raw) {
      final quote = source.codeUnitAt(quoteStart);
      final triple = quoteStart + 2 < source.length &&
          source.codeUnitAt(quoteStart + 1) == quote &&
          source.codeUnitAt(quoteStart + 2) == quote;
      if (raw) mask[i] = false;
      final endQuote = triple ? quoteStart + 3 : quoteStart + 1;
      for (var k = i; k < endQuote && k < source.length; k++) {
        mask[k] = false;
      }
      i = endQuote;
      if (triple) {
        while (i < source.length) {
          mask[i] = false;
          if (i + 2 < source.length &&
              source.codeUnitAt(i) == quote &&
              source.codeUnitAt(i + 1) == quote &&
              source.codeUnitAt(i + 2) == quote) {
            mask[i + 1] = false;
            mask[i + 2] = false;
            i += 3;
            break;
          }
          i++;
        }
      } else {
        while (i < source.length) {
          mask[i] = false;
          if (!raw && source.codeUnitAt(i) == 0x5C) {
            if (i + 1 < source.length) mask[i + 1] = false;
            i += 2;
            continue;
          }
          if (source.codeUnitAt(i) == quote) {
            i++;
            break;
          }
          i++;
        }
      }
      continue;
    }
    i++;
  }
  return mask;
}
