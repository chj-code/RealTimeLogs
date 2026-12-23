import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../app_support_paths.dart';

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
    this.revision = 0,
    this.modified = 0,
  });
  factory Note.blank() => Note(id: _id());
  final String id, title, text, language;
  final NoteFormat format;
  final bool pinned, deleted;
  final int revision, modified;

  String get label => title.trim().isEmpty ? '未命名笔记' : title.trim();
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
    modified: modified,
    title: title ?? this.title,
    text: text ?? this.text,
    format: format ?? this.format,
    language: language ?? this.language,
    pinned: pinned ?? this.pinned,
    deleted: deleted ?? this.deleted,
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
    'markdown': format == NoteFormat.markdown,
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

  static NoteFormat _readFormat(Map<String, dynamic> data) {
    // 旧版只有 Markdown 开关，关闭时采用原来的智能格式。
    if (!data.containsKey('format')) {
      return data['markdown'] as bool ? NoteFormat.markdown : NoteFormat.smart;
    }
    return NoteFormat.values.asNameMap()[data['format']] ??
        (throw const FormatException('笔记格式无法识别'));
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
      format: _readFormat(data),
      language: data['language'] as String? ?? 'auto',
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
  static final _name = RegExp(r'^([0-9a-f]{32})\.(json|bak|tmp)$');
  static final _attachment = RegExp(r'^[0-9a-f]{64}$');
  File _file(String name) => File.fromUri(root.uri.resolve(name));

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

  Future<NoteList> load() => Isolate.run(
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

  Future<Note> save(Note draft) => Isolate.run(
    () => _locked(() {
      if (!_name.hasMatch('${draft.id}.json')) {
        throw const FormatException('笔记编号无效');
      }
      final current = _latest(draft.id);
      final conflict = (current?.$1.revision ?? 0) != draft.revision;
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
        modified: DateTime.now().microsecondsSinceEpoch,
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
      return updated;
    }),
  );

  File image(String key) {
    if (!_attachment.hasMatch(key)) throw const FormatException('图片编号无效');
    return _file('images/$key');
  }

  Future<String> addImage(List<int> bytes) => Isolate.run(() {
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
  });
}
