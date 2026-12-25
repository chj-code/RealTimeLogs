import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../core/app_support_paths.dart';

part 'note_library.dart';

final noteAssetPattern = RegExp(r'!?\[[^\]\n]*\]\(attachment:([0-9a-f]{64})\)');
final noteAttachmentPattern = RegExp(
  r'!\[[^\]\n]*\]\(attachment:([0-9a-f]{64})\)',
);

String _id() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

enum NoteFormat {
  smart('智能'),
  markdown('Markdown'),
  code('代码'),
  plain('纯文本 .txt');

  const NoteFormat(this.label);
  final String label;
}

class Note {
  const Note({
    required this.id,
    this.title = '',
    this.text = '',
    this.format = NoteFormat.smart,
    this.language = 'auto',
    this.pinned = false,
    this.deleted = false,
    this.excerpt = false,
    this.revision = 0,
    this.modified = 0,
  });
  factory Note.blank() => Note(id: _id());
  final String id, title, text, language;
  final NoteFormat format;
  final bool pinned, deleted, excerpt;
  final int revision, modified;

  String get label {
    if (title.trim().isNotEmpty) return title.trim();
    final first = text
        .substring(0, min(text.length, 160))
        .split('\n')
        .first
        .trim()
        .replaceFirst(RegExp(r'^#{1,6}\s+'), '');
    return first.isEmpty ? '未命名笔记' : first;
  }

  Note change({
    String? title,
    String? text,
    NoteFormat? format,
    String? language,
    bool? pinned,
    bool? deleted,
  }) => Note(
    id: id,
    revision: revision,
    excerpt: excerpt,
    modified: modified,
    title: title ?? this.title,
    text: text ?? this.text,
    format: format ?? this.format,
    language: language ?? this.language,
    pinned: pinned ?? this.pinned,
    deleted: deleted ?? this.deleted,
  );

  Note duplicate(String suffix) => Note.blank().change(
    title: '$label（$suffix）',
    text: text,
    format: format,
    language: language,
  );

  Map<String, Object> get _fields => {
    'version': 1,
    'id': id,
    'revision': revision,
    'modified': modified,
    'title': title,
    'text': text,
    'format': format.name,
    'language': language,
    'pinned': pinned,
    'deleted': deleted,
  };
  String _encode() {
    final data = _fields;
    return jsonEncode({
      ...data,
      'checksum': sha256.convert(utf8.encode(jsonEncode(data))).toString(),
    });
  }

  static Note _read(File file, String id) {
    final data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final check = data.remove('checksum');
    if (data['id'] != id ||
        data['version'] != 1 ||
        check != sha256.convert(utf8.encode(jsonEncode(data))).toString()) {
      throw const FormatException('笔记校验失败');
    }
    return Note(
      id: id,
      title: data['title'] as String,
      text: data['text'] as String,
      revision: data['revision'] as int,
      modified: data['modified'] as int,
      format:
          NoteFormat.values.asNameMap()[data['format']] ??
          (throw const FormatException('笔记格式无法识别')),
      language: data['language'] as String,
      pinned: data['pinned'] as bool,
      deleted: data['deleted'] as bool,
    );
  }
}

typedef NoteList = ({List<Note> notes, int recovered, int unreadable});

/// 每篇单独保存。磁盘操作在工作 isolate 中进行；独立窗口与主窗口使用同一文件锁。
class NoteStore {
  NoteStore([Directory? folder])
    : root = folder ?? AppSupportPaths.directory('notes');
  final Directory root;
  // 笔记目录、工作区偏好不改动任何笔记文件。独立窗口只合并本次变更的键。
  Map<String, dynamic> _settings() {
    for (final suffix in ['json', 'bak']) {
      final file = _file('workspace.$suffix');
      if (!file.existsSync()) continue;
      try {
        final data = jsonDecode(file.readAsStringSync());
        if (data is Map<String, dynamic>) return data;
      } on FormatException {
        continue;
      }
    }
    if (_file('workspace.json').existsSync() ||
        _file('workspace.bak').existsSync()) {
      throw const FormatException('工作区设置损坏，已保留原文件');
    }
    return {};
  }

  Future<Map<String, dynamic>> settings() => _run(() => _locked(_settings));
  Future<void> patchSettings(Map<String, dynamic> patch) {
    final frozen = jsonEncode(patch);
    return _run(
      () => _locked(() {
        _saveSettings(jsonDecode(frozen) as Map<String, dynamic>);
      }),
    );
  }

  void _saveSettings(Map<String, dynamic> patch) {
    final merged = _settings()..addAll(patch);
    final temp = _file('workspace.tmp'), main = _file('workspace.json');
    temp.writeAsStringSync(jsonEncode(merged), flush: true);
    if (main.existsSync()) {
      try {
        if (jsonDecode(main.readAsStringSync()) is Map) {
          main.renameSync(_file('workspace.bak').path);
        }
      } on FormatException {
        main.renameSync(
          _file('workspace.bad-${DateTime.now().microsecondsSinceEpoch}').path,
        );
      }
    }
    temp.renameSync(main.path);
  }

  static final _name = RegExp(r'^([0-9a-f]{32})\.(json|bak|tmp)$');
  static final _attachment = RegExp(r'^[0-9a-f]{64}$');
  File _file(String name) => File.fromUri(root.uri.resolve(name));

  // 同进程的文件锁在部分桌面系统上不能隔离并发写入。先在发起操作的
  // isolate 中按目录排队，再交给后台 isolate 持有跨进程锁。
  static final _queues = <String, Future<void>>{};
  Future<T> _run<T>(T Function() operation) {
    final key = root.absolute.uri.normalizePath().toString();
    final previous = _queues[key] ?? Future<void>.value();
    final result = previous.then((_) => Isolate.run(operation));
    final tail = result.then<void>((_) {}, onError: (Object _) {});
    _queues[key] = tail;
    tail.whenComplete(() {
      if (identical(_queues[key], tail)) _queues.remove(key);
    });
    return result;
  }

  T _locked<T>(T Function() operation) {
    root.createSync(recursive: true);
    final lock = _file('notes.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive, 0, 1);
      return operation();
    } finally {
      lock.closeSync();
    }
  }

  // 进程中断可能发生在写入临时文件、轮换备份或重命名之间。
  (Note, File)? _latest(String id) {
    (Note, File)? best;
    var present = false;
    for (final ext in ['json', 'tmp', 'bak']) {
      final file = _file('$id.$ext');
      if (!file.existsSync()) continue;
      present = true;
      try {
        final note = Note._read(file, id);
        if (best == null || note.revision > best.$1.revision) {
          best = (note, file);
        }
        if (ext == 'json' && !_file('$id.tmp').existsSync()) break;
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    if (present && best == null) throw const FormatException('笔记损坏，原文件已保留');
    return best;
  }

  Future<NoteList> load() => _run(
    () => _locked(() {
      final ids = root
          .listSync()
          .whereType<File>()
          .map((f) => _name.firstMatch(f.uri.pathSegments.last)?.group(1))
          .whereType<String>()
          .toSet();
      final notes = <Note>[];
      int recovered = 0, unreadable = 0;
      for (final id in ids) {
        try {
          final result = _latest(id);
          if (result == null) continue;
          if (!result.$2.path.endsWith('.json')) recovered++;
          notes.add(result.$1);
        } on FormatException {
          unreadable++;
        }
      }
      notes.sort((a, b) => b.modified.compareTo(a.modified));
      return (notes: notes, recovered: recovered, unreadable: unreadable);
    }),
  );

  Future<Note> save(Note draft) =>
      _run(() => _locked(() => _saveLocked(draft)));

  Future<Note> move(Note note) => _run(
    () => _locked(
      () => _saveLocked(note.change(deleted: !note.deleted), moving: true),
    ),
  );

  Future<Note> restoreVersion(Note current, Note version) => _run(
    () => _locked(() {
      if (current.id != version.id ||
          current.deleted ||
          version.revision >= current.revision) {
        throw const FormatException('无效的历史版本');
      }
      return _saveLocked(
        current.change(
          title: version.title,
          text: version.text,
          format: version.format,
          language: version.language,
        ),
        restoring: true,
      );
    }),
  );

  Note _saveLocked(Note draft, {bool restoring = false, bool moving = false}) {
    if (draft.excerpt) throw StateError('摘要不能用于写入');
    if (!_name.hasMatch('${draft.id}.json')) {
      throw const FormatException('笔记编号无效');
    }
    final current = _latest(draft.id);
    final conflict = (current?.$1.revision ?? 0) != draft.revision;
    if (moving) {
      if (conflict || current == null || current.$1.deleted == draft.deleted) {
        throw StateError('笔记已被其他窗口修改，请刷新后重试');
      }
      // 移入回收站会轮换 .bak，先将未采样的上一次编辑保留下来。
      final backup = _file('${draft.id}.bak');
      if (draft.deleted &&
          backup.existsSync() &&
          current.$2.path != backup.path) {
        Note? prior;
        try {
          prior = Note._read(backup, draft.id);
        } on FormatException {
          // 无法校验的旧备份不作为历史版本。
        } on TypeError {
          // 旧备份字段损坏。
        }
        if (prior != null &&
            prior.revision < draft.revision &&
            !_sameContent(prior, draft)) {
          _checkpoint(prior);
        }
      }
    }
    if (restoring) {
      if (conflict || current == null || current.$1.deleted) {
        throw StateError('笔记已变更，请刷新后再恢复');
      }
      // 在写入前归档现稿，失败时保持现稿不变。
      _checkpoint(current.$1);
    }
    final id = conflict ? _id() : draft.id;
    final updated = Note(
      id: id,
      title: conflict ? '${draft.label}（冲突副本）' : draft.title,
      text: draft.text,
      pinned: draft.pinned,
      format: draft.format,
      language: draft.language,
      deleted: !conflict && draft.deleted,
      revision: conflict ? 1 : draft.revision + 1,
      modified: max(DateTime.now().microsecondsSinceEpoch, draft.modified + 1),
    );
    final main = _file('$id.json'),
        temp = _file('$id.tmp'),
        backup = _file('$id.bak');
    if (!conflict && current?.$2.path == temp.path) {
      if (main.existsSync()) main.renameSync(backup.path);
      temp.renameSync(main.path);
    }
    temp.writeAsStringSync(updated._encode(), flush: true);
    Note._read(temp, id);
    if (main.existsSync()) {
      if (!conflict && current?.$2.path == backup.path) {
        main.renameSync(_file('$id.corrupt-${updated.modified}').path);
      } else {
        main.renameSync(backup.path);
      }
    }
    temp.renameSync(main.path);
    final cache = _file('catalog/$id.meta');
    try {
      if (cache.existsSync()) cache.deleteSync();
    } on FileSystemException {
      /* 还会核对文件时间和大小。 */
    }
    if (!conflict && current != null && !restoring) {
      try {
        _archive(current.$1, updated);
      } on FileSystemException {
        // 正文已经提交，历史快照失败时仍保留滚动备份。
      }
    }
    return updated;
  }

  int get _historyLimit {
    try {
      final limit = _settings()['historyLimit'];
      if (limit is int) return limit.clamp(10, 100);
    } on FormatException {
      return 100;
    }
    return 10;
  }

  static final _snapshot = RegExp(r'^\d+\.json$');

  List<File> _snapshots(String id) {
    final folder = Directory.fromUri(root.uri.resolve('history/$id/'));
    if (!folder.existsSync()) return [];
    return folder
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => _snapshot.hasMatch(f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => _timestamp(b).compareTo(_timestamp(a)));
  }

  int _timestamp(File file) =>
      int.tryParse(file.uri.pathSegments.last.split('.').first) ?? 0;

  bool _sameContent(Note a, Note b) =>
      a.text == b.text &&
      a.title == b.title &&
      a.format == b.format &&
      a.language == b.language;

  // 每次自动保存仍有 .bak。额外快照按时间间隔采样，避免每次停顿都复制大正文。
  void _archive(Note old, Note saved) {
    if (old.text.isEmpty && old.title.isEmpty) return;
    if (_sameContent(old, saved)) return;
    final files = _snapshots(old.id);
    if (files.isNotEmpty &&
        old.modified - _timestamp(files.first) <
            const Duration(minutes: 5).inMicroseconds) {
      return;
    }
    _checkpoint(old);
  }

  void _checkpoint(Note old) {
    final files = _snapshots(old.id);
    final dest = _file('history/${old.id}/${old.modified}.json');
    if (dest.existsSync()) return;
    dest.parent.createSync(recursive: true);
    final temp = _file('history/${old.id}/pending.tmp');
    temp.writeAsStringSync(old._encode(), flush: true);
    temp.renameSync(dest.path);
    for (final file in files.skip(_historyLimit - 1)) {
      file.deleteSync();
    }
  }

  Future<List<Note>> history(Note note) => _run(
    () => _locked(() {
      final id = note.id;
      if (!_name.hasMatch('$id.json')) throw const FormatException('笔记编号无效');
      final revisions = <int, Note>{};
      for (final file in [
        _file('$id.bak'),
        ..._snapshots(id).take(_historyLimit),
      ]) {
        if (!file.existsSync()) continue;
        try {
          final saved = Note._read(file, id);
          if (saved.revision < note.revision && !_sameContent(saved, note)) {
            revisions[saved.revision] = saved;
          }
        } on FormatException {
          continue;
        } on TypeError {
          continue;
        }
      }
      return revisions.values.toList()
        ..sort((a, b) => b.revision.compareTo(a.revision));
    }),
  );

  /// 只删除确认时列出的版本。先验证整批，再按历史、备用文件、最后有效正文的顺序移除。
  Future<void> purge(List<Note> targets) => _run(
    () => _locked(() {
      final files = <File>[];
      final folders = <Directory>[];
      final ids = <String>{};
      final images = <String>{};
      final history = Directory(_file('history').path);
      if (FileSystemEntity.isLinkSync(history.path)) {
        throw const FormatException('历史目录无效，已取消删除');
      }
      for (final target in targets) {
        final id = target.id;
        if (!_name.hasMatch('$id.json') || !target.deleted || !ids.add(id)) {
          throw const FormatException('只能删除回收站中的笔记');
        }
        final current = _latest(id);
        if (current == null ||
            !current.$1.deleted ||
            current.$1.revision != target.revision) {
          throw StateError('回收站内容已变更，请刷新后重试');
        }
        final folder = Directory(_file('history/$id').path);
        if (FileSystemEntity.isLinkSync(folder.path)) {
          throw const FormatException('历史目录无效，已取消删除');
        }
        if (folder.existsSync()) {
          folders.add(folder);
          files.addAll(_snapshots(id));
          files.add(_file('history/$id/pending.tmp'));
        }
        for (final ext in ['json', 'tmp', 'bak']) {
          final file = _file('$id.$ext');
          if (file.path != current.$2.path) files.add(file);
        }
        files.add(current.$2);
      }
      for (final file in root.listSync(followLinks: false).whereType<File>()) {
        final id = _corrupt.firstMatch(file.uri.pathSegments.last)?.group(1);
        if (id != null && ids.contains(id)) files.add(file);
      }
      for (final file in files) {
        if (!file.existsSync()) continue;
        try {
          for (final match in noteAssetPattern.allMatches(
            file.readAsStringSync(),
          )) {
            images.add(match.group(1)!);
          }
        } on FormatException {
          // 已损坏的旧文件可能无法解码，不推断其中的图片引用。
        }
        file.deleteSync();
      }
      for (final folder in folders) {
        if (folder.listSync(followLinks: false).isEmpty) folder.deleteSync();
      }
      _removeUnusedImages(images);
    }),
  );

  static final _corrupt = RegExp(r'^([0-9a-f]{32})\.corrupt-\d+$');

  // 图片按内容共享。仅考虑被删除版本引用过的图片，保留其他笔记、备份和历史使用的图片。
  void _removeUnusedImages(Set<String> keys) {
    if (keys.isEmpty) return;
    try {
      for (final entry in root.listSync(recursive: true, followLinks: false)) {
        if (entry is Link) return;
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (_corrupt.hasMatch(name)) return;
        if (!_name.hasMatch(name) &&
            !_snapshot.hasMatch(name) &&
            name != 'pending.tmp') {
          continue;
        }
        for (final match in noteAssetPattern.allMatches(
          entry.readAsStringSync(),
        )) {
          keys.remove(match.group(1));
        }
        if (keys.isEmpty) return;
      }
      for (final key in keys) {
        final file = image(key);
        if (file.existsSync()) file.deleteSync();
      }
    } on FormatException {
      // 存在不可读的笔记时保留共享图片。
    } on FileSystemException {
      // 正文已删除，不因共享缓存无法清理而将删除报告为失败。
    }
  }

  File image(String key) {
    if (!_attachment.hasMatch(key)) throw const FormatException('图片编号无效');
    return _file('images/$key');
  }

  Future<String> addImage(List<int> bytes) => _run(
    () => _locked(() {
      final key = sha256.convert(bytes).toString();
      final dest = image(key);
      dest.parent.createSync(recursive: true);
      if (!dest.existsSync() ||
          sha256.convert(dest.readAsBytesSync()).toString() != key) {
        final temp = File('${dest.path}.${_id()}.tmp');
        temp.writeAsBytesSync(bytes, flush: true);
        temp.renameSync(dest.path);
      }
      return key;
    }),
  );
}
