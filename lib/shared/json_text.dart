import 'package:flutter/material.dart';

/// 使用原始词法片段保留数字精度、转义和字段顺序，着色不改变复制内容。
final _token = RegExp(r'"(?:\\.|[^"\\])*"|[^\s{}\[\],:"]+|[{}\[\],:]');
TextSpan jsonTextSpan(
  String raw,
  bool dark, {
  bool format = true,
  int? foldDepth,
}) {
  var previousEnd = 0;
  final spans = <TextSpan>[];
  final tokens = _token.allMatches(raw).iterator;
  var depth = 0;
  String? previous;
  if (!tokens.moveNext()) return TextSpan(text: raw);
  String? next = tokens.current[0];
  while (next != null) {
    var value = next;
    final gap = format ? '' : raw.substring(previousEnd, tokens.current.start);
    previousEnd = tokens.current.end;
    next = tokens.moveNext() ? tokens.current[0] : null;
    // 只跳过完整的容器，字符串中的括号和转义均由词法匹配处理。
    if (format &&
        depth == foldDepth &&
        (value == '{' || value == '[') &&
        next != '}' &&
        next != ']') {
      var nesting = 1;
      while (next != null && nesting > 0) {
        if (next == '{' || next == '[') nesting++;
        if (next == '}' || next == ']') nesting--;
        next = tokens.moveNext() ? tokens.current[0] : null;
      }
      value = value == '{' ? '{…}' : '[…]';
    }
    final opening = value == '{' || value == '[';
    final closing = value == '}' || value == ']';
    final empty = closing && (previous == '{' || previous == '[');
    if (closing) depth--;
    final newline =
        !empty &&
        (closing || previous == '{' || previous == '[' || previous == ',');
    final prefix = !format
        ? gap
        : newline
        ? '\n${"  " * depth.clamp(0, 32)}'
        : previous == ':'
        ? ' '
        : '';
    Color? color;
    if (value.startsWith('"')) {
      color = next == ':'
          ? (dark ? const Color(0xFF91C9FF) : const Color(0xFF1453A1))
          : (dark ? const Color(0xFF87E2AF) : const Color(0xFF086233));
    } else if (value == 'true' || value == 'false' || value == 'null') {
      color = dark ? const Color(0xFFDEB2FF) : const Color(0xFF7430A4);
    } else if (!opening && !closing && value != ',' && value != ':') {
      color = dark ? const Color(0xFFFFC081) : const Color(0xFF944009);
    }
    spans.add(
      TextSpan(
        text: '$prefix$value',
        style: color == null ? null : TextStyle(color: color),
      ),
    );
    if (opening) depth++;
    previous = value;
  }
  if (!format && previousEnd < raw.length) {
    spans.add(TextSpan(text: raw.substring(previousEnd)));
  }
  return TextSpan(children: spans);
}
