import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

import '../net_tools/json_text.dart';
import 'note_store.dart';
import 'note_code.dart';

const noteStyle = TextStyle(
  fontSize: 14,
  height: 1.55,
  fontFamily: 'Menlo',
  fontFamilyFallback: ['Consolas', 'monospace'],
);

/// 扫描完整的最外层对象和数组，字符串中的括号和转义不参与配对。
/// 不尝试修复半截输入，也不把解析后的数值重新编码。
Iterable<TextRange> noteJsonRanges(String text) sync* {
  final stack = <int>[];
  var start = 0;
  bool quoted = false, escaped = false;
  for (int i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (quoted) {
      if (c == 10 || c == 13) {
        stack.clear();
        quoted = false;
        escaped = false;
      } else if (escaped) {
        escaped = false;
      } else if (c == 92) {
        escaped = true;
      } else if (c == 34) {
        quoted = false;
      }
      continue;
    }
    if (c == 123 || c == 91) {
      if (stack.isEmpty) start = i;
      stack.add(c == 123 ? 125 : 93);
    } else if (stack.isNotEmpty) {
      if (c == 34) {
        quoted = true;
        continue;
      }
      if (c != 125 && c != 93) continue;
      if (stack.removeLast() != c) {
        stack.clear();
        continue;
      }
      if (stack.isNotEmpty || (c == 93 && text.startsWith('(', i + 1))) {
        continue;
      }
      try {
        jsonDecode(text.substring(start, i + 1));
        yield TextRange(start: start, end: i + 1);
      } on FormatException {
        // 例如 [INFO] 或 Markdown 链接，按普通文本保留。
      }
    }
  }
}

String formatNote(String text) {
  int at = 0;
  final out = StringBuffer();
  for (final range in noteJsonRanges(text)) {
    out.write(text.substring(at, range.start));
    out.write(jsonTextSpan(range.textInside(text), false).toPlainText());
    at = range.end;
  }
  out.write(text.substring(at));
  return out.toString();
}

final _url = RegExp(
  r'''https?://[^\s<>"'`\uE000\uE001]+''',
  caseSensitive: false,
);
final _image = RegExp(r'!\[[^\]\n]*\]\(attachment:([0-9a-f]{64})\)');

TextSpan _links(String text, bool dark, [TextStyle? style]) {
  final spans = <TextSpan>[];
  int at = 0;
  for (final m in _url.allMatches(text)) {
    spans.add(TextSpan(text: text.substring(at, m.start)));
    spans.add(
      TextSpan(
        text: m[0],
        style: TextStyle(
          decoration: TextDecoration.underline,
          color: dark ? const Color(0xff80caff) : const Color(0xff075fb9),
        ),
      ),
    );
    at = m.end;
  }
  if (at == 0) return TextSpan(text: text, style: style);
  spans.add(TextSpan(text: text.substring(at)));
  return TextSpan(style: style, children: spans);
}

TextSpan _json(String raw, bool dark, {bool format = true}) {
  final colored = jsonTextSpan(raw, dark, format: format);
  return TextSpan(
    children: [
      for (final token in colored.children!.cast<TextSpan>())
        if (token.text!.contains('://'))
          _links(token.text!, dark, token.style)
        else
          token,
    ],
  );
}

class NoteEditorController extends TextEditingController {
  String? _language;
  bool plain = false;

  void configure(Note note) {
    plain = note.format == NoteFormat.plain;
    _language = note.format == NoteFormat.code ? note.language : null;
    _source = null;
    _runs = null;
  }

  String? _source;
  bool? _dark;
  List<TextSpan>? _runs;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (plain ||
        (withComposing &&
            value.isComposingRangeValid &&
            !value.composing.isCollapsed)) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: true,
      );
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    if (text != _source || dark != _dark) {
      if (_language case final language?) {
        _runs = [codeSpan(text, language, dark)];
        _source = text;
        _dark = dark;
        return TextSpan(style: style, children: _runs);
      }
      final runs = <TextSpan>[];
      int at = 0;
      for (final range in noteJsonRanges(text)) {
        runs.add(_links(text.substring(at, range.start), dark));
        runs.add(_json(range.textInside(text), dark, format: false));
        at = range.end;
      }
      runs.add(_links(text.substring(at), dark));
      _runs = runs;
      _source = text;
      _dark = dark;
    }
    return TextSpan(style: style, children: _runs);
  }
}

class NoteBlock {
  const NoteBlock.text(this.span) : image = null;
  const NoteBlock.image(this.image) : span = null;
  final TextSpan? span;
  final String? image;
}

/// 预览与导出共用同一组排版块。先保护 JSON，防止 Markdown 改写值中的星号和下划线。
List<NoteBlock> noteBlocks(
  String source, {
  required NoteFormat format,
  String language = 'auto',
  required bool dark,
}) {
  final blocks = <NoteBlock>[];
  final parts = <TextSpan>[];
  final fragments = <TextSpan>[];
  final base = noteStyle.copyWith(
    color: dark ? const Color(0xffe6e9ef) : const Color(0xff202631),
  );
  if (format == NoteFormat.code) {
    return [NoteBlock.text(codeSpan(source, language, dark, base: base))];
  }
  if (format == NoteFormat.plain) {
    return [NoteBlock.text(TextSpan(text: source, style: base))];
  }
  var marker = '\uE000';
  while (source.contains(marker)) {
    marker += '\uE000';
  }
  final pattern = RegExp('$marker(\\d+)\uE001');
  final encoded = StringBuffer();
  int at = 0;
  for (final range in noteJsonRanges(source)) {
    encoded.write(source.substring(at, range.start));
    encoded.write('$marker${fragments.length}\uE001');
    fragments.add(_json(range.textInside(source), dark));
    at = range.end;
  }
  encoded.write(source.substring(at));
  void flush() {
    if (parts.isEmpty) return;
    blocks.add(NoteBlock.text(TextSpan(style: base, children: List.of(parts))));
    parts.clear();
  }

  void add(String s, TextStyle style) {
    var last = 0;
    for (final match in pattern.allMatches(s)) {
      parts.add(_links(s.substring(last, match.start), dark, style));
      final index = int.tryParse(match[1]!);
      if (index != null && index < fragments.length) {
        parts.add(fragments[index]);
      } else {
        parts.add(TextSpan(text: match[0]));
      }
      last = match.end;
    }
    if (last < s.length) parts.add(_links(s.substring(last), dark, style));
  }

  void render(md.Node node, TextStyle style) {
    if (node is! md.Element) {
      add(node.textContent, style);
      return;
    }
    final tag = node.tag;
    final heading = RegExp(r'^h[1-6]$').hasMatch(tag);
    if (heading || tag == 'strong') {
      style = style.copyWith(
        fontWeight: FontWeight.bold,
        fontSize: heading ? 26.0 - 2 * int.parse(tag[1]) : null,
      );
    }
    if (tag == 'em') style = style.copyWith(fontStyle: FontStyle.italic);
    if (tag == 'del') {
      style = style.copyWith(decoration: TextDecoration.lineThrough);
    }
    if (tag == 'code') {
      style = style.copyWith(
        backgroundColor: dark ? Colors.white12 : Colors.black12,
      );
    }
    if (tag == 'a') {
      style = style.copyWith(
        decoration: TextDecoration.underline,
        color: dark ? Colors.lightBlueAccent : Colors.blue.shade800,
      );
    }
    if (tag == 'blockquote') add('│ ', style);
    if (tag == 'br') add('\n', style);
    if (tag == 'hr') add('────────', style);
    if (tag == 'img') add('[图片] ${node.attributes["src"] ?? ""}', style);
    final children = node.children ?? <md.Node>[];
    for (final (i, child) in children.indexed) {
      if (tag == 'ol' || tag == 'ul') {
        if (i > 0) add('\n', style);
        add(
          tag == 'ol'
              ? '${(int.tryParse(node.attributes['start'] ?? '') ?? 1) + i}. '
              : '• ',
          style,
        );
      }
      if (tag == 'tr' && i > 0) add('  │  ', style);
      render(child, style);
    }
    if (tag == 'tr') add('\n', style);
  }

  void text(String s) {
    if (s.isEmpty) return;
    if (format != NoteFormat.markdown) {
      add(s, base);
      flush();
      return;
    }
    final nodes = md.Document(
      encodeHtml: false,
      extensionSet: md.ExtensionSet.gitHubFlavored,
    ).parse(s);
    for (final node in nodes) {
      render(node, base);
      flush();
    }
  }

  final protected = encoded.toString();
  at = 0;
  for (final match in _image.allMatches(protected)) {
    text(protected.substring(at, match.start));
    blocks.add(NoteBlock.image(match[1]));
    at = match.end;
  }
  text(protected.substring(at));
  return blocks;
}
