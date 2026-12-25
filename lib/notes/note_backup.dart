import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'note_store.dart';

/// 只携带当前正文和正文引用的附件，不包含文件路径、本地 ID、历史或回收站。
Set<String> _references(String text) =>
    noteAssetPattern.allMatches(text).map((m) => m[1]!).toSet();

Future<Uint8List> exportNoteBackup(Note note, NoteStore store) =>
    Isolate.run(() {
      final body = jsonEncode({
        'title': note.title,
        'text': note.text,
        'format': note.format.name,
        'language': note.language,
        'pinned': note.pinned,
      });
      final images = <String, String>{};
      for (final key in _references(note.text)) {
        final file = store.image(key);
        if (!file.existsSync()) throw const FormatException('有图片缺失，请重新插入后备份');
        final bytes = file.readAsBytesSync();
        if (sha256.convert(bytes).toString() != key) {
          throw const FormatException('图片校验失败');
        }
        images[key] = base64Encode(bytes);
      }
      return utf8.encode(
        jsonEncode({
          'type': 'console-note',
          'version': 1,
          'body': body,
          'checksum': sha256.convert(utf8.encode(body)).toString(),
          'images': images,
        }),
      );
    });

(Note, Map<String, Uint8List>) _decode(Uint8List bytes) {
  try {
    final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    if (data['type'] != 'console-note' || data['version'] != 1) {
      throw const FormatException('请选择支持的笔记备份文件');
    }
    final body = data['body'] as String;
    if (sha256.convert(utf8.encode(body)).toString() != data['checksum']) {
      throw const FormatException('备份正文校验失败');
    }
    final fields = jsonDecode(body) as Map<String, dynamic>;
    final note = Note.blank().change(
      title: fields['title'] as String,
      text: fields['text'] as String,
      format:
          NoteFormat.values.asNameMap()[fields['format']] ??
          (throw const FormatException('不支持的笔记格式')),
      language: fields['language'] as String,
      pinned: fields['pinned'] as bool,
    );
    final images = data['images'] as Map<String, dynamic>;
    final required = _references(note.text);
    if (required.length != images.length ||
        !required.containsAll(images.keys)) {
      throw const FormatException('图片清单与正文不匹配');
    }
    final verified = <String, Uint8List>{};
    for (final key in required) {
      final image = base64Decode(images[key] as String);
      if (image.length > 24 * 1024 * 1024 ||
          sha256.convert(image).toString() != key) {
        throw const FormatException('备份图片校验失败');
      }
      verified[key] = image;
    }
    return (note, verified);
  } on TypeError {
    throw const FormatException('备份内容不完整或格式无效');
  }
}

Future<Note> importNoteBackup(Uint8List bytes, NoteStore store) async {
  final (note, images) = await Isolate.run(() => _decode(bytes));
  for (final image in images.values) {
    await store.addImage(image);
  }
  return note;
}
