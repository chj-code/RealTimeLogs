import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'console_log.dart';
import 'console_log_store.dart';

/// 设置对话框：控制台自检日志历史（查看 / 打开 / 删除）。
Future<void> showConsoleSettingsDialog({
  required BuildContext context,
  required Future<void> Function(String name, String text) openLogText,
  required void Function(String message) onNotify,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _ConsoleSettingsDialog(
      openLogText: openLogText,
      onNotify: onNotify,
    ),
  );
}

class _ConsoleSettingsDialog extends StatefulWidget {
  const _ConsoleSettingsDialog({
    required this.openLogText,
    required this.onNotify,
  });

  final Future<void> Function(String name, String text) openLogText;
  final void Function(String message) onNotify;

  @override
  State<_ConsoleSettingsDialog> createState() => _ConsoleSettingsDialogState();
}

class _ConsoleSettingsDialogState extends State<_ConsoleSettingsDialog> {
  List<ConsoleLogSessionInfo> _sessions = const [];
  bool _loading = true;
  String? _busyPath;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    final items = await ConsoleLog.store.listSessions();
    if (!mounted) return;
    setState(() {
      _sessions = items;
      _loading = false;
    });
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatTime(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  Future<void> _open(ConsoleLogSessionInfo item) async {
    setState(() => _busyPath = item.file.path);
    try {
      final text = await item.file.readAsString();
      await widget.openLogText('控制台 · ${item.name}', text);
      if (mounted) Navigator.of(context).pop();
      widget.onNotify('已在日志分析器中打开：${item.name}');
      ConsoleLog.i('settings', '打开控制台日志', data: item.name);
    } catch (error) {
      widget.onNotify('打开失败：$error');
      ConsoleLog.e('settings', '打开控制台日志失败', data: error);
    } finally {
      if (mounted) setState(() => _busyPath = null);
    }
  }

  Future<void> _reveal(ConsoleLogSessionInfo item) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', ['-R', item.file.path]);
      } else if (Platform.isWindows) {
        await Process.run('explorer', ['/select,', item.file.path]);
      } else {
        await Process.run('xdg-open', [item.file.parent.path]);
      }
    } catch (error) {
      widget.onNotify('无法打开所在目录：$error');
    }
  }

  Future<void> _copyPath(ConsoleLogSessionInfo item) async {
    await Clipboard.setData(ClipboardData(text: item.file.path));
    widget.onNotify('已复制路径');
  }

  Future<void> _delete(ConsoleLogSessionInfo item) async {
    if (item.isCurrent) {
      widget.onNotify('当前会话正在写入，不能删除');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除控制台日志'),
        content: Text('确定删除 ${item.name}？此操作不可恢复。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ConsoleLog.store.deleteSession(item.file);
      ConsoleLog.i('settings', '删除控制台日志', data: item.name);
      await _reload();
      widget.onNotify('已删除 ${item.name}');
    } catch (error) {
      widget.onNotify('删除失败：$error');
    }
  }

  Future<void> _clearOthers() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清空历史控制台日志'),
        content: const Text('将删除除当前会话外的全部控制台日志。手机 App 日志不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('清空')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final n = await ConsoleLog.store.deleteAllExceptCurrent();
      ConsoleLog.i('settings', '清空历史控制台日志', data: 'removed=$n');
      await _reload();
      widget.onNotify(n == 0 ? '没有可清空的历史会话' : '已删除 $n 份历史会话');
    } catch (error) {
      widget.onNotify('清空失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dir = ConsoleLog.store.root.path;
    return AlertDialog(
      title: const Text('设置', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 560,
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '控制台日志',
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '仅记录本桌面应用运行信息，与手机推送日志、已接收共享日志分开存放。',
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurface.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 4),
            SelectableText(
              dir,
              style: TextStyle(
                fontSize: 11,
                color: scheme.onSurfaceVariant,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(color: scheme.outline.withValues(alpha: 0.5)),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _sessions.isEmpty
                    ? const Center(child: Text('暂无控制台日志'))
                    : ListView.separated(
                        itemCount: _sessions.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outline.withValues(alpha: 0.35),
                        ),
                        itemBuilder: (_, i) {
                          final item = _sessions[i];
                          final busy = _busyPath == item.file.path;
                          return ListTile(
                            dense: true,
                            title: Text(
                              item.name,
                              style: const TextStyle(fontSize: 13),
                            ),
                            subtitle: Text(
                              '${_formatTime(item.modified)} · ${_formatBytes(item.bytes)}'
                              '${item.isCurrent ? ' · 当前会话' : ''}',
                              style: const TextStyle(fontSize: 11),
                            ),
                            trailing: busy
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        tooltip: '在分析器中打开',
                                        icon: const Icon(Icons.open_in_new, size: 18),
                                        onPressed: () => _open(item),
                                      ),
                                      IconButton(
                                        tooltip: '显示文件',
                                        icon: const Icon(Icons.folder_open, size: 18),
                                        onPressed: () => _reveal(item),
                                      ),
                                      IconButton(
                                        tooltip: '复制路径',
                                        icon: const Icon(Icons.copy, size: 18),
                                        onPressed: () => _copyPath(item),
                                      ),
                                      IconButton(
                                        tooltip: item.isCurrent ? '当前会话不可删' : '删除',
                                        icon: const Icon(Icons.delete_outline, size: 18),
                                        onPressed: item.isCurrent
                                            ? null
                                            : () => _delete(item),
                                      ),
                                    ],
                                  ),
                          );
                        },
                      ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sessions.where((s) => !s.isCurrent).isEmpty
              ? null
              : _clearOthers,
          child: const Text('清空历史'),
        ),
        TextButton(onPressed: _reload, child: const Text('刷新')),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
