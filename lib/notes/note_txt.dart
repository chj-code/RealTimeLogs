import 'dart:convert';
import 'dart:typed_data';

import 'note_store.dart';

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

String txtFileName(Note note) {
  var name = note.label
      .replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_')
      .replaceFirst(RegExp(r'\.txt$', caseSensitive: false), '')
      .trim();
  name = String.fromCharCodes(name.runes.take(60));
  if (name.isEmpty) name = '笔记';
  if (RegExp(
    r'^(con|nul|prn|aux|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  ).hasMatch(name)) {
    name = '_$name';
  }
  return '$name.txt';
}
