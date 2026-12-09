import 'package:flutter/material.dart';
import 'translation_project.dart';

/// Both submission confirmation and host review use the same readable field diff.
Future<List<String>?> showTranslationChanges(
  BuildContext context, {
  required String title,
  required TranslationSnapshot before,
  required TranslationSnapshot after,
  required List<String> keys,
  required String confirm,
  bool selectable = false,
  Map<String, String> blocked = const {},
  bool allowReject = false,
  TranslationSnapshot? original,
  Set<String> conflicts = const {},
}) {
  final selected = keys
      .where((key) => !blocked.containsKey(key) && !conflicts.contains(key))
      .toSet();
  String display(Object? value) {
    if (value == null) return '—';
    if (value is Map) {
      return value.entries
          .map((e) => '${e.key}：${display(e.value)}')
          .join('\n');
    }
    if (value is List) return value.map(display).join('、');
    return switch (value) {
      'needs_review' => '待审核',
      'approved' => '已审核',
      'translated' => '已翻译',
      'untranslated' => '未翻译',
      '' => '（空文本）',
      _ => '$value',
    };
  }

  return showDialog<List<String>>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        final colors = Theme.of(context).colorScheme;
        Widget column(String label, Object? value, Color color, bool changed) =>
            Expanded(
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: changed
                      ? color.withValues(alpha: .13)
                      : colors.surfaceContainerHighest,
                  border: Border.all(
                    color: changed
                        ? color.withValues(alpha: .65)
                        : colors.outlineVariant,
                  ),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: changed ? color : colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SelectableText(
                      display(value),
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.45,
                        color: colors.onSurface,
                        fontWeight: changed
                            ? FontWeight.w600
                            : FontWeight.normal,
                      ),
                    ),
                  ],
                ),
              ),
            );
        Widget? fieldComparison(String key, MapEntry<String, String> field) {
          final previous = field.key == 'review'
              ? before.reviews[key]
              : before.entries[key]?[field.key];
          final current = field.key == 'review'
              ? after.reviews[key]
              : after.entries[key]?[field.key];
          final changed = display(previous) != display(current);
          if (!changed && field.key != 'zh' && field.key != 'en') return null;
          return Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      field.value,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      changed ? '已修改' : '未改动',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: changed
                            ? FontWeight.w600
                            : FontWeight.normal,
                        color: changed
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    column(
                      original == null ? '修改前' : '主端当前',
                      previous,
                      colors.error,
                      changed,
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 12,
                      ),
                      child: Icon(Icons.arrow_forward_rounded, size: 18),
                    ),
                    if (original != null) ...[
                      column(
                        '提交基线',
                        field.key == 'review'
                            ? original.reviews[key]
                            : original.entries[key]?[field.key],
                        colors.secondary,
                        false,
                      ),
                      const SizedBox(width: 8),
                    ],
                    column('修改后', current, colors.primary, changed),
                  ],
                ),
              ],
            ),
          );
        }

        return AlertDialog(
          title: Text('$title · ${keys.length} 项'),
          content: SizedBox(
            width: 820,
            height: 480,
            child: ListView(
              children: [
                const Text('仅修改翻译内容，删除条目不会改动代码引用。'),
                for (final key in keys) ...[
                  const Divider(height: 24),
                  Row(
                    children: [
                      if (selectable)
                        Checkbox(
                          value: selected.contains(key),
                          onChanged: blocked.containsKey(key)
                              ? null
                              : (value) => update(() {
                                  value == true
                                      ? selected.add(key)
                                      : selected.remove(key);
                                }),
                        ),
                      Expanded(
                        child: SelectableText(
                          key,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        !before.entries.containsKey(key)
                            ? '新增'
                            : !after.entries.containsKey(key)
                            ? '删除'
                            : '修改',
                      ),
                    ],
                  ),
                  if (conflicts.contains(key))
                    Text(
                      '主端已修改同一条目。默认不合并，勾选表示确认采用提交内容。',
                      style: TextStyle(color: colors.error),
                    ),
                  if (blocked.containsKey(key))
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        '无法合并：${blocked[key]}',
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  for (final field in {
                    'zh': '中文',
                    'en': '英文',
                    'description': '说明',
                    'parameters': '参数说明',
                    'legacyKey': '旧 Key',
                    'legacyAliases': '兼容别名',
                    'legacyParameters': '兼容参数',
                    'optionalParameters': '语言可省略参数',
                    'allowEmptyEnglish': '英文允许刻意留空',
                    'pluralOf': '关联单数',
                    'review': '审核状态',
                  }.entries)
                    ?fieldComparison(key, field),
                ],
              ],
            ),
          ),
          actions: [
            if (allowReject)
              TextButton(
                onPressed: () => Navigator.pop(context, <String>[]),
                child: const Text('拒绝本次提交'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(context, selected.toList()),
              child: Text(confirm),
            ),
          ],
        );
      },
    ),
  );
}
