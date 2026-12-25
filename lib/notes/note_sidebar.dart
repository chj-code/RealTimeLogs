import 'package:flutter/material.dart';

import 'note_store.dart';

class NoteListMenu extends StatelessWidget {
  const NoteListMenu({
    super.key,
    required this.filter,
    required this.byTitle,
    required this.onChanged,
  });
  final NoteFormat? filter;
  final bool byTitle;
  final void Function(NoteFormat?, bool) onChanged;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
    tooltip: '排序与筛选',
    icon: Icon(
      Icons.tune,
      size: 17,
      color: filter == null ? null : Theme.of(context).colorScheme.primary,
    ),
    constraints: const BoxConstraints(minWidth: 170),
    padding: EdgeInsets.zero,
    position: PopupMenuPosition.under,
    popUpAnimationStyle: AnimationStyle.noAnimation,
    onSelected: (action) {
      if (action == 'title' || action == 'time') {
        onChanged(filter, action == 'title');
      } else {
        onChanged(NoteFormat.values.asNameMap()[action], byTitle);
      }
    },
    itemBuilder: (_) => [
      CheckedPopupMenuItem(
        value: 'time',
        checked: !byTitle,
        child: const Text('最近修改'),
      ),
      CheckedPopupMenuItem(
        value: 'title',
        checked: byTitle,
        child: const Text('按标题排序'),
      ),
      const PopupMenuDivider(),
      CheckedPopupMenuItem(
        value: 'all',
        checked: filter == null,
        child: const Text('全部格式'),
      ),
      for (final f in NoteFormat.values)
        CheckedPopupMenuItem(
          value: f.name,
          checked: filter == f,
          child: Text(f.label),
        ),
    ],
  );
}

class NoteListTile extends StatelessWidget {
  const NoteListTile({
    super.key,
    required this.note,
    required this.selected,
    required this.snippet,
    required this.onOpen,
    required this.onMove,
    this.onDelete,
  });
  final Note note;
  final bool selected;
  final String snippet;
  final VoidCallback? onOpen;
  final VoidCallback onMove;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final date = DateTime.fromMicrosecondsSinceEpoch(
      note.modified,
    ).toString().substring(0, 16);
    final foreground = selected
        ? colors.onPrimaryContainer
        : colors.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Material(
        color: selected ? colors.primaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(9, 3, 3, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (note.pinned)
                      Icon(Icons.push_pin, size: 14, color: foreground),
                    Expanded(
                      child: Text(
                        note.label,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: selected ? foreground : colors.onSurface,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: note.deleted ? '恢复笔记' : '移入回收站',
                      icon: Icon(
                        note.deleted ? Icons.restore : Icons.delete_outline,
                        size: 17,
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: onMove,
                    ),
                    if (onDelete != null)
                      IconButton(
                        tooltip: '彻底删除',
                        icon: Icon(
                          Icons.delete_forever_outlined,
                          size: 18,
                          color: colors.error,
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: onDelete,
                      ),
                  ],
                ),
                Text(
                  snippet,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(color: foreground),
                ),
                const SizedBox(height: 5),
                Text(
                  '$date  ·  ${note.format.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: foreground),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
