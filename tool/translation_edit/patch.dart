import 'dart:convert';
import 'dart:io';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

String literal(List<dynamic> segments) {
  final result = StringBuffer('"');
  for (final item in segments) {
    final part = item as Map;
    if (part['text'] is String) {
      final encoded = jsonEncode(part['text']);
      result.write(
        encoded.substring(1, encoded.length - 1).replaceAll(r'$', r'\$'),
      );
    } else if (part['parameter'] is String &&
        RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(part['parameter'])) {
      result.write('\${${part['parameter']}}');
    } else {
      throw FormatException('无效的文本片段');
    }
  }
  return '${result.toString()}"';
}

Future<void> main() async {
  try {
    final input =
        jsonDecode(await stdin.transform(utf8.decoder).join()) as List;
    final output = <String, String>{};
    for (final group in input) {
      final content = group['content'] as String;
      final parsed = parseString(content: content, throwIfDiagnostics: false);
      if (parsed.errors.isNotEmpty) throw FormatException('源文件存在语法错误');
      final patches = <({int start, int end, String text})>[];
      for (final edit in group['edits']) {
        final key = edit['key'] as String?;
        final expectedName = key?.split('.').last;
        var methods = parsed.unit.declarations
            .whereType<ClassDeclaration>()
            .expand((c) => c.members.whereType<MethodDeclaration>())
            .where(
              (m) =>
                  parsed.lineInfo.getLocation(m.offset).lineNumber ==
                  edit['line'],
            )
            .toList();
        String methodName(MethodDeclaration m) => '${m.name}';
        if (expectedName != null &&
            (methods.length != 1 || methodName(methods.single) != expectedName)) {
          // Line numbers from a stale baseline can drift; fall back to method name.
          methods = parsed.unit.declarations
              .whereType<ClassDeclaration>()
              .expand((c) => c.members.whereType<MethodDeclaration>())
              .where((m) => methodName(m) == expectedName)
              .toList();
        }
        if (methods.length != 1) {
          throw FormatException(
            expectedName == null
                ? '无法唯一定位翻译方法'
                : '无法唯一定位翻译方法：$expectedName（行号或方法名不匹配）',
          );
        }
        if (expectedName != null && methodName(methods.single) != expectedName) {
          throw FormatException('翻译方法名与 key 不匹配：$expectedName');
        }
        final body = methods.single.body;
        Expression? expression;
        if (body is ExpressionFunctionBody) expression = body.expression;
        if (body is BlockFunctionBody &&
            body.block.statements.length == 1 &&
            body.block.statements.single is ReturnStatement) {
          expression =
              (body.block.statements.single as ReturnStatement).expression;
        }
        if (expression is! MethodInvocation ||
            expression.target?.toSource() != 'L10n') {
          throw FormatException('不支持的翻译表达式');
        }
        final args = expression.argumentList.arguments;
        final plural = expression.methodName.name == 'plural';
        if (![
          'plural',
          'resolve',
          '_debugResolve',
        ].contains(expression.methodName.name))
          throw FormatException('不支持的翻译入口');
        final fields = <String, Expression>{};
        if (plural) {
          for (final arg in args.whereType<NamedExpression>()) {
            if (['zh', 'one', 'other'].contains(arg.name.label.name))
              fields[arg.name.label.name] = arg.expression;
          }
        } else {
          final positional = args.where((a) => a is! NamedExpression).toList();
          if (positional.length != 2) throw FormatException('不支持的参数结构');
          fields.addAll({'zh': positional[0], 'en': positional[1]});
        }
        final templates = edit['templates'] as Map;
        if (fields.length != templates.length) throw FormatException('翻译字段不匹配');
        for (final field in fields.entries) {
          patches.add((
            start: field.value.offset,
            end: field.value.end,
            text: literal(templates[field.key] as List),
          ));
        }
      }
      patches.sort((a, b) => b.start.compareTo(a.start));
      var next = content;
      var boundary = content.length;
      for (final patch in patches) {
        if (patch.end > boundary) throw FormatException('重叠修改');
        next = next.replaceRange(patch.start, patch.end, patch.text);
        boundary = patch.start;
      }
      if (parseString(
        content: next,
        throwIfDiagnostics: false,
      ).errors.isNotEmpty)
        throw FormatException('修改后语法校验失败');
      output[group['file']] = next;
    }
    stdout.write(jsonEncode(output));
  } catch (error) {
    stderr.write(error);
    exitCode = 1;
  }
}
