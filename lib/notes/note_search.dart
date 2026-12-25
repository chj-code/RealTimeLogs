import 'package:flutter/material.dart';

import 'note_store.dart';

/// 查找、列表筛选和替换共用字面量规则。仅记录偏移，避免高频匹配持有大量 Match。
class NoteSearch {
  NoteSearch(this.query, {this.caseSensitive = false})
    : pattern = RegExp(RegExp.escape(query), caseSensitive: caseSensitive);

  final String query;
  final bool caseSensitive;
  final RegExp pattern;
  final _positions = Expando<int>();

  int position(Note note) =>
      _positions[note] ??= query.isEmpty ? 0 : note.text.indexOf(pattern);

  bool matches(Note note) =>
      query.isEmpty || pattern.hasMatch(note.label) || position(note) >= 0;

  String snippet(Note note) {
    if (note.text.isEmpty) return '空白笔记';
    final match = position(note);
    final start = match > 10 ? match - 10 : 0;
    final end = (start + 120).clamp(0, note.text.length);
    final part = note.text
        .substring(start, end)
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .trimLeft();
    return start == 0 ? part : '…$part';
  }

  List<int> offsets(String text) => query.isEmpty
      ? const []
      : [for (final m in pattern.allMatches(text)) m.start];

  TextEditingValue replace(
    String text,
    List<int> hits,
    String replacement, {
    int? index,
  }) {
    final start = hits[index ?? 0];
    final next = index == null
        ? text.replaceAll(pattern, replacement)
        : text.replaceRange(start, start + query.length, replacement);
    return TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + replacement.length),
    );
  }
}

/// 只叠加背景色，保留 JSON、代码和网址的原有颜色和字形。
TextSpan highlightMatches(
  TextSpan source,
  List<int> offsets,
  int length,
  bool dark,
) {
  if (offsets.isEmpty) return source;
  final bg = TextStyle(
    backgroundColor: dark ? const Color(0xff63521c) : const Color(0xffffeb99),
  );
  var at = 0, i = 0;
  // 大量命中仍可逐项跳转，但不为每个字符额外创建一个 span。
  final limit = offsets.length.clamp(0, 500);
  TextSpan visit(TextSpan span) {
    if (i >= limit) return span;
    final text = span.text ?? '';
    final end = at + text.length;
    final parts = <TextSpan>[];
    var pos = at;
    while (i < limit && offsets[i] < end) {
      final start = offsets[i];
      final stop = start + length;
      if (pos < start) {
        parts.add(TextSpan(text: text.substring(pos - at, start - at)));
      }
      pos = stop.clamp(at, end);
      parts.add(
        TextSpan(
          text: text.substring((start - at).clamp(0, text.length), pos - at),
          style: bg,
        ),
      );
      if (stop > end) break;
      i++;
    }
    if (pos < end) parts.add(TextSpan(text: text.substring(pos - at)));
    at = end;
    if (span.children == null &&
        parts.length == 1 &&
        parts.single.style == null) {
      return span;
    }
    for (final child in span.children ?? const <InlineSpan>[]) {
      parts.add(visit(child as TextSpan));
    }
    return TextSpan(style: span.style, children: parts);
  }

  return visit(source);
}
