import 'dart:async';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'note_store.dart';

typedef SearchHit = ({String id, int start, int end, int line, String snippet});
List<SearchHit> searchNotes(
  List<Note> notes,
  String query, {
  bool regex = false,
  bool whole = false,
  bool sensitive = false,
}) {
  final literal = regex ? query : RegExp.escape(query);
  final pattern = RegExp(
    whole ? '(?<![\\p{L}\\p{N}_])(?:$literal)(?![\\p{L}\\p{N}_])' : literal,
    multiLine: true,
    unicode: true,
    caseSensitive: sensitive,
  );
  final results = <SearchHit>[];
  for (final n in notes) {
    if (n.deleted) continue;
    var line = 1, last = 0;
    for (final m in pattern.allMatches(n.text)) {
      line += '\n'.allMatches(n.text.substring(last, m.start)).length;
      last = m.start;
      final snippet = n.text
          .substring(
            (m.start - 30).clamp(0, m.start),
            (m.start + 95).clamp(0, n.text.length),
          )
          .replaceAll(RegExp(r'[\n\r]+'), ' ');
      results.add((
        id: n.id,
        start: m.start,
        end: m.end,
        line: line,
        snippet: snippet,
      ));
      if (results.length >= 501) return results;
    }
  }
  return results;
}

void _run((SendPort, List<Note>, String, bool, bool, bool) args) {
  try {
    args.$1.send(
      searchNotes(
        args.$2,
        args.$3,
        regex: args.$4,
        whole: args.$5,
        sensitive: args.$6,
      ),
    );
  } catch (e) {
    args.$1.send(e.toString());
  }
}

class NoteFindDialog extends StatefulWidget {
  const NoteFindDialog({
    super.key,
    required this.notes,
    required this.recent,
    required this.onQuery,
    required this.current,
  });
  final List<Note> notes;
  final String current;
  final List<String> recent;
  final ValueChanged<String> onQuery;
  @override
  State<NoteFindDialog> createState() => _FindState();
}

class _FindState extends State<NoteFindDialog> {
  final query = TextEditingController();
  bool regex = false,
      sensitive = false,
      whole = false,
      only = false,
      working = false;
  List<SearchHit> results = [];
  String info = '搜索正文，点击结果跳转到对应行';
  Isolate? worker;
  @override
  void dispose() {
    worker?.kill(priority: Isolate.immediate);
    query.dispose();
    super.dispose();
  }

  Future<void> run() async {
    if (working || query.text.isEmpty) return;
    setState(() {
      working = true;
      results = [];
      info = '搜索中…';
    });
    final receive = ReceivePort();
    try {
      widget.onQuery(query.text);
      worker = await Isolate.spawn(_run, (
        receive.sendPort,
        widget.notes.where((n) => !only || n.id == widget.current).toList(),
        query.text,
        regex,
        whole,
        sensitive,
      ));
      if (!mounted) return;
      final r = await receive.first.timeout(const Duration(seconds: 3));
      if (r is String) {
        info = '表达式无效 · $r';
      } else {
        results = (r as List).cast<SearchHit>();
        info = results.length > 500
            ? '超过 500 处，仅显示前 500 处'
            : '命中 ${results.length} 处';
      }
    } catch (_) {
      info = '搜索超时或失败，请缩小范围';
    } finally {
      worker?.kill(priority: Isolate.immediate);
      receive.close();
      if (mounted) setState(() => working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = {for (final n in widget.notes) n.id: n.label};
    return Dialog(
      child: SizedBox(
        width: 650,
        height: 560,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: query,
                      autofocus: true,
                      enabled: !working,
                      onSubmitted: (_) => run(),
                      decoration: const InputDecoration(hintText: '搜索所有笔记正文'),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '搜索历史',
                    enabled: widget.recent.isNotEmpty,
                    itemBuilder: (_) => [
                      for (final q in widget.recent)
                        PopupMenuItem(value: q, child: Text(q, maxLines: 1)),
                    ],
                    onSelected: (q) {
                      query.text = q;
                      run();
                    },
                  ),
                  IconButton(
                    onPressed: working ? null : run,
                    icon: const Icon(Icons.search),
                  ),
                  CloseButton(),
                ],
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final (v, k) in [
                      ('仅本篇', only),
                      ('正则', regex),
                      ('全词', whole),
                      ('区分大小写', sensitive),
                    ])
                      FilterChip(
                        label: Text(v),
                        selected: k,
                        onSelected: working
                            ? null
                            : (b) => setState(() {
                                switch (v) {
                                  case '仅本篇':
                                    only = b;
                                  case '正则':
                                    regex = b;
                                  case '全词':
                                    whole = b;
                                  default:
                                    sensitive = b;
                                }
                                results = [];
                                info = '回车搜索';
                              }),
                      ),
                  ],
                ),
              ),
              Text(info, maxLines: 1, overflow: TextOverflow.ellipsis),
              Expanded(
                child: ListView.builder(
                  itemCount: results.length.clamp(0, 500),
                  itemBuilder: (_, i) {
                    final hit = results[i];
                    return ListTile(
                      dense: true,
                      title: Text(
                        '${names[hit.id]} · 第 ${hit.line} 行',
                        maxLines: 1,
                      ),
                      subtitle: Text(hit.snippet, maxLines: 2),
                      onTap: () => Navigator.pop(context, hit),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
