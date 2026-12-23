import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../ui/app_toast.dart';
import 'net_ui.dart';
import 'network_history.dart';

class HistoryTool extends StatefulWidget {
  const HistoryTool({super.key, required this.history});
  final NetworkHistory history;
  @override
  State<HistoryTool> createState() => _HistoryToolState();
}

class _HistoryToolState extends State<HistoryTool> {
  final _search = TextEditingController();
  final _checked = <Object>{};
  final _copyFocus = FocusNode();
  Object _key(HistoryEntry e) => e.id ?? e;
  List<HistoryEntry>? _shared;
  bool _busy = false;
  NetworkHistory get store => widget.history;

  @override
  void initState() {
    super.initState();
    _search.addListener(_filter);
    store.load();
  }

  void _filter() => setState(_checked.clear);
  @override
  void dispose() {
    _copyFocus.dispose();
    _search.dispose();
    super.dispose();
  }

  void _source(List<HistoryEntry>? rows) {
    _search.clear();
    setState(() {
      _shared = rows;
      _checked.clear();
    });
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          e is FormatException
              ? '文件格式错误或超过限制，请使用本应用导出的历史 JSON（最大 32 MB）'
              : '操作失败 · $e',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadAll() async {
    while (mounted && store.remaining > 0) {
      final before = store.remaining;
      await store.load(more: true);
      if (store.remaining >= before) break;
    }
  }

  String get _query => _search.text.trim().toLowerCase();

  List<HistoryEntry> _matchingRows() {
    final rows = _shared ?? store.entries;
    final query = _query;
    if (query.isEmpty) return rows;
    return rows
        .where(
          (e) =>
              e.tool.toLowerCase().contains(query) ||
              e.display.toLowerCase().contains(query),
        )
        .toList();
  }

  Future<void> _selectAll() async {
    if (_shared == null) await _loadAll();
    if (!mounted) return;
    if (_shared == null && store.remaining > 0) {
      AppToast.show(context, '部分历史未加载，请重试');
      return;
    }
    final rows = _matchingRows();
    _copyFocus.requestFocus();
    setState(() {
      _checked
        ..clear()
        ..addAll(rows.map(_key));
    });
  }

  Future<void> _open() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '只读打开检测历史',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    final path = files.firstOrNull?.path;
    if (path == null) return;
    final file = File(path);
    if (await file.length() > HistoryExchange.maxBytes) {
      throw const FormatException();
    }
    final rows = HistoryExchange.decode(await file.readAsString());
    if (mounted) _source(rows);
  }

  Future<void> _save(List<HistoryEntry> rows, bool json) async {
    final text = HistoryExchange.encode(rows, json: json);
    final saved = await FilePicker.saveFile(
      dialogTitle: '导出检测历史',
      fileName:
          'network_history_${DateTime.now().millisecondsSinceEpoch}.${json ? "json" : "txt"}',
      bytes: utf8.encode(text),
      mimeType: json ? 'application/json' : 'text/plain',
    );
    if (saved != null && mounted) {
      AppToast.show(context, '已导出 ${rows.length} 条历史');
    }
  }

  Future<void> _delete(List<HistoryEntry> rows) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除选中的 ${rows.length} 条本机历史？'),
        content: Text(
          '${_query.isEmpty ? '' : '仅删除符合当前搜索条件的所选记录。\n'}'
          '删除后无法恢复。正在运行的监测仍会继续保存。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _perform(() async {
      await store.remove(rows);
      if (!mounted) return;
      final remaining = store.entries.map(_key).toSet();
      final deleted = rows.where((e) => !remaining.contains(_key(e))).length;
      _checked.clear();
      AppToast.show(
        context,
        deleted == rows.length
            ? '已删除 $deleted 条历史'
            : '已删除 $deleted 条，另有 ${rows.length - deleted} 条已更新或无法删除',
      );
    });
  }

  void _show(HistoryEntry entry) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(
        '${entry.label} · ${entry.stamp}',
        style: Theme.of(ctx).textTheme.titleMedium,
      ),
      content: SizedBox(
        width: 720,
        height: 470,
        child: NetTextBlock(entry.text, lineState: NetLog.line),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final shared = _shared != null;
      final query = _query;
      final rows = _matchingRows();
      final hasMore = !shared && store.remaining > 0;
      final chosen = rows.where((e) => _checked.contains(_key(e))).toList();
      final allSelected =
          !hasMore && rows.isNotEmpty && chosen.length == rows.length;
      final selected = _checked.isEmpty ? rows : chosen;
      final canSave = selected.isNotEmpty && !_busy;
      return NetToolFrame(
        title: '检测历史',
        status: NetStatus.idle(
          '${shared ? "共享文件 · 只读" : "本机"} · ${rows.length} 条 · 已选 ${chosen.length} 条',
        ),
        description:
            '全选会加载全部历史并按当前搜索条件选择。勾选后按 ⌘C 或 Ctrl+C 复制。未勾选时导出已加载的筛选结果。分享前请核对地址和检测内容。',
        controls: [
          NetField(
            controller: _search,
            label: '搜索已加载记录',
            enabled: !_busy,
            hint: '工具、目标、日期或结果',
            width: 216,
          ),
          NetButton(
            label: shared ? '返回本机' : '打开历史 JSON',
            icon: shared ? Icons.arrow_back : Icons.folder_open,
            primary: false,
            onPressed: _busy
                ? null
                : shared
                ? () => _source(null)
                : () => _perform(_open),
          ),
          SelectionCopyShortcuts(
            focusNode: _copyFocus,
            onCopy: chosen.isEmpty
                ? null
                : () => copyText(
                    context,
                    chosen.map((e) => e.display).join('\n\n'),
                  ),
            child: NetButton(
              label: allSelected ? '取消全选' : '全选',
              icon: allSelected ? Icons.deselect : Icons.select_all,
              primary: false,
              onPressed: _busy || (rows.isEmpty && !hasMore)
                  ? null
                  : allSelected
                  ? () => setState(_checked.clear)
                  : () => _perform(_selectAll),
            ),
          ),
          NetButton(
            label: '导出 TXT',
            icon: Icons.description_outlined,
            onPressed: canSave
                ? () => _perform(() => _save(selected, false))
                : null,
          ),
          NetButton(
            label: '导出 JSON',
            icon: Icons.ios_share,
            primary: false,
            onPressed: canSave
                ? () => _perform(() => _save(selected, true))
                : null,
          ),
          if (!shared)
            NetButton(
              label: '删除所选',
              primary: false,
              onPressed: _busy || chosen.isEmpty ? null : () => _delete(chosen),
            ),
          if (hasMore)
            NetButton(
              label: '加载全部（剩 ${store.remaining}）',
              primary: false,
              onPressed: _busy ? null : () => _perform(_loadAll),
            ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!shared && store.error != null) NetBanner(store.error!),
            if (!shared && store.unreadable > 0)
              NetBanner('已跳过 ${store.unreadable} 条无法读取的记录'),
            if (_busy) const LinearProgressIndicator(),
            Expanded(
              child: rows.isEmpty
                  ? Center(
                      child: Text(
                        query.isEmpty ? '还没有记录，完成一次检测后会自动保存' : '未找到匹配的检测记录',
                      ),
                    )
                  : ListView.separated(
                      key: ValueKey((shared, query)),
                      itemCount: rows.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final e = rows[i];
                        final result = NetLog.historyState(e.tool, e.text);
                        return ListTile(
                          leading: Checkbox(
                            value: _checked.contains(_key(e)),
                            onChanged: _busy
                                ? null
                                : (v) => setState(() {
                                    _copyFocus.requestFocus();
                                    if (v == true) {
                                      _checked.add(_key(e));
                                    } else {
                                      _checked.remove(_key(e));
                                    }
                                  }),
                          ),
                          title: Text(
                            '${e.label}   ·   ${e.stamp}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            e.text.split('\n').first,
                            style: result == null
                                ? null
                                : TextStyle(
                                    color: netStateColor(context, result),
                                  ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _show(e),
                        );
                      },
                    ),
            ),
          ],
        ),
      );
    },
  );
}
