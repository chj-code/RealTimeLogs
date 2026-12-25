import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/app_toast.dart';
import '../ui/shell_theme.dart';
import '../webview/app_web_view.dart';
import 'hash_service.dart';
import 'text_file.dart';
import 'tools_service.dart';

enum DevTool {
  notes('记事本', Icons.sticky_note_2_outlined),
  json('JSON', Icons.data_object),
  diff('文本对比', Icons.difference_outlined),
  codec('编解码', Icons.swap_horiz),
  time('时间戳', Icons.schedule),
  hash('哈希', Icons.fingerprint),
  radix('进制校验', Icons.memory),
  regex('正则', Icons.manage_search),
  jwt('JWT', Icons.key_outlined),
  uuid('UUID', Icons.casino_outlined),
  text('文本处理', Icons.text_fields),
  color('颜色', Icons.palette_outlined),
  url('URL', Icons.link);

  const DevTool(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// 「工具」页：记事本沿用原生页面，其余开发工具在同一个网页里切换。
class ToolsPage extends StatefulWidget {
  const ToolsPage({
    super.key,
    required this.active,
    required this.notes,
    this.store,
  });

  final bool active;
  final Widget Function(bool active) notes;
  final ToolsStore? store;

  @override
  State<ToolsPage> createState() => ToolsPageState();
}

class ToolsPageState extends State<ToolsPage> {
  late final ToolsStore _store = widget.store ?? ToolsStore();
  Map<String, dynamic> _saved = {};
  DevTool _tool = DevTool.notes;
  bool _webStarted = false;
  int _revision = 0;
  Map<String, dynamic>? _incoming;
  void receiveNote(String id, String text) {
    final tool = DevTool.values.where((t) => t.name == id).firstOrNull;
    if (tool == null || tool == DevTool.notes || !mounted) return;
    setState(() {
      _select(tool);
      _incoming = {'id': _revision, 'tool': id, 'text': text};
    });
  }

  bool _ready = false;
  bool _userSelected = false;
  Future<dynamic> Function()? _snapshot;
  Future<dynamic> Function(String)? _readField;
  final _favorites = <DevTool>{};
  final _recent = <DevTool>[];

  Future<bool> _resolveOversize(List<String> ids) async {
    if (!mounted) return false;
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('有超限草稿尚未保存'),
        content: Text('有 ${ids.length} 项内容仅保留在当前窗口。继续后将只保留上次保存的版本。可逐项导出为文本。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'discard'),
            child: const Text('放弃超限修改'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'export'),
            child: const Text('导出并继续'),
          ),
        ],
      ),
    );
    if (action != 'export') return action == 'discard';
    for (final id in ids) {
      final text = await _readField?.call(id);
      if (text is! String) return false;
      if (text.isEmpty) continue;
      final uri = await FilePicker.saveFile(
        dialogTitle: '导出超限草稿',
        fileName: '$id.txt',
        bytes: utf8.encode(text),
      );
      if (uri == null) return false;
    }
    return true;
  }

  /// 关闭窗口、转到独立窗口前，取出仍在网页防抖队列里的输入。
  Future<bool> flush() async {
    try {
      final raw = await _snapshot?.call().timeout(const Duration(seconds: 4));
      if (raw is String && raw.isNotEmpty) {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        if (data['loading'] == true) {
          if (mounted) AppToast.show(context, '草稿仍在载入，请稍后重试');
          return false;
        }
        await _saveWeb(data);
        final skipped =
            (data['skipped'] as List?)?.whereType<String>().toList() ?? [];
        if (skipped.isNotEmpty && !await _resolveOversize(skipped)) {
          return false;
        }
      }
      // 仅保存上次选中工具失败时已弹出提示，不阻断退出。
      await _store.pending.catchError((_) {});
      return true;
    } catch (error) {
      if (mounted) AppToast.show(context, '工具内容未保存，请先复制或导出 · $error');
      return false;
    }
  }

  Future<void> _saveWeb(dynamic data) async {
    if (data is! Map) throw const FormatException('工具数据无效');
    await _store.update({'web': data});
    if (data['skipped'] is List && (data['skipped'] as List).isNotEmpty) {
      _saved['web'] = (await _store.read())['web'];
    } else {
      _saved['web'] = data;
    }
  }

  static const _maxOpenBytes = 64 * 1024 * 1024;

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  Future<void> _restore() async {
    final saved = await _store.read();
    if (!mounted) return;
    final tool = DevTool.values
        .where((t) => t.name == saved['tool'])
        .firstOrNull;
    setState(() {
      _saved = Map.of(saved);
      for (final tool in DevTool.values) {
        if (saved['favorites'] is List &&
            (saved['favorites'] as List).contains(tool.name)) {
          _favorites.add(tool);
        }
      }
      if (saved['recent'] is List) {
        for (final name in saved['recent'] as List) {
          final item = DevTool.values.where((t) => t.name == name).firstOrNull;
          if (item != null && !_recent.contains(item)) _recent.add(item);
          if (_recent.length >= 6) break;
        }
      }
      _ready = true;
      if (_userSelected) {
        _select(_tool);
      } else if (tool != null) {
        _select(tool, persist: false);
      }
    });
  }

  void _select(DevTool tool, {bool persist = true}) {
    _tool = tool;
    if (tool != DevTool.notes && widget.active) _webStarted = true;
    _revision++;
    if (persist) {
      _userSelected = true;
      if (!_ready) return;
      _recent
        ..remove(tool)
        ..insert(0, tool);
      if (_recent.length > 6) _recent.removeLast();
      unawaited(
        _store
            .update({
              'tool': tool.name,
              'recent': _recent.map((t) => t.name).toList(),
            })
            .catchError((Object e) {
              if (mounted) AppToast.show(context, '无法记住上次使用的工具 · $e');
            }),
      );
    }
  }

  @override
  void didUpdateWidget(covariant ToolsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _revision++;
    if (widget.active && _tool != DevTool.notes) _webStarted = true;
  }

  Map<String, dynamic> _state() => {
    'revision': _revision,
    if (_incoming != null) 'incoming': _incoming,
    'tool': _tool.name,
    'active': widget.active && _tool != DevTool.notes,
    'dark': Theme.of(context).brightness == Brightness.dark,
    'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
  };

  Future<({String name, String path})?> _pick(String title) async {
    final files = await FilePicker.pickFiles(dialogTitle: title);
    final path = files.firstOrNull?.path;
    if (path == null) return null;
    return (name: files.first.name, path: path);
  }

  Future<Map<String, dynamic>> _action(Map<String, dynamic> request) async {
    switch (request['action']) {
      case 'noteDelivered':
        if (_incoming?['id'] == request['id']) _incoming = null;
        return {};
      case 'switchTool':
        final target = DevTool.values
            .where((t) => t.name == request['tool'])
            .firstOrNull;
        if (target == null ||
            target == DevTool.notes ||
            !mounted ||
            !widget.active) {
          return {'error': '当前工具不可用'};
        }
        setState(() => _select(target));
        return {};
      case 'load':
        return {'data': _saved['web'] ?? {}};
      case 'save':
        await _saveWeb(request['data']);
        return {};
      case 'copy':
        await Clipboard.setData(
          ClipboardData(text: '${request['text'] ?? ''}'),
        );
        return {};
      case 'paste':
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return {'text': data?.text ?? ''};
      case 'hash':
        final text = '${request['text'] ?? ''}';
        final key = request['key'] as String?;
        final results = text.length > 256 * 1024
            ? await Isolate.run(() => hashText(text, key: key))
            : hashText(text, key: key);
        return {'results': results};
      case 'hashFile':
        final file = await _pick('选择要计算摘要的文件');
        if (file == null) return {'cancelled': true};
        return {
          'name': file.name,
          'size': await File(file.path).length(),
          'results': await hashFile(file.path, key: request['key'] as String?),
        };
      case 'openFile':
        final file = await _pick('打开文本文件');
        if (file == null) return {'cancelled': true};
        final size = await File(file.path).length();
        if (size > _maxOpenBytes) return {'error': '文件超过 64 MB，请换用较小的文件'};
        return {
          'name': file.name,
          'text': decodeText(await File(file.path).readAsBytes()),
        };
      case 'saveFile':
        final uri = await FilePicker.saveFile(
          dialogTitle: '保存',
          fileName: '${request['name'] ?? 'output.txt'}',
          bytes: utf8.encode('${request['text'] ?? ''}'),
        );
        return {'saved': uri != null};
      default:
        return {'error': '未知操作'};
    }
  }

  Widget _quickTools() {
    final favorite = _favorites.contains(_tool);
    return PopupMenuButton<String>(
      enabled: _ready,
      tooltip: '收藏与最近使用',
      icon: Icon(favorite ? Icons.star_rounded : Icons.star_border_rounded),
      onSelected: (id) {
        if (id == 'toggle') {
          setState(() {
            if (favorite) {
              _favorites.remove(_tool);
            } else {
              _favorites.add(_tool);
            }
          });
          unawaited(
            _store
                .update({'favorites': _favorites.map((t) => t.name).toList()})
                .catchError((Object e) {
                  if (mounted) AppToast.show(context, '收藏未保存 · $e');
                }),
          );
        } else {
          setState(() => _select(DevTool.values.byName(id)));
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'toggle',
          child: Text('${favorite ? "取消收藏" : "收藏"} · ${_tool.label}'),
        ),
        if (_favorites.isNotEmpty) const PopupMenuDivider(),
        for (final t in _favorites)
          PopupMenuItem(value: t.name, child: Text('★  ${t.label}')),
        if (_recent.any((t) => !_favorites.contains(t) && t != _tool))
          const PopupMenuItem(enabled: false, height: 32, child: Text('最近使用')),
        for (final t in _recent.where(
          (t) => !_favorites.contains(t) && t != _tool,
        ))
          PopupMenuItem(value: t.name, child: Text(t.label)),
      ],
    );
  }

  Widget _rail(ColorScheme colors, bool compact) => Container(
    width: compact ? 46 : 68,
    decoration: BoxDecoration(
      color: colors.surface,
      border: Border(
        right: BorderSide(color: colors.outline.withValues(alpha: 0.5)),
      ),
    ),
    child: Column(
      children: [
        _quickTools(),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 6),
            children: [
              for (final tool in DevTool.values) ...[
                if (tool == DevTool.json)
                  Divider(
                    height: 10,
                    indent: 14,
                    endIndent: 14,
                    color: colors.outline.withValues(alpha: 0.4),
                  ),
                _RailItem(
                  compact: compact,
                  tool: tool,
                  selected: tool == _tool,
                  onTap: () {
                    if (tool != _tool || !_ready) setState(() => _select(tool));
                  },
                ),
              ],
            ],
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, bounds) => Row(
        children: [
          _rail(colors, bounds.maxWidth < 540),
          Expanded(
            child: IndexedStack(
              index: _tool == DevTool.notes ? 0 : 1,
              children: [
                widget.notes(widget.active && _tool == DevTool.notes),
                _webStarted && _ready
                    ? AppWebView(
                        onControllerChanged: (controller) {
                          _readField = controller == null
                              ? null
                              : (id) => controller.evaluateJavascript(
                                  source:
                                      'document.getElementById(${jsonEncode(id)})?.value',
                                );
                          _snapshot = controller == null
                              ? null
                              : () => controller.evaluateJavascript(
                                  source: 'window.__facPendingTools?.() || ""',
                                );
                        },
                        assetPath: 'assets/tools/index.html',
                        state: _state(),
                        onAction: _action,
                      )
                    : const SizedBox(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.tool,
    required this.compact,
    required this.selected,
    required this.onTap,
  });
  final DevTool tool;
  final bool selected, compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final color = selected ? colors.primary : colors.onSurfaceVariant;
    return Tooltip(
      message: tool.label,
      waitDuration: const Duration(milliseconds: 350),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 6, vertical: 2),
        child: Material(
          color: selected
              ? colors.primary.withValues(alpha: 0.12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Column(
                children: [
                  Icon(tool.icon, size: 20, color: color),
                  if (!compact) const SizedBox(height: 3),
                  if (!compact)
                    Text(
                      tool.label,
                      maxLines: 1,
                      overflow: TextOverflow.fade,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: 11,
                        color: color,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
