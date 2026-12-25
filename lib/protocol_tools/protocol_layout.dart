import 'package:flutter/material.dart';
import '../shared/note_actions.dart';

import '../shared/diagnostics/ui/net_ui.dart';

/// 仅折叠操作区，连接、订阅和定时任务仍由各协议页面维护。
class ProtocolToolbar extends StatefulWidget {
  const ProtocolToolbar({super.key, required this.status, required this.child});
  final NetStatus status;
  final Widget child;

  @override
  State<ProtocolToolbar> createState() => _ProtocolToolbarState();
}

class _ProtocolToolbarState extends State<ProtocolToolbar> {
  bool _collapsed = false;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        IconButton(
          tooltip: _collapsed ? '展开操作栏' : '收起操作栏',
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(
            width: 28,
            height: _collapsed ? 24 : 38,
          ),
          icon: Icon(
            _collapsed
                ? Icons.keyboard_double_arrow_down
                : Icons.keyboard_double_arrow_up,
            size: 18,
          ),
          onPressed: () => setState(() => _collapsed = !_collapsed),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: _collapsed
              ? Align(
                  alignment: Alignment.centerLeft,
                  child: Tooltip(
                    message: widget.status.text,
                    child: NetStatusChip(widget.status, compact: true),
                  ),
                )
              : widget.child,
        ),
      ],
    );
  }
}

class ProtocolFrame extends StatelessWidget {
  const ProtocolFrame({
    super.key,
    required this.title,
    required this.description,
    required this.status,
    required this.action,
    required this.stats,
    required this.controls,
    required this.child,
  });
  final String title, description, stats;
  final NetStatus status;
  final Widget action, child;
  final List<Widget> controls;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ProtocolToolbar(
            status: status,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Tooltip(
                      message: description,
                      child: Icon(
                        Icons.help_outline,
                        size: 16,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Tooltip(
                          message: status.text,
                          child: NetStatusChip(status, compact: true),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Tooltip(
                        message: stats,
                        child: Text(
                          stats,
                          textAlign: TextAlign.end,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(width: 120, child: action),
                  ],
                ),
                const SizedBox(height: 5),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  primary: false,
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(spacing: 10, children: controls),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class ProtocolMessages extends StatefulWidget {
  const ProtocolMessages({
    super.key,
    required this.messages,
    required this.sender,
    required this.repeating,
  });
  final Widget messages, sender;
  final bool repeating;
  @override
  State<ProtocolMessages> createState() => _ProtocolMessagesState();
}

class _ProtocolMessagesState extends State<ProtocolMessages> {
  bool _expanded = true;
  final _messages = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final messages = KeyedSubtree(key: _messages, child: widget.messages);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: !_expanded
              ? messages
              : NetSplit(
                  initial: 0.66,
                  minFirst: 100,
                  minSecond: 128,
                  first: messages,
                  second: widget.sender,
                ),
        ),
        Row(
          children: [
            TextButton.icon(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: Icon(
                _expanded ? Icons.expand_more : Icons.expand_less,
                size: 18,
              ),
              label: Text(_expanded ? '收起发送面板' : '展开发送面板'),
              onPressed: () => setState(() => _expanded = !_expanded),
            ),
            if (widget.repeating)
              const NetStatusChip(NetStatus.ok('定时发送中'), compact: true),
          ],
        ),
      ],
    );
  }
}

class ProtocolRail extends StatelessWidget {
  const ProtocolRail({super.key, required this.label, required this.onExpand});

  static const width = 32.0;
  final String label;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: width,
      child: Tooltip(
        message: '展开$label栏',
        child: Material(
          color: colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onExpand,
            child: Column(
              children: [
                const SizedBox(height: 12),
                Icon(
                  Icons.keyboard_double_arrow_right_rounded,
                  size: 18,
                  color: colors.primary,
                ),
                const SizedBox(height: 8),
                Text(
                  label.split('').join('\n'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurfaceVariant,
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

class ProtocolCollapseButton extends StatelessWidget {
  const ProtocolCollapseButton(this.label, this.onPressed, {super.key});
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '收起$label栏',
    icon: const Icon(Icons.keyboard_double_arrow_left_rounded, size: 18),
    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
    padding: EdgeInsets.zero,
    onPressed: onPressed,
  );
}

class MessageSelectionBar extends StatelessWidget {
  const MessageSelectionBar({
    super.key,
    required this.focusNode,
    required this.selected,
    required this.total,
    required this.onAll,
    this.onNote,
    required this.onCopy,
    required this.onCancel,
  });
  final FocusNode focusNode;
  final int selected, total;
  final ValueChanged<bool> onAll;
  final VoidCallback? onNote;
  final VoidCallback onCopy, onCancel;

  @override
  Widget build(BuildContext context) => SelectionCopyShortcuts(
    focusNode: focusNode,
    onCopy: selected == 0 ? null : onCopy,
    child: Row(
      children: [
        Checkbox(
          value: selected > 0 && selected == total,
          onChanged: (v) {
            focusNode.requestFocus();
            onAll(v!);
          },
        ),
        Expanded(
          child: Text(
            '全选 · 已选 $selected/$total',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        TextButton.icon(
          icon: const Icon(Icons.copy, size: 17),
          label: const Text('复制所选'),
          onPressed: selected == 0 ? null : onCopy,
        ),
        if (onNote != null)
          IconButton(
            tooltip: '发送到记事本',
            onPressed: selected > 0 ? onNote : null,
            icon: const Icon(Icons.note_add_outlined, size: 17),
            visualDensity: VisualDensity.compact,
          ),
        TextButton(onPressed: onCancel, child: const Text('取消')),
      ],
    ),
  );
}

/// TCP、UDP 和 WebSocket 都按时间正序保存，列表从底部开始显示。
class ProtocolLogList<T extends Object> extends StatefulWidget {
  const ProtocolLogList({
    super.key,
    required this.entries,
    required this.toolbar,
    required this.row,
    required this.format,
    this.empty = '暂无收发记录',
  });
  final List<T> entries;
  final Widget Function(Widget selectButton) toolbar;
  final Widget Function(T entry) row;
  final String Function(T entry) format;
  final String empty;
  @override
  State<ProtocolLogList<T>> createState() => _ProtocolLogListState<T>();
}

class _ProtocolLogListState<T extends Object>
    extends State<ProtocolLogList<T>> {
  final _focus = FocusNode();
  final _picked = Set<T>.identity();
  bool _multi = false;
  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _toggle(T entry) {
    _focus.requestFocus();
    setState(() {
      if (!_picked.add(entry)) _picked.remove(entry);
    });
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    if (_picked.isNotEmpty) _picked.retainAll(entries);
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_multi)
          MessageSelectionBar(
            focusNode: _focus,
            selected: _picked.length,
            total: entries.length,
            onAll: (v) => setState(() {
              _picked.clear();
              if (v) _picked.addAll(entries);
            }),
            onNote: () => captureNote(
              context,
              '协议消息',
              entries.where(_picked.contains).map(widget.format).join('\n\n'),
            ),
            onCopy: () => copyText(
              context,
              entries.where(_picked.contains).map(widget.format).join('\n\n'),
            ),
            onCancel: () => setState(() {
              _picked.clear();
              _multi = false;
            }),
          )
        else
          widget.toolbar(
            IconButton(
              tooltip: '多选消息',
              icon: const Icon(Icons.checklist, size: 18),
              visualDensity: VisualDensity.compact,
              onPressed: entries.isEmpty
                  ? null
                  : () => setState(() => _multi = true),
            ),
          ),
        const Divider(height: 1),
        Expanded(
          child: entries.isEmpty
              ? Center(
                  child: Text(
                    widget.empty,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(8),
                  itemCount: entries.length,
                  itemBuilder: (context, i) {
                    final entry = entries[entries.length - 1 - i];
                    final content = widget.row(entry);
                    if (!_multi) return content;
                    final picked = _picked.contains(entry);
                    return Material(
                      key: ObjectKey(entry),
                      color: picked
                          ? scheme.primaryContainer
                          : Colors.transparent,
                      child: InkWell(
                        onTap: () => _toggle(entry),
                        child: Row(
                          children: [
                            Checkbox(
                              value: picked,
                              onChanged: (_) => _toggle(entry),
                            ),
                            Expanded(child: IgnorePointer(child: content)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
