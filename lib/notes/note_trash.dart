import 'package:flutter/material.dart';

import 'note_search.dart';
import 'note_sidebar.dart';
import 'note_store.dart';

class NoteTrashDialog extends StatefulWidget {
  const NoteTrashDialog(this.store, this.notes, {super.key});
  final NoteStore store;
  final List<Note> notes;

  @override
  State<NoteTrashDialog> createState() => _NoteTrashDialogState();
}

class _NoteTrashDialogState extends State<NoteTrashDialog> {
  late List<Note> _trash = widget.notes.where((note) => note.deleted).toList();
  NoteSearch _search = NoteSearch('');
  bool _busy = false;
  String? _error;

  Future<void> _delete([Note? single]) async {
    final targets = single == null ? _trash.toList() : [single];
    if (_busy || targets.isEmpty) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(single == null ? '清空回收站？' : '彻底删除笔记？'),
        content: SingleChildScrollView(
          child: Text(
            single == null
                ? '将彻底删除回收站中全部 ${targets.length} 篇笔记及其历史版本，包括搜索结果之外的笔记。删除后无法恢复。'
                : '将彻底删除「${single.label}」及其历史版本。删除后无法恢复。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.store.purge(targets);
      _trash.removeWhere(targets.toSet().contains);
    } catch (e) {
      _error = '删除未完成 · $e';
      try {
        _trash = (await widget.store.load()).notes
            .where((n) => n.deleted)
            .toList();
      } catch (_) {
        _error = '无法重新读取回收站，请关闭后重试 · $e';
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _preview(Note note) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(note.label, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: SelectableText(note.text.isEmpty ? '空白笔记' : note.text),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final matches = _trash.where(_search.matches).toList();
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: Dialog(
        insetPadding: const EdgeInsets.all(12),
        child: SizedBox(
          width: 550,
          height: 540,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '回收站 · ${_trash.length}',
                        style: theme.textTheme.titleMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: theme.colorScheme.error,
                      ),
                      onPressed: _busy || _trash.isEmpty
                          ? null
                          : () => _delete(),
                      child: const Text('清空回收站'),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: _busy ? null : () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                TextField(
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    hintText: '搜索已删除的笔记',
                    prefixIcon: Icon(Icons.search),
                    isDense: true,
                  ),
                  onChanged: (text) =>
                      setState(() => _search = NoteSearch(text)),
                ),
                if (_busy) const LinearProgressIndicator(),
                if (_error != null)
                  Text(
                    _error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                Expanded(
                  child: matches.isEmpty
                      ? Center(
                          child: Text(_trash.isEmpty ? '回收站为空' : '没有匹配的笔记'),
                        )
                      : AbsorbPointer(
                          absorbing: _busy,
                          child: ListView.builder(
                            itemCount: matches.length,
                            itemBuilder: (_, i) {
                              final note = matches[i];
                              return NoteListTile(
                                note: note,
                                selected: false,
                                snippet: _search.snippet(note),
                                onOpen: () => _preview(note),
                                onMove: () => Navigator.pop(context, note),
                                onDelete: () => _delete(note),
                              );
                            },
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
