import 'dart:math';

import 'replay_signer.dart';

/// 自定义变量：fixed 固定值；list 按请求序号轮换（逗号或换行分隔）；
/// increment 从 value（默认 1）开始每次请求加 1。
class ReplayVar {
  const ReplayVar({required this.name, this.mode = 'fixed', this.value = ''});

  final String name;
  final String mode;
  final String value;

  static ReplayVar fromJson(Map<dynamic, dynamic> json) => ReplayVar(
    name: json['name']?.toString().trim() ?? '',
    mode: json['mode']?.toString() ?? 'fixed',
    value: json['value']?.toString() ?? '',
  );

  String valueAt(int index) {
    switch (mode) {
      case 'list':
        final items = value
            .split(RegExp(r'[\n,]'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        return items.isEmpty ? '' : items[(index - 1) % items.length];
      case 'increment':
        return ((int.tryParse(value.trim()) ?? 1) + index - 1).toString();
      default:
        return value;
    }
  }
}

final _placeholder = RegExp(r'\{\{\s*(\$?[A-Za-z_][\w.-]*)((?:\s+[^\s}]+)*)\s*\}\}');
final _unsafeUrlChar = RegExp(r'[^\x21-\x7E]|["<>\\^`{|}]');

/// 渲染 `{{$timestamp}}`、`{{$uuid}}`、`{{name}}` 等占位符。
///
/// 同一次请求内 `$timestamp` / `$timestampMs` / `$iso` 取同一时刻；
/// `$uuid`、`$randomInt`、`$randomStr` 每处各自生成。
class ReplayTemplate {
  ReplayTemplate({
    List<ReplayVar> vars = const [],
    Random? random,
    DateTime Function()? clock,
  }) : _vars = {
         for (final v in vars)
           if (v.name.isNotEmpty) v.name: v,
       },
       _random = random ?? Random.secure(),
       _clock = clock ?? DateTime.now;

  final Map<String, ReplayVar> _vars;
  final Random _random;
  final DateTime Function() _clock;

  /// 渲染中遇到的未知占位符（原样保留）。
  final Set<String> unknown = {};

  static bool hasPlaceholder(String text) => _placeholder.hasMatch(text);

  /// 一次请求的渲染上下文，保证该请求内时间一致。
  ReplayRender at(int index) => ReplayRender._(this, index, _clock());
}

class ReplayRender {
  ReplayRender._(this._t, this.index, this.now);

  final ReplayTemplate _t;
  final int index;
  final DateTime now;

  String call(String input) {
    if (!input.contains('{{')) return input;
    return input.replaceAllMapped(_placeholder, (m) => _eval(m) ?? m[0]!);
  }

  /// 渲染 URL：路径里的空格、中文等做安全编码，`?` 之后按 Query 组件编码。
  String url(String input) {
    if (!input.contains('{{')) return input;
    final q = input.indexOf('?');
    return input.replaceAllMapped(_placeholder, (m) {
      final v = _eval(m);
      if (v == null) {
        return m[0]!.replaceAllMapped(
          _unsafeUrlChar,
          (c) => Uri.encodeComponent(c[0]!),
        );
      }
      if (q >= 0 && m.start > q) return Uri.encodeComponent(v);
      return v.replaceAllMapped(
        _unsafeUrlChar,
        (c) => Uri.encodeComponent(c[0]!),
      );
    });
  }

  String? _eval(Match m) {
    final name = m[1]!;
    final args = (m[2] ?? '').trim().split(RegExp(r'\s+'))
      ..removeWhere((s) => s.isEmpty);
    final v = _value(name, args);
    if (v == null) _t.unknown.add(name);
    return v;
  }

  String? _value(String name, List<String> args) {
    final r = _t._random;
    switch (name) {
      case r'$timestamp':
        return (now.millisecondsSinceEpoch ~/ 1000).toString();
      case r'$timestampMs':
        return now.millisecondsSinceEpoch.toString();
      case r'$iso':
        return now.toUtc().toIso8601String();
      case r'$uuid':
        return uuidV4(r);
      case r'$index':
        return index.toString();
      case r'$randomInt':
        var lo = args.isNotEmpty ? int.tryParse(args[0]) ?? 0 : 0;
        var hi = args.length > 1 ? int.tryParse(args[1]) ?? 1000 : 1000;
        if (hi < lo) (lo, hi) = (hi, lo);
        return (lo + r.nextInt(hi - lo + 1)).toString();
      case r'$randomStr':
        final n = (args.isNotEmpty ? int.tryParse(args[0]) ?? 8 : 8).clamp(
          1,
          256,
        );
        const chars =
            'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
        return String.fromCharCodes(
          List.generate(n, (_) => chars.codeUnitAt(r.nextInt(chars.length))),
        );
    }
    return _t._vars[name]?.valueAt(index);
  }
}
