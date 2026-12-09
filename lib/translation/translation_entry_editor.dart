import 'dart:convert';
import 'package:flutter/material.dart';

Color translationLanguageColor(BuildContext context, bool english) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return english
      ? (dark ? const Color(0xFF9DB7D4) : const Color(0xFF466787))
      : (dark ? const Color(0xFFD5DCE5) : const Color(0xFF344054));
}

/// 表单先保留输入；应用时由父层校验整个翻译快照。
class TranslationEntryEditor extends StatefulWidget {
  const TranslationEntryEditor({
    super.key,
    required this.id,
    required this.entry,
    required this.status,
    required this.editable,
    required this.busy,
    required this.onApply,
    required this.onDirty,
  });
  final String id;
  final Map<String, dynamic> entry;
  final String status;
  final bool editable, busy;
  final void Function(Map<String, dynamic> entry, String status) onApply;
  final VoidCallback onDirty;
  @override
  State<TranslationEntryEditor> createState() => TranslationEntryEditorState();
}

class TranslationEntryEditorState extends State<TranslationEntryEditor> {
  final zh = TextEditingController(),
      en = TextEditingController(),
      description = TextEditingController(),
      parameters = TextEditingController();
  String status = 'needs_review';
  String? error;
  bool changed = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TranslationEntryEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id ||
        (!changed &&
            (oldWidget.entry != widget.entry ||
                oldWidget.status != widget.status))) {
      _load();
    }
  }

  void _load() {
    zh.text = widget.entry['zh'] ?? '';
    en.text = widget.entry['en'] ?? '';
    description.text = widget.entry['description'] ?? '';
    parameters.text = const JsonEncoder.withIndent(
      '  ',
    ).convert(widget.entry['parameters'] ?? {});
    status = widget.status;
    changed = false;
    error = null;
  }

  void _change(String _) {
    changed = true;
    widget.onDirty();
  }

  bool apply() {
    if (!changed) return true;
    try {
      final value = Map<String, dynamic>.from(widget.entry);
      if (widget.editable) {
        value.addAll({
          'zh': zh.text,
          'en': en.text,
          'description': description.text,
        });
        final ps = jsonDecode(parameters.text);
        if (ps is! Map) throw const FormatException('参数必须为 JSON 对象');
        if (ps.isEmpty) {
          value.remove('parameters');
        } else {
          value['parameters'] = ps;
        }
      }
      widget.onApply(value, status);
      setState(() {
        changed = false;
        error = null;
      });
      return true;
    } catch (e) {
      setState(() => error = '$e');
      return false;
    }
  }

  @override
  void dispose() {
    zh.dispose();
    en.dispose();
    description.dispose();
    parameters.dispose();
    super.dispose();
  }

  Widget field(
    String label,
    TextEditingController controller, {
    Color? color,
    int lines = 2,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 84,
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: TextField(
            key: ValueKey(label),
            controller: controller,
            readOnly: !widget.editable || widget.busy,
            minLines: 1,
            maxLines: null,
            onChanged: _change,
            style: TextStyle(fontSize: 13, height: 1.5, color: color),
            decoration: InputDecoration(
              isDense: true,
              filled: false,
              contentPadding: const EdgeInsets.symmetric(
                vertical: 8,
                horizontal: 6,
              ),
              border: const UnderlineInputBorder(),
              enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 14,
      children: [
        field(
          '中文 · ZH（必填）',
          zh,
          color: translationLanguageColor(context, false),
        ),
        field(
          '英文 · EN（允许为空）',
          en,
          color: translationLanguageColor(context, true),
        ),
        field('场景描述', description, lines: 1),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('参数定义', style: TextStyle(fontSize: 12)),
          children: [field('参数 JSON', parameters)],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 84,
              child: Text(
                '审核状态',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: RadioGroup<String>(
                groupValue: status,
                onChanged: (value) {
                  if (widget.busy || value == null) return;
                  setState(() => status = value);
                  _change('');
                },
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children:
                      const {
                            'needs_review': '待审核',
                            'translated': '已翻译',
                            'approved': '已审核',
                            'untranslated': '未翻译',
                          }.entries
                          .map(
                            (e) => InkWell(
                              onTap: widget.busy
                                  ? null
                                  : () {
                                      setState(() => status = e.key);
                                      _change('');
                                    },
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Radio<String>(
                                    value: e.key,
                                    enabled: !widget.busy,
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  Text(
                                    e.value,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ],
                              ),
                            ),
                          )
                          .toList(),
                ),
              ),
            ),
          ],
        ),
        if (error != null)
          Text(
            error!,
            style: TextStyle(
              color: Theme.of(context).colorScheme.error,
              fontSize: 12,
            ),
          ),
        Text(
          '切换条目时保留为草稿；保存当前或保存全部写入文件，再同步到代码。',
          style: TextStyle(
            fontSize: 11,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}
