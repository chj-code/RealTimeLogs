import 'dart:convert';
import 'dart:typed_data';

import 'note_store.dart';

const noteCodeFiles = {
  'dart': 'dart',
  'py': 'python',
  'js': 'javascript',
  'ts': 'typescript',
  'java': 'java',
  'kt': 'kotlin',
  'swift': 'swift',
  'cpp': 'cpp',
  'c': 'c',
  'cs': 'csharp',
  'go': 'go',
  'rs': 'rust',
  'sh': 'bash',
  'sql': 'sql',
  'xml': 'xml',
  'html': 'xml',
  'css': 'css',
  'yaml': 'yaml',
  'yml': 'yaml',
  'json': 'json',
};
final noteDocumentTypes = [
  'md',
  'markdown',
  'txt',
  'log',
  ...noteCodeFiles.keys,
];

Note importDocument(String name, Uint8List bytes) {
  final plain = importTxt(name, bytes);
  final index = name.lastIndexOf('.');
  if (index < 0) return plain;
  final ext = name.substring(index + 1).toLowerCase();
  final title = name.substring(0, index);
  if (ext == 'md' || ext == 'markdown') {
    return plain.change(title: title, format: NoteFormat.markdown);
  }
  final language = noteCodeFiles[ext];
  if (language == null) return plain;
  return plain.change(
    title: title,
    format: NoteFormat.code,
    language: language,
  );
}

String documentExtension(Note note) => switch (note.format) {
  NoteFormat.markdown => 'md',
  NoteFormat.code =>
    noteCodeFiles.keys
            .where((e) => noteCodeFiles[e] == note.language)
            .firstOrNull ??
        'txt',
  _ => 'txt',
};

/// 导入为独立笔记，不保存外部文件路径。无法确定编码时拒绝替换无效字符。
Note importTxt(String name, Uint8List bytes) {
  final title = name.replaceFirst(RegExp(r'\.txt$', caseSensitive: false), '');
  final data = ByteData.sublistView(bytes);
  final bom = bytes.length >= 2 ? data.getUint16(0) : null;
  String text;
  if (bom == 0xfffe || bom == 0xfeff) {
    if (bytes.length.isOdd) throw const FormatException('UTF-16 文件不完整');
    final order = bom == 0xfffe ? Endian.little : Endian.big;
    text = String.fromCharCodes([
      for (int i = 2; i < bytes.length; i += 2) data.getUint16(i, order),
    ]);
    if (utf8.decode(utf8.encode(text)) != text) {
      throw const FormatException('UTF-16 文件中有无效字符');
    }
  } else {
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('无法识别编码，请使用 UTF-8 或带 BOM 的 UTF-16 文本');
    }
  }
  return Note.blank().change(
    title: title,
    text: text,
    format: NoteFormat.plain,
  );
}

String txtFileName(Note note) => noteFileName(note, 'txt');

String noteFileName(Note note, String extension) {
  var name = note.label
      .replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_')
      .trim()
      .replaceFirst(
        RegExp(r'\.' + RegExp.escape(extension) + r'$', caseSensitive: false),
        '',
      );
  name = String.fromCharCodes(name.runes.take(60));
  if (name.isEmpty) name = '笔记';
  if (RegExp(
    r'^(con|nul|prn|aux|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(name)) {
    name = '_$name';
  }
  return '$name.$extension';
}
