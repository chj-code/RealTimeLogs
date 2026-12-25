import 'package:flutter/material.dart';

import 'note_store.dart';

typedef NoteVersionAction = ({Note version, bool restore});

class NoteHistoryDialog extends StatefulWidget {
  const NoteHistoryDialog(
    this.versions,
    this.current, {
    super.key,
    this.exportVersion,
  });
  final Future<void> Function(Note)? exportVersion;
  final Note current;
  final List<Note> versions;
  @override
  State<NoteHistoryDialog> createState() => _NoteHistoryDialogState();
}

// Bounded line alignment keeps large paste operations out of quadratic work.
Set<int> sameVersionLines(List<String> left, List<String> right) {
  final matches = <int>{};
  if (left.length * right.length > 240000 ||
      left.length + right.length > 3000) {
    for (var i = 0; i < left.length && i < right.length; i++) {
      if (left[i] == right[i]) matches.add(i);
    }
    return matches;
  }
  final lengths = List.generate(
    left.length + 1,
    (_) => List.filled(right.length + 1, 0),
  );
  for (var i = left.length - 1; i >= 0; i--) {
    for (var j = right.length - 1; j >= 0; j--) {
      lengths[i][j] = left[i] == right[j]
          ? 1 + lengths[i + 1][j + 1]
          : (lengths[i + 1][j] > lengths[i][j + 1]
                ? lengths[i + 1][j]
                : lengths[i][j + 1]);
    }
  }
  int i = 0, j = 0;
  while (i < left.length && j < right.length) {
    if (left[i] == right[j]) {
      matches.add(i);
      i++;
      j++;
    } else if (lengths[i + 1][j] >= lengths[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return matches;
}

class _NoteHistoryDialogState extends State<NoteHistoryDialog> {
  int _index = 0;
  bool _showCurrent = false;
  bool _compare = false;

  Widget _comparison(Note version) {
    final current = widget.current;
    final oldLines = version.text.split('\n');
    final newLines = current.text.split('\n');
    var first = 0;
    while (first < oldLines.length &&
        first < newLines.length &&
        oldLines[first] == newLines[first]) {
      first++;
    }
    var suffix = 0;
    while (oldLines.length - suffix > first &&
        newLines.length - suffix > first &&
        oldLines[oldLines.length - 1 - suffix] ==
            newLines[newLines.length - 1 - suffix]) {
      suffix++;
    }
    final same = version.text == current.text;
    Widget side(String label, Note note, List<String> lines, Color color) {
      final end = lines.length - suffix;
      final other = identical(lines, oldLines) ? newLines : oldLines;
      final middle = lines.sublist(first, end);
      final unchanged = sameVersionLines(
        middle,
        other.sublist(first, other.length - suffix),
      );
      return Expanded(
        child: ColoredBox(
          color: color.withValues(alpha: 0.08),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '$label · ${note.label} · ${note.format.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Expanded(
                  child: SingleChildScrollView(
                    primary: false,
                    key: ValueKey('$label-${note.revision}'),
                    child: middle.length > 1 && middle.length < 2000
                        ? SelectableText.rich(
                            TextSpan(
                              children: [
                                for (final (i, line) in middle.indexed)
                                  TextSpan(
                                    text:
                                        '${line.isEmpty ? "↵" : line}${i == middle.length - 1 ? "" : "\n"}',
                                    style: TextStyle(
                                      backgroundColor: unchanged.contains(i)
                                          ? null
                                          : color.withValues(alpha: .21),
                                    ),
                                  ),
                              ],
                            ),
                          )
                        : SelectableText(
                            same
                                ? '正文相同'
                                : end == first
                                ? '（该处无内容）'
                                : lines.sublist(first, end).join('\n') +
                                      (lines[end - 1].isEmpty ? '↵' : ''),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, box) {
        final horizontal = box.maxWidth >= 500;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!same && box.maxHeight > 145)
              Text(
                '从第 ${first + 1} 行开始 · 已隐藏相同的开头和结尾',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            Expanded(
              child: Flex(
                direction: horizontal ? Axis.horizontal : Axis.vertical,
                children: [
                  side(
                    '历史',
                    version,
                    oldLines,
                    Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 6, height: 6),
                  side(
                    '现稿',
                    current,
                    newLines,
                    Theme.of(context).colorScheme.primary,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _restore(Note note) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复到本篇？'),
        content: Text('将用第 ${note.revision} 版的标题、正文和格式替换现稿。当前版本会保存在历史记录中。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (yes == true && mounted) {
      Navigator.pop(context, (version: note, restore: true));
    }
  }

  String _label(Note n) {
    final time = DateTime.fromMicrosecondsSinceEpoch(
      n.modified,
    ).toString().substring(0, 19);
    return '$time · #${n.revision}';
  }

  @override
  Widget build(BuildContext context) {
    final version = widget.versions[_index];
    final note = _showCurrent ? widget.current : version;
    final colors = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(14),
      child: Container(
        width: 680,
        height: 560,
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '历史版本 · ${widget.versions.length}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (widget.exportVersion != null)
                  IconButton(
                    tooltip: '备份所选版本（含图片）',
                    onPressed: () => widget.exportVersion!(note),
                    icon: const Icon(Icons.file_download_outlined),
                  ),
                IconButton(
                  tooltip: _compare ? '退出对照' : '与现稿对照',
                  isSelected: _compare,
                  onPressed: () => setState(() {
                    _compare = !_compare;
                    _showCurrent = false;
                  }),
                  icon: const Icon(Icons.compare_arrows_rounded),
                ),
                if (!_compare)
                  TextButton(
                    onPressed: () =>
                        setState(() => _showCurrent = !_showCurrent),
                    child: Text(_showCurrent ? '返回历史' : '查看现稿'),
                  ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            DropdownButton<int>(
              isExpanded: true,
              isDense: true,
              value: _index,
              items: [
                for (final e in widget.versions.indexed)
                  DropdownMenuItem(
                    value: e.$1,
                    child: Text(_label(e.$2), overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (value) {
                if (value == null) return;
                setState(() {
                  _index = value;
                  _showCurrent = false;
                });
              },
            ),
            Text(
              '${_showCurrent ? "现稿" : "历史"} · ${note.format.label} · ${note.text.characters.length} 字 · ${note.label}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _compare
                  ? _comparison(version)
                  : Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SingleChildScrollView(
                        key: ValueKey(note.revision),
                        primary: false,
                        child: SelectableText(note.text),
                      ),
                    ),
            ),
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: _showCurrent ? null : () => _restore(version),
                  child: const Text('恢复到本篇'),
                ),
                FilledButton(
                  onPressed: _showCurrent
                      ? null
                      : () => Navigator.pop(context, (
                          version: version,
                          restore: false,
                        )),
                  child: const Text('另存为新笔记'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
