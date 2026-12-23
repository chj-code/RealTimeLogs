import 'dart:math';

import 'package:flutter/material.dart';

import 'panel_window.dart';

/// 页面在 Stack 中的顺序保持不变。切换分屏、拖动和交换位置只改变约束，
/// 避免重建 WebView、串口采集器、长连接以及正在编辑的控制器。
class PanelWorkspace extends StatefulWidget {
  const PanelWorkspace({
    super.key,
    required this.pages,
    required this.active,
    required this.first,
    required this.second,
    required this.axis,
    required this.onSelect,
    required this.onReplace,
    required this.onOpen,
    required this.onClose,
  });
  final Map<ConsolePanel, Widget> pages;
  final ConsolePanel active, first;
  final ConsolePanel? second;
  final Axis axis;
  final ValueChanged<ConsolePanel> onSelect, onOpen, onClose;
  final void Function(ConsolePanel current, ConsolePanel next) onReplace;

  @override
  State<PanelWorkspace> createState() => _PanelWorkspaceState();
}

class _PanelWorkspaceState extends State<PanelWorkspace> {
  double _horizontal = 0.5, _vertical = 0.5;
  bool _dragging = false;

  Widget _header(ConsolePanel panel) {
    final colors = Theme.of(context).colorScheme;
    final selected = widget.active == panel;
    final other = panel == widget.first ? widget.second : widget.first;
    return Material(
      color: selected
          ? colors.primaryContainer
          : colors.surfaceContainerHighest,
      child: SizedBox(
        height: 32,
        child: Row(
          children: [
            const SizedBox(width: 4),
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: MenuAnchor(
                  alignmentOffset: const Offset(0, 2),
                  menuChildren: [
                    for (final choice in widget.pages.keys)
                      MenuItemButton(
                        onPressed: choice == other || choice == panel
                            ? null
                            : () => widget.onReplace(panel, choice),
                        leadingIcon: choice == panel
                            ? Icon(Icons.check, size: 16, color: colors.primary)
                            : const SizedBox.square(dimension: 16),
                        trailingIcon: choice == other
                            ? const Text('另一侧', style: TextStyle(fontSize: 11))
                            : null,
                        child: Text(choice.label),
                      ),
                  ],
                  builder: (context, controller, child) => Tooltip(
                    message: '切换此面板',
                    child: TextButton(
                      onPressed: () => controller.isOpen
                          ? controller.close()
                          : controller.open(),
                      style: TextButton.styleFrom(
                        foregroundColor: selected
                            ? colors.onPrimaryContainer
                            : colors.onSurface,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              panel.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Icon(
                            controller.isOpen
                                ? Icons.arrow_drop_up
                                : Icons.arrow_drop_down,
                            size: 16,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: '独立打开${panel.label}',
              icon: const Icon(Icons.open_in_new, size: 15),
              visualDensity: VisualDensity.compact,
              onPressed: () => widget.onOpen(panel),
            ),
            IconButton(
              tooltip: '关闭此分屏',
              icon: const Icon(Icons.close, size: 16),
              visualDensity: VisualDensity.compact,
              onPressed: () => widget.onClose(panel),
            ),
          ],
        ),
      ),
    );
  }

  Widget _page(
    ConsolePanel panel,
    Widget content,
    bool split,
    double width,
    double height,
  ) {
    // Flutter 表单有最小排版尺寸。小分屏允许平移查看，网页由自身的响应式布局处理。
    final form =
        panel == ConsolePanel.network ||
        panel == ConsolePanel.protocols ||
        panel == ConsolePanel.notes ||
        panel == ConsolePanel.translation;
    final minWidth = switch (panel) {
      ConsolePanel.notes => 340.0,
      ConsolePanel.network => 920.0,
      _ => 800.0,
    };
    final minHeight = panel == ConsolePanel.notes ? 300.0 : 540.0;
    final bodyHeight = max(0.0, height - (split ? 32 : 0));
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (widget.active != panel) widget.onSelect(panel);
      },
      child: Column(
        children: [
          SizedBox(
            height: split ? 32 : 0,
            child: split ? _header(panel) : null,
          ),
          Expanded(
            child: form
                ? SingleChildScrollView(
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    child: SingleChildScrollView(
                      primary: false,
                      child: SizedBox(
                        width: split ? max(width, minWidth) : width,
                        height: split ? max(bodyHeight, minHeight) : bodyHeight,
                        child: content,
                      ),
                    ),
                  )
                : content,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final split = widget.second != null;
      final horizontal = widget.axis == Axis.horizontal;
      final size = c.biggest;
      const divider = 12.0;
      final available = max(
        0.0,
        (horizontal ? size.width : size.height) - divider,
      );
      final minSize = min(available * 0.32, horizontal ? 330.0 : 175.0);
      final offset = (available * (horizontal ? _horizontal : _vertical)).clamp(
        minSize,
        available - minSize,
      );
      void resize(double value) => setState(() {
        if (horizontal) {
          _horizontal = value;
        } else {
          _vertical = value;
        }
      });
      Rect rect(ConsolePanel panel) {
        if (!split || panel != widget.first && panel != widget.second) {
          return Offset.zero & size;
        }
        final a = panel == widget.first;
        final start = a ? 0.0 : offset + divider;
        final extent = a ? offset : available - offset;
        return horizontal
            ? Rect.fromLTWH(start, 0, extent, size.height)
            : Rect.fromLTWH(0, start, size.width, extent);
      }

      final colors = Theme.of(context).colorScheme;
      return Stack(
        children: [
          for (final entry in widget.pages.entries)
            Positioned.fromRect(
              key: ValueKey(entry.key),
              rect: rect(entry.key),
              child: Offstage(
                offstage:
                    entry.key != widget.first && entry.key != widget.second,
                child: ExcludeFocus(
                  excluding:
                      entry.key != widget.first && entry.key != widget.second,
                  child: ClipRect(
                    child: _page(
                      entry.key,
                      entry.value,
                      split &&
                          (entry.key == widget.first ||
                              entry.key == widget.second),
                      rect(entry.key).width,
                      rect(entry.key).height,
                    ),
                  ),
                ),
              ),
            ),
          if (split)
            Positioned(
              left: horizontal ? offset : 0,
              top: horizontal ? 0 : offset,
              width: horizontal ? divider : size.width,
              height: horizontal ? size.height : divider,
              child: MouseRegion(
                cursor: horizontal
                    ? SystemMouseCursors.resizeColumn
                    : SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  key: const ValueKey('workspace-divider'),
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => resize(0.5),
                  onPanStart: (_) => setState(() => _dragging = true),
                  onPanUpdate: (event) {
                    if (available <= 0) return;
                    final delta = horizontal ? event.delta.dx : event.delta.dy;
                    final current =
                        available * (horizontal ? _horizontal : _vertical);
                    resize(
                      (current.clamp(minSize, available - minSize) + delta)
                              .clamp(minSize, available - minSize) /
                          available,
                    );
                  },
                  onPanCancel: () => setState(() => _dragging = false),
                  onPanEnd: (_) => setState(() => _dragging = false),
                  child: ColoredBox(
                    color: _dragging
                        ? colors.primaryContainer
                        : colors.surfaceContainer,
                    child: Center(
                      child: Container(
                        width: horizontal ? 4 : 46,
                        height: horizontal ? 46 : 4,
                        decoration: BoxDecoration(
                          color: _dragging ? colors.primary : colors.outline,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}
