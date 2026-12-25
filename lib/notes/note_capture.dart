import 'package:flutter/material.dart';
import '../ui/app_toast.dart';
import 'note_store.dart';

final capturedNote = ValueNotifier<int>(0);
String captureSection(String source, String text, DateTime now) {
  final longest = RegExp(r'\x60+')
      .allMatches(text)
      .fold(
        2,
        (int length, m) => m.end - m.start > length ? m.end - m.start : length,
      );
  final fence = '\x60' * (longest + 1);
  return '## $source · ${now.toLocal().toString().substring(0, 19)}\n\n$fence${source == 'JSON' ? 'json' : 'text'}\n$text\n$fence\n';
}

/// Save through the same revision checks used by editors in detached windows.
Future<void> captureNote(
  BuildContext context,
  String source,
  String text,
) async {
  if (text.trim().isEmpty) {
    AppToast.show(context, '没有可摘录的内容');
    return;
  }
  final store = NoteStore();
  try {
    final docs = (await store.catalog(
      '',
    )).notes.where((n) => !n.deleted).toList();
    final active = (await store.settings())['active'] as String?;
    docs.sort(
      (a, b) => a.id == active
          ? -1
          : b.id == active
          ? 1
          : b.modified.compareTo(a.modified),
    );
    if (!context.mounted) return;
    final id = await showCaptureDestination(
      context,
      source,
      text,
      docs,
      active,
    );
    if (id == null) return;
    final now = DateTime.now();
    final n = id == ''
        ? Note.blank().change(
            title: '$source · ${now.toString().substring(0, 16)}',
            format: NoteFormat.markdown,
          )
        : await store.complete(docs.firstWhere((n) => n.id == id));
    final section = n.format == NoteFormat.markdown
        ? captureSection(source, text, now)
        : text;
    final result = await store.save(
      n.change(text: n.text.isEmpty ? section : '${n.text}\n\n$section'),
    );
    capturedNote.value++;
    if (context.mounted) {
      AppToast.show(
        context,
        result.id == n.id ? '已保存到 ${result.label}' : '原笔记已变更，已保存为冲突副本',
      );
    }
  } catch (e) {
    if (context.mounted) AppToast.show(context, '摘录未保存 · $e');
  }
}

Future<String?> showCaptureDestination(
  BuildContext context,
  String source,
  String text,
  List<Note> docs,
  String? active,
) => showDialog<String>(
  context: context,
  builder: (c) => AlertDialog(
    title: const Text('发送到记事本'),
    content: SizedBox(
      width: 420,
      height: 360,
      child: ListView.builder(
        itemCount: docs.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '$source · ${text.length} 字符',
                  style: Theme.of(c).textTheme.labelMedium,
                ),
                Text(
                  text.substring(0, text.length.clamp(0, 240)),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.note_add_outlined),
                  title: const Text('新建笔记'),
                  onTap: () => Navigator.pop(c, ''),
                ),
              ],
            );
          }
          final n = docs[i - 1];
          return ListTile(
            leading: const Icon(Icons.playlist_add),
            title: Text(n.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(n.id == active ? '追加到当前笔记' : '追加到末尾'),
            onTap: () => Navigator.pop(c, n.id),
          );
        },
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(c), child: const Text('取消')),
    ],
  ),
);
