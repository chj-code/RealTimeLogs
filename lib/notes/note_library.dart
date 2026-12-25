part of 'note_store.dart';

String _sha(List<int> b) => sha256.convert(b).toString();
String _pack(Object data) {
  final body = jsonEncode(data);
  return jsonEncode({'payload': body, 'sha256': _sha(utf8.encode(body))});
}

Map<String, dynamic> _unpack(File file) {
  final map = jsonDecode(file.readAsStringSync());
  final body = map['payload'] as String;
  if (map['sha256'] != _sha(utf8.encode(body))) {
    throw const FormatException('清单校验失败');
  }
  return jsonDecode(body) as Map<String, dynamic>;
}

typedef NoteUsage = ({
  int notes,
  int assets,
  int history,
  int backups,
  int count,
});

extension NoteLibrary on NoteStore {
  Set<String> _ids() => root
      .listSync(followLinks: false)
      .whereType<File>()
      .map((f) => NoteStore._name.firstMatch(f.uri.pathSegments.last)?.group(1))
      .whereType<String>()
      .toSet();

  // Large bodies are cached as read-only summaries. Never pass a summary to save.
  Future<NoteList> catalog(String selected) => _run(
    () => _locked(() {
      final notes = <Note>[];
      var recovered = 0, unreadable = 0;
      for (final id in _ids()) {
        try {
          final stat = _file('$id.json').statSync();
          final lazy =
              stat.size > 128 * 1024 &&
              id != selected &&
              !_file('$id.tmp').existsSync();
          final meta = _file('catalog/$id.meta');
          final stamp =
              '${stat.modified.microsecondsSinceEpoch}/${stat.changed.microsecondsSinceEpoch}/${stat.size}';
          if (lazy && meta.existsSync()) {
            try {
              final data = _unpack(meta);
              if (data['stamp'] == stamp && data['id'] == id) {
                notes.add(
                  Note(
                    id: id,
                    excerpt: true,
                    text: data['text'],
                    title: data['title'],
                    language: data['language'],
                    modified: data['modified'],
                    revision: data['revision'],
                    format: NoteFormat.values.byName(data['format']),
                    pinned: data['pinned'],
                  ),
                );
                continue;
              }
            } catch (_) {
              /* Discard a corrupt cache, never the note. */
            }
          }
          final result = _latest(id);
          if (result == null) continue;
          final n = result.$1;
          if (!result.$2.path.endsWith('.json')) {
            recovered++;
            notes.add(n);
            continue;
          }
          if (!lazy || n.deleted || n.text.length <= 512) {
            notes.add(n);
            continue;
          }
          final excerpt = n.text.substring(0, 224);
          final short = Note(
            id: id,
            excerpt: true,
            text: excerpt,
            title: n.title,
            language: n.language,
            modified: n.modified,
            revision: n.revision,
            format: n.format,
            pinned: n.pinned,
          );
          notes.add(short);
          try {
            meta.parent.createSync(recursive: true);
            meta.writeAsStringSync(_pack({...short._fields, 'stamp': stamp}));
          } on FileSystemException {
            /* Reading is still possible on read-only disks. */
          }
        } on FormatException {
          unreadable++;
        }
      }
      notes.sort((a, b) => b.modified.compareTo(a.modified));
      return (notes: notes, recovered: recovered, unreadable: unreadable);
    }),
  );
  Future<Note> complete(Note n) {
    if (!n.excerpt) return Future.value(n);
    return _run(
      () => _locked(() {
        final full = _latest(n.id)?.$1;
        if (full == null ||
            full.revision != n.revision ||
            full.deleted != n.deleted) {
          throw StateError('笔记已变更，请刷新');
        }
        return full;
      }),
    );
  }

  Future<NoteUsage> usage() => _run(
    () => _locked(() {
      int notes = 0, assets = 0, history = 0, backups = 0, count = 0;
      for (final f
          in root
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()) {
        final name = f.uri.pathSegments.last;
        final parent = f.parent.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .last;
        if (parent == 'images') {
          assets += f.lengthSync();
          count++;
        } else if (parent == 'snapshots' || parent == 'objects') {
          backups += f.lengthSync();
        } else if (name.endsWith('.bak') ||
            NoteStore._snapshot.hasMatch(name)) {
          history += f.lengthSync();
        } else {
          notes += f.lengthSync();
        }
      }
      return (
        notes: notes,
        assets: assets,
        history: history,
        backups: backups,
        count: count,
      );
    }),
  );
  Directory get snapshots => Directory.fromUri(root.uri.resolve('snapshots/'));
  List<File> _manifests() {
    if (!snapshots.existsSync()) return [];
    return snapshots
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => f.path.endsWith('.notes'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
  }

  Future<List<String>> restorePoints() =>
      _run(() => _locked(() => _manifests().map((f) => f.path).toList()));

  /// All generations reference immutable content objects. The manifest is committed last.
  Future<String?> snapshotLibrary({
    Directory? destination,
    int intervalDays = 0,
  }) => _run(
    () => _locked(() {
      final now = DateTime.now();
      final last = _manifests().firstOrNull;
      if (destination == null &&
          intervalDays > 0 &&
          last != null &&
          now.difference(last.lastModifiedSync()).inDays < intervalDays) {
        return null;
      }
      final dir = destination == null
          ? snapshots
          : Directory.fromUri(
              destination.uri.resolve(
                'Notes-${now.microsecondsSinceEpoch}-${_id().substring(0, 6)}/',
              ),
            );
      final objects = Directory.fromUri(dir.uri.resolve('objects/'));
      objects.createSync(recursive: true);
      String put(List<int> bytes) {
        final key = _sha(bytes);
        final target = File.fromUri(objects.uri.resolve(key));
        if (!target.existsSync() || _sha(target.readAsBytesSync()) != key) {
          final temp = File('${target.path}.tmp');
          temp.writeAsBytesSync(bytes, flush: true);
          if (_sha(temp.readAsBytesSync()) != key) {
            throw const FormatException('备份写入校验失败');
          }
          temp.renameSync(target.path);
        }
        return key;
      }

      final notes = <String, List<String>>{}, assets = <String>{};
      String packNote(Note n) {
        assets.addAll(noteAssetPattern.allMatches(n.text).map((m) => m[1]!));
        return put(utf8.encode(n._encode()));
      }

      for (final id in _ids()) {
        final latest = _latest(id);
        if (latest == null) continue;
        final versions = [packNote(latest.$1)];
        for (final f in [_file('$id.bak'), ..._snapshots(id)]) {
          if (!f.existsSync() || f.path == latest.$2.path) continue;
          final v = Note._read(f, id);
          if (v.revision < latest.$1.revision) versions.add(packNote(v));
        }
        notes[id] = versions.toSet().toList();
      }
      for (final key in assets) {
        final file = image(key);
        if (!file.existsSync() || put(file.readAsBytesSync()) != key) {
          throw const FormatException('备份中断，存在缺失或损坏的附件');
        }
      }
      final settings = _settings();
      final target = File.fromUri(
        dir.uri.resolve('${now.microsecondsSinceEpoch}.notes'),
      );
      final temp = File('${target.path}.tmp');
      temp.writeAsStringSync(
        _pack({
          'type': 'console-library-1',
          'notes': notes,
          'metadata': {
            for (final key in [
              ...notes.keys,
              'folders',
              'templates',
              for (final id in notes.keys) 'marks-$id',
            ])
              if (settings.containsKey(key)) key: settings[key],
          },
        }),
        flush: true,
      );
      _unpack(temp);
      temp.renameSync(target.path);
      return target.path;
    }),
  );

  // Verify every referenced file before creating new IDs. No paths from a manifest are trusted.
  Future<int> restoreLibrary(File manifest) => _run(
    () => _locked(() {
      final data = _unpack(manifest);
      if (data['type'] != 'console-library-1') {
        throw const FormatException('不支持的备份格式');
      }
      final dir = Directory.fromUri(manifest.parent.uri.resolve('objects/'));
      if (FileSystemEntity.isLinkSync(dir.path)) {
        throw const FormatException('无效备份目录');
      }
      File checked(String key) {
        if (!NoteStore._attachment.hasMatch(key)) {
          throw const FormatException('备份对象编号无效');
        }
        final f = File.fromUri(dir.uri.resolve(key));
        if (FileSystemEntity.isLinkSync(f.path) ||
            !f.existsSync() ||
            _sha(f.readAsBytesSync()) != key) {
          throw const FormatException('备份文件缺失或已损坏');
        }
        return f;
      }

      final notes = Map<String, dynamic>.from(data['notes']);
      final meta = Map<String, dynamic>.from(data['metadata']);
      final assets = <String>{}, ids = <String, String>{};
      final settings = _settings(), patch = <String, dynamic>{};
      for (final entry in notes.entries) {
        if (!NoteStore._name.hasMatch('${entry.key}.json') ||
            entry.value is! List ||
            (entry.value as List).isEmpty) {
          throw const FormatException('笔记清单无效');
        }
        final id = _id();
        ids[entry.key] = id;
        for (final key in entry.value as List) {
          final n = Note._read(checked(key), entry.key);
          if (n.modified < 0 ||
              n.modified > 8640000000000000000 ||
              n.revision < 1) {
            throw const FormatException('日期或版本无效');
          }
          assets.addAll(noteAssetPattern.allMatches(n.text).map((m) => m[1]!));
        }
        final m = meta[entry.key];
        if (m is Map) {
          patch[id] = {
            for (final k in ['folder', 'icon'])
              if (m[k] is String) k: m[k],
            for (final k in ['color', 'visit', 'created'])
              if (m[k] is int) k: m[k],
            for (final k in ['star', 'archive'])
              if (m[k] is bool) k: m[k],
            if (m['tags'] is List)
              'tags': (m['tags'] as List).whereType<String>().toList(),
          };
        }
        if (meta['marks-${entry.key}'] is List) {
          patch['marks-$id'] = meta['marks-${entry.key}'];
        }
      }
      if (meta['folders'] is List) {
        patch['folders'] = {
          ...((settings['folders'] ?? []) as List).whereType<String>(),
          ...(meta['folders'] as List).whereType<String>(),
        }.toList();
      }
      if (meta['templates'] is Map) {
        patch['templates'] = {
          ...Map<String, String>.from(meta['templates']),
          ...Map<String, String>.from(settings['templates'] ?? {}),
        };
      }
      for (final key in assets) {
        checked(key);
      }
      for (final key in assets) {
        final dest = image(key);
        if (!dest.existsSync()) {
          dest.parent.createSync(recursive: true);
          final src = checked(key);
          final temp = File('${dest.path}.${_id()}.tmp');
          src.copySync(temp.path);
          if (_sha(temp.readAsBytesSync()) != key) {
            throw const FormatException('附件写入失败');
          }
          temp.renameSync(dest.path);
        } else if (_sha(dest.readAsBytesSync()) != key) {
          throw const FormatException('本地同名附件损坏，未覆盖');
        }
      }
      for (final entry in notes.entries) {
        final id = ids[entry.key]!;
        final versions = entry.value as List;
        for (final i in List.generate(versions.length, (i) => i).reversed) {
          final old = Note._read(checked(versions[i]), entry.key);
          final n = Note(
            id: id,
            title: old.title,
            text: old.text,
            format: old.format,
            language: old.language,
            pinned: old.pinned,
            deleted: old.deleted,
            revision: old.revision,
            modified: old.modified,
          );
          final dest = i == 0
              ? _file('$id.json')
              : i == 1
              ? _file('$id.bak')
              : _file('history/$id/${n.modified}.json');
          dest.parent.createSync(recursive: true);
          final temp = File('${dest.path}.importing');
          temp.writeAsStringSync(n._encode(), flush: true);
          Note._read(temp, id);
          temp.renameSync(dest.path);
        }
      }
      _saveSettings(patch);
      return ids.length;
    }),
  );
}
