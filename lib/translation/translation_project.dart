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

  Future<TranslationSnapshot> load() => TranslationTransaction.run(root, _load);

  Future<TranslationSnapshot> _load() async {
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
        final accessorLines = <int>{};
        var offset = 0, line = 0;
        for (final match in accessor.allMatches(source)) {
          while (offset < match.start) {
            if (source.codeUnitAt(offset) == 10) line++;
            offset++;
          }
          accessorLines.add(line);
        }
        for (var i = 0; i < lines.length; i++) {
          if (accessorLines.contains(i) ||
              lines[i].contains("'$key'") ||
              lines[i].contains('"$key"') ||
              (legacy != null &&
                  legacy.isNotEmpty &&
                  (lines[i].contains("'$legacy'") ||
                      lines[i].contains('"$legacy"')))) {
            result.add({
              'file': entity.path.substring(root.length + 1),
              'line': i + 1,
              'code': lines
                  .sublist(
                    i > 1 ? i - 2 : 0,
                    i + 3 < lines.length ? i + 3 : lines.length,
                  )
                  .join('\n'),
            });
            if (result.length >= 200) return result;
          }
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
