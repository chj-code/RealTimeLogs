import 'package:flutter/material.dart';
import 'package:re_highlight/re_highlight.dart' as hl;
import 'package:re_highlight/styles/github.dart';
import 'package:re_highlight/styles/github-dark.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/csharp.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/languages/json.dart';

const codeLanguages = {
  'auto': '自动识别',
  'dart': 'Dart',
  'python': 'Python',
  'javascript': 'JavaScript',
  'typescript': 'TypeScript',
  'java': 'Java',
  'kotlin': 'Kotlin',
  'swift': 'Swift',
  'cpp': 'C++',
  'c': 'C',
  'csharp': 'C#',
  'go': 'Go',
  'rust': 'Rust',
  'bash': 'Shell',
  'sql': 'SQL',
  'xml': 'HTML / XML',
  'css': 'CSS',
  'yaml': 'YAML',
  'json': 'JSON',
};

final _highlighter = hl.Highlight()
  ..registerLanguages({
    'dart': langDart,
    'python': langPython,
    'javascript': langJavascript,
    'typescript': langTypescript,
    'java': langJava,
    'kotlin': langKotlin,
    'swift': langSwift,
    'cpp': langCpp,
    'c': langC,
    'csharp': langCsharp,
    'go': langGo,
    'rust': langRust,
    'bash': langBash,
    'sql': langSql,
    'xml': langXml,
    'css': langCss,
    'yaml': langYaml,
    'json': langJson,
  });

/// 用明显的结构判断语言，不在每次输入时遍历所有语法尝试全文解析。
String detectCode(String source) {
  final s = source.substring(0, source.length.clamp(0, 4096)).trimLeft();
  bool has(String pattern) => RegExp(pattern, multiLine: true).hasMatch(s);
  if (has(r'^#!.*\b(bash|zsh|sh)\b')) return 'bash';
  if (has(
    r"^import ['\x22]|^void main\(\)|\b(Widget build|extends StatelessWidget|extends StatefulWidget|Future<|final class)\b",
  )) {
    return 'dart';
  }
  if (has(
    r'^(\s*(@\w+|async )?def \w+\(|from \w+ import |import (os|sys|json)\b|print\(|if __name__|class .+:$)',
  )) {
    return 'python';
  }
  if (has(r'^\s*(fun |data class |val )')) return 'kotlin';
  if (has(
    r'^\s*(import (UIKit|Foundation|SwiftUI)|func (?!main)\w+\(|guard let )',
  )) {
    return 'swift';
  }
  if (has(r'^package \w+\s*$|^func main\(')) return 'go';
  if (has(r'^\s*(pub )?fn \w+|^use \w+::')) return 'rust';
  if (has(r'\bstd::|#include\s*<(iostream|vector|string|algorithm)>')) {
    return 'cpp';
  }
  if (has(r'#include\s*[<"]|\bprintf\(')) return 'c';
  if (has(r'^\s*using System|Console\.Write')) return 'csharp';
  if (has(r'^\s*(public (class|static)|import java\.)|System\.out\.')) {
    return 'java';
  }
  if (has(r'^(export )?(type \w+\s*=|interface )|\b(const|let)\s+\w+:')) {
    return 'typescript';
  }
  if (has(r'^(export )?(async )?(function |const |let |var )|console\.log\(')) {
    return 'javascript';
  }
  if (RegExp(
    r'^(SELECT|INSERT INTO|UPDATE|DELETE FROM|CREATE TABLE|WITH)\s',
    caseSensitive: false,
  ).hasMatch(s)) {
    return 'sql';
  }
  if (has(r'^<[a-zA-Z!?]')) return 'xml';
  if (has(r'^[\[{]')) return 'json';
  if (has(r'^[.#:@\w-][^{}\n]*\{\s*[\w-]+\s*:')) return 'css';
  if (has(r'^[\w.-]+:\s+')) return 'yaml';
  return 'dart';
}

TextSpan codeSpan(String text, String language, bool dark, {TextStyle? base}) {
  final plain = TextSpan(text: text, style: base);
  if (text.isEmpty || text.length > 150000) return plain;
  final lang = language == 'auto' ? detectCode(text) : language;
  if (!codeLanguages.containsKey(lang)) return plain;
  try {
    final renderer = hl.TextSpanRenderer(
      null,
      dark ? githubDarkTheme : githubTheme,
    );
    _highlighter.highlight(code: text, language: lang).render(renderer);
    final result = renderer.span;
    // 文本必须与输入逐字一致，否则 Flutter 的光标和 IME 偏移会失效。
    if (result == null || result.toPlainText() != text) return plain;
    return TextSpan(style: base, children: [result]);
  } catch (_) {
    return plain;
  }
}
