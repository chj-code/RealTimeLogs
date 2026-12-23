import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/app_toast.dart';
import 'tool_labels.dart';

part 'net_log.dart';
part 'timing_ui.dart';

/// 主题里按钮的最小尺寸是整行宽，放进 Row 会得到无限宽约束，这里统一收窄。
const _compactSize = Size(0, 36);

class NetButton extends StatelessWidget {
  const NetButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.primary = true,
    this.busy = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool primary;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final child = busy
        ? const SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : icon == null
        ? null
        : Icon(icon, size: 16);
    final text = Text(label);
    final style = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(_compactSize),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 14),
      ),
    );
    if (primary) {
      return child == null
          ? FilledButton(onPressed: onPressed, style: style, child: text)
          : FilledButton.icon(
              onPressed: onPressed,
              style: style,
              icon: child,
              label: text,
            );
    }
    return child == null
        ? OutlinedButton(onPressed: onPressed, style: style, child: text)
        : OutlinedButton.icon(
            onPressed: onPressed,
            style: style,
            icon: child,
            label: text,
          );
  }
}

class NetField extends StatelessWidget {
  const NetField({
    super.key,
    required this.controller,
    required this.label,
    this.width = 200,
    this.hint,
    this.onSubmitted,
    this.enabled = true,
    this.obscure = false,
    this.maxLines = 1,
  });

  final TextEditingController controller;
  final String label;
  final double? width;
  final String? hint;
  final ValueChanged<String>? onSubmitted;
  final bool enabled;
  final bool obscure;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    return obscure
        ? _PasswordField(key: ObjectKey(controller), field: this)
        : _buildField();
  }

  Widget _buildField({bool reveal = false, VoidCallback? toggle}) {
    final field = TextField(
      controller: controller,
      enabled: enabled,
      obscureText: obscure && !reveal,
      autocorrect: !obscure,
      enableSuggestions: !obscure,
      maxLines: maxLines,
      onSubmitted: onSubmitted,
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        labelText: label,
        suffixIcon: toggle == null
            ? null
            : IconButton(
                tooltip: reveal ? '隐藏明文' : '显示明文',
                icon: Icon(
                  reveal
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 17,
                ),
                onPressed: enabled ? toggle : null,
              ),
        hintText: hint,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
      ),
    );
    return width == null ? field : SizedBox(width: width, child: field);
  }
}

class _PasswordField extends StatefulWidget {
  const _PasswordField({super.key, required this.field});
  final NetField field;
  @override
  State<_PasswordField> createState() => _PasswordFieldState();
}

class _PasswordFieldState extends State<_PasswordField> {
  bool _reveal = false;
  @override
  Widget build(BuildContext context) => widget.field._buildField(
    reveal: _reveal,
    toggle: () => setState(() => _reveal = !_reveal),
  );
}

class NetDropdown<T> extends StatelessWidget {
  const NetDropdown({
    super.key,
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
    this.width = 140,
  });

  final String label;
  final T value;
  final Map<T, String> items;
  final ValueChanged<T>? onChanged;
  final double width;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: DropdownButtonFormField<T>(
      initialValue: value,
      isDense: true,
      isExpanded: true,
      style: Theme.of(context).textTheme.bodyMedium!.copyWith(
        fontSize: 13,
        color: Theme.of(context).colorScheme.onSurface,
      ),
      decoration: InputDecoration(
        labelText: label,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
      ),
      items: [
        for (final entry in items.entries)
          DropdownMenuItem(
            value: entry.key,
            child: Text(entry.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (value) {
              // T 可空时（如 TraceLayer?）null 是合法选项，例如「全部」。
              if (value is T) onChanged!(value);
            },
    ),
  );
}

enum NetState { idle, running, ok, warn, error, timeout }

class NetStatus {
  const NetStatus(this.state, this.text);
  const NetStatus.idle(this.text) : state = NetState.idle;
  const NetStatus.running(this.text) : state = NetState.running;
  const NetStatus.ok(this.text) : state = NetState.ok;
  const NetStatus.warn(this.text) : state = NetState.warn;
  const NetStatus.error(this.text) : state = NetState.error;

  final NetState state;
  final String text;
}

Color netStateColor(BuildContext context, NetState state) {
  final scheme = Theme.of(context).colorScheme;
  final dark = scheme.brightness == Brightness.dark;
  return switch (state) {
    NetState.idle => scheme.onSurfaceVariant,
    NetState.running => scheme.primary,
    NetState.ok => dark ? const Color(0xFF4ADE80) : const Color(0xFF126D35),
    NetState.warn => dark ? const Color(0xFFD8B4FE) : const Color(0xFF7138AD),
    NetState.timeout =>
      dark ? const Color(0xFFFDBA74) : const Color(0xFFA34405),
    NetState.error => dark ? const Color(0xFFFF8187) : const Color(0xFFBE2636),
  };
}

/// 醒目的状态胶囊：运行中带转圈，成功、警告、失败用不同颜色和图标。
class NetStatusChip extends StatelessWidget {
  const NetStatusChip(this.status, {super.key, this.compact = false});

  final NetStatus status;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final state = NetLog.status(status);
    final color = netStateColor(context, state);
    final icon = switch (state) {
      NetState.timeout => Icons.schedule,
      NetState.idle => Icons.radio_button_unchecked,
      NetState.running => null,
      NetState.ok => Icons.check_circle,
      NetState.warn => Icons.warning_amber_rounded,
      NetState.error => Icons.error,
    };
    final size = compact ? 12.0 : 14.0;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 3 : 5,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon == null
              ? SizedBox.square(
                  dimension: size - 2,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: color,
                  ),
                )
              : Icon(icon, size: size, color: color),
          SizedBox(width: compact ? 5 : 6),
          Flexible(
            child: Text(
              status.text,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 11 : 12.5,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 错误或提示横幅，比单行红字更醒目。
class NetBanner extends StatelessWidget {
  const NetBanner(
    this.text, {
    super.key,
    this.state = NetState.error,
    this.onClose,
  });

  final String text;
  final NetState state;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final tone = state == NetState.error ? NetLog.failure(text) : state;
    final color = netStateColor(context, tone);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(
            tone == NetState.timeout
                ? Icons.schedule
                : state == NetState.error
                ? Icons.error_outline
                : state == NetState.warn
                ? Icons.warning_amber_rounded
                : Icons.info_outline,
            size: 18,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              text,
              style: TextStyle(fontSize: 12.5, color: color, height: 1.4),
            ),
          ),
          if (onClose != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 16,
              tooltip: '关闭',
              onPressed: onClose,
              icon: Icon(Icons.close, color: color),
            ),
        ],
      ),
    );
  }
}

/// 可拖动分隔条调整两块区域的大小，双击分隔条恢复默认比例。
class NetSplit extends StatefulWidget {
  const NetSplit({
    super.key,
    required this.first,
    required this.second,
    this.axis = Axis.vertical,
    this.initial = 0.5,
    this.initialExtent,
    this.collapsedFirst,
    this.minFirst = 80,
    this.minSecond = 80,
  });

  static const handleExtent = 12.0;
  static const collapsedGap = 6.0;
  final Widget first;
  final Widget second;
  final Axis axis;

  /// 第一块占可用空间的比例。
  final double initial;

  /// 指定时优先使用此宽度或高度，用户拖动后仍按比例调整。
  final double? initialExtent;

  /// 收起时使用固定尺寸的替代栏，保留原拖动比例及第二栏的状态。
  final Widget? collapsedFirst;
  final double minFirst;
  final double minSecond;

  @override
  State<NetSplit> createState() => _NetSplitState();
}

class _NetSplitState extends State<NetSplit> {
  double? _fraction;
  bool _hover = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final vertical = widget.axis == Axis.vertical;
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = vertical ? constraints.maxHeight : constraints.maxWidth;
        final available = max(0.0, total - NetSplit.handleExtent);
        final lower = min(widget.minFirst, available);
        final upper = max(lower, available - widget.minSecond);
        final initial = widget.initialExtent ?? available * widget.initial;
        final size = (_fraction == null ? initial : available * _fraction!)
            .clamp(lower, upper);
        final active = _hover || _dragging;
        final handle = MouseRegion(
          cursor: vertical
              ? SystemMouseCursors.resizeRow
              : SystemMouseCursors.resizeColumn,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => setState(() => _dragging = true),
            onPanEnd: (_) => setState(() => _dragging = false),
            onPanCancel: () => setState(() => _dragging = false),
            onPanUpdate: (d) {
              if (available <= 0) return;
              final delta = vertical ? d.delta.dy : d.delta.dx;
              setState(
                () => _fraction =
                    ((size + delta).clamp(lower, upper)) / available,
              );
            },
            onDoubleTap: () => setState(() => _fraction = null),
            child: SizedBox(
              width: vertical ? double.infinity : NetSplit.handleExtent,
              height: vertical ? NetSplit.handleExtent : double.infinity,
              child: Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  width: vertical ? (active ? 56 : 36) : 4,
                  height: vertical ? 4 : (active ? 56 : 36),
                  decoration: BoxDecoration(
                    color: active
                        ? scheme.primary
                        : scheme.outline.withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
          ),
        );
        return Flex(
          direction: widget.axis,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            widget.collapsedFirst ??
                SizedBox(
                  width: vertical ? null : size,
                  height: vertical ? size : null,
                  child: widget.first,
                ),
            if (widget.collapsedFirst == null)
              handle
            else
              const SizedBox.square(dimension: NetSplit.collapsedGap),
            Expanded(child: widget.second),
          ],
        );
      },
    );
  }
}

/// 工具页统一外框：标题与状态、说明、操作区与内容区。
class NetToolFrame extends StatelessWidget {
  const NetToolFrame({
    super.key,
    required this.title,
    required this.description,
    required this.controls,
    required this.child,
    this.status,
    this.action,
  });

  final String title;
  final String description;
  final List<Widget> controls;
  final Widget child;
  final NetStatus? status;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                netToolLabel(title),
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (status != null) ...[
                const SizedBox(width: 12),
                Flexible(
                  fit: action == null ? FlexFit.loose : FlexFit.tight,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    widthFactor: 1,
                    child: SelectionArea(child: NetStatusChip(status!)),
                  ),
                ),
              ],
              if (action != null) ...[
                if (status == null) const Spacer(),
                const SizedBox(width: 10),
                action!,
              ],
            ],
          ),
          const SizedBox(height: 4),
          SelectionArea(
            child: Text(
              description,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 14),
          if (controls.isNotEmpty) ...[
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: controls,
            ),
            const SizedBox(height: 14),
          ],
          Expanded(child: SelectionArea(child: child)),
        ],
      ),
    );
  }
}

class NetPanel extends StatelessWidget {
  const NetPanel({super.key, required this.child, this.padding = 12});

  final Widget child;
  final double padding;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.all(padding),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outline.withValues(alpha: 0.7)),
      ),
      child: child,
    );
  }
}

class NetStat extends StatelessWidget {
  const NetStat(
    this.label,
    this.value, {
    super.key,
    this.color,
    this.help,
    this.timing,
  });
  NetStat.timed(this.label, TimingValue duration, {super.key, this.help})
    : value = duration.text,
      color = null,
      timing = duration;
  final TimingValue? timing;
  final String? help;

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (timing != null)
                IconButton(
                  tooltip: help ?? '了解$label耗时范围',
                  constraints: const BoxConstraints.tightFor(
                    width: 24,
                    height: 22,
                  ),
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.help_outline,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                    semanticLabel: '了解$label',
                  ),
                  onPressed: () => showTimingGuide(
                    context,
                    [timing!.kind],
                    title: label,
                    help: help,
                  ),
                )
              else if (help != null)
                Tooltip(
                  message: help!,
                  child: IconButton(
                    constraints: const BoxConstraints.tightFor(
                      width: 24,
                      height: 22,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.help_outline,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                      semanticLabel: '了解$label',
                    ),
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: Text(label),
                        content: SizedBox(
                          width: 390,
                          child: SelectionArea(child: Text(help!)),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: const Text('知道了'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: color ?? timing?.color(context),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// 可选中、可一键复制的等宽文本块。
class NetTextBlock extends StatelessWidget {
  const NetTextBlock(
    this.text, {
    super.key,
    this.placeholder = '暂无内容',
    this.lineState,
    this.onClear,
  });

  final String text;
  final String placeholder;
  final LogLineState? lineState;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = TextStyle(
      fontFamily: 'Menlo',
      fontFamilyFallback: const ['Consolas', 'monospace'],
      fontSize: 12,
      height: 1.45,
      color: text.isEmpty ? scheme.onSurfaceVariant : scheme.onSurface,
    );
    return NetPanel(
      padding: 0,
      child: Stack(
        children: [
          Positioned.fill(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: text.isEmpty || lineState == null
                  ? SelectableText(
                      text.isEmpty ? placeholder : text,
                      style: style,
                    )
                  : SelectableText.rich(
                      netLogSpan(context, text, lineState!),
                      style: style,
                    ),
            ),
          ),
          if (text.isNotEmpty)
            Positioned(
              right: 6,
              top: 6,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (onClear != null)
                    IconButton(
                      tooltip: '清除',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.delete_outline, size: 16),
                      onPressed: onClear,
                    ),
                  IconButton(
                    tooltip: '复制',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.copy, size: 16),
                    onPressed: () => copyText(context, text),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 仅在所选记录持有焦点时处理复制，避免影响分屏另一侧和文本输入框。
class SelectionCopyShortcuts extends StatelessWidget {
  const SelectionCopyShortcuts({
    super.key,
    this.focusNode,
    this.autofocus = false,
    required this.onCopy,
    required this.child,
  });
  final FocusNode? focusNode;
  final bool autofocus;
  final VoidCallback? onCopy;
  final Widget child;

  static const _copy = [
    SingleActivator(
      LogicalKeyboardKey.keyC,
      control: true,
      includeRepeats: false,
    ),
    SingleActivator(LogicalKeyboardKey.keyC, meta: true, includeRepeats: false),
    SingleActivator(
      LogicalKeyboardKey.insert,
      control: true,
      includeRepeats: false,
    ),
  ];

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focusNode,
    autofocus: autofocus,
    skipTraversal: true,
    onKeyEvent: (node, event) {
      if (!node.hasPrimaryFocus ||
          onCopy == null ||
          !_copy.any((key) => key.accepts(event, HardwareKeyboard.instance))) {
        return KeyEventResult.ignored;
      }
      onCopy!();
      return KeyEventResult.handled;
    },
    child: child,
  );
}

Future<void> copyText(BuildContext context, String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) AppToast.show(context, '已复制');
  } catch (_) {
    if (context.mounted) AppToast.show(context, '复制失败，请稍后重试');
  }
}

/// 取必填输入，为空时提示并返回 null。
String? requireInput(
  BuildContext context,
  TextEditingController controller,
  String name,
) {
  final value = controller.text.trim();
  if (value.isNotEmpty) return value;
  AppToast.show(context, '请输入$name');
  return null;
}

String fmtMs(double? ms) => ms == null
    ? '—'
    : ms >= 100
    ? '${ms.round()} ms'
    : '${ms.toStringAsFixed(1)} ms';

String _axisLabel(double value) => value == value.roundToDouble()
    ? '${value.round()}'
    : value.toStringAsFixed(1);

TextStyle _axisStyle(BuildContext context) =>
    Theme.of(context).textTheme.labelSmall!.copyWith(
      fontSize: 10,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );

/// 吞吐量折线，用于测速。
class ThroughputChart extends StatelessWidget {
  const ThroughputChart({super.key, required this.series, this.height = 160});

  final Map<Color, List<Offset>> series;

  /// 为空时撑满父级，需放在有界约束内。
  final double? height;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: height,
      child: CustomPaint(
        painter: _ThroughputPainter(
          series,
          scheme.outline,
          _axisStyle(context),
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _ThroughputPainter extends CustomPainter {
  _ThroughputPainter(this.series, this.grid, this.text);

  final Map<Color, List<Offset>> series;
  final Color grid;
  final TextStyle text;

  @override
  void paint(Canvas canvas, Size size) {
    const left = 44.0;
    final points = series.values.expand((s) => s);
    final maxX = points.isEmpty
        ? 10.0
        : max(10.0, points.map((p) => p.dx).reduce(max));
    final maxY = points.isEmpty
        ? 100.0
        : _LatencyPainter._niceCeil(
            max(10, points.map((p) => p.dy).reduce(max) * 1.15),
          );
    final gridPaint = Paint()
      ..color = grid.withValues(alpha: 0.6)
      ..strokeWidth = 1;
    for (var i = 0; i <= 4; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(Offset(left, y), Offset(size.width, y), gridPaint);
      final label = TextPainter(
        text: TextSpan(text: _axisLabel(maxY * (4 - i) / 4), style: text),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(
        canvas,
        Offset(
          left - 6 - label.width,
          (y - label.height / 2).clamp(0, size.height - label.height),
        ),
      );
    }
    final width = size.width - left;
    for (final entry in series.entries) {
      if (entry.value.length < 2) continue;
      final path = Path();
      for (var i = 0; i < entry.value.length; i++) {
        final p = entry.value[i];
        final o = Offset(
          left + width * p.dx / maxX,
          size.height - size.height * (p.dy / maxY).clamp(0, 1),
        );
        i == 0 ? path.moveTo(o.dx, o.dy) : path.lineTo(o.dx, o.dy);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = entry.key
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ThroughputPainter old) => true;
}

/// 简单表格：表头固定，行可滚动。
class NetTable extends StatelessWidget {
  const NetTable({
    super.key,
    required this.columns,
    required this.rows,
    this.flex,
    this.rowColors,
    this.cellColor,
    this.onRowTap,
    this.selected,
    this.empty = '暂无数据',
  });

  final List<String> columns;
  final List<List<String>> rows;
  final List<int>? flex;
  final List<Color?>? rowColors;
  final Color? Function(int row, int column)? cellColor;
  final ValueChanged<int>? onRowTap;
  final int? selected;
  final String empty;

  @override
  Widget build(BuildContext context) => NetColumnResize(
    flex: [for (var i = 0; i < columns.length; i++) flex?[i] ?? 1],
    builder: (context, flex, header) => _build(context, flex, header),
  );

  Widget _build(
    BuildContext context,
    List<int> flex,
    Widget Function(Widget) header,
  ) {
    final scheme = Theme.of(context).colorScheme;
    Widget row(List<String> cells, {bool header = false, int index = 0}) => Row(
      children: [
        for (var i = 0; i < columns.length; i++)
          Expanded(
            flex: flex[i],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
              child: Text(
                i < cells.length ? cells[i] : '',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: header ? FontWeight.w600 : FontWeight.w400,
                  color: header
                      ? scheme.onSurfaceVariant
                      : cellColor?.call(index, i),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
      ],
    );
    return NetPanel(
      padding: 0,
      child: Column(
        children: [
          header(row(columns, header: true)),
          Divider(height: 1, color: scheme.outline),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text(
                      empty,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: rows.length,
                    itemExtent: 32,
                    itemBuilder: (context, index) {
                      final color = selected == index
                          ? scheme.primary.withValues(alpha: 0.14)
                          : rowColors?[index];
                      return Material(
                        color: color ?? Colors.transparent,
                        child: InkWell(
                          onTap: onRowTap == null
                              ? null
                              : () => onRowTap!(index),
                          child: row(rows[index], index: index),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// 按比例分配列宽的表格：拖动表头的列分隔线在相邻两列之间调整宽度，双击恢复默认。
/// [builder] 拿到当前比例，并用 `header` 包住表头行以放置拖动手柄。
class NetColumnResize extends StatefulWidget {
  const NetColumnResize({
    super.key,
    required this.flex,
    required this.builder,
    this.minWidth = 32,
  });

  final List<int> flex;
  final Widget Function(
    BuildContext context,
    List<int> flex,
    Widget Function(Widget header) header,
  )
  builder;
  final double minWidth;

  @override
  State<NetColumnResize> createState() => _NetColumnResizeState();
}

class _NetColumnResizeState extends State<NetColumnResize> {
  late List<double> _weights = _defaults();

  List<double> _defaults() => [for (final f in widget.flex) f.toDouble()];

  @override
  void didUpdateWidget(NetColumnResize old) {
    super.didUpdateWidget(old);
    if (!_sameFlex(old.flex, widget.flex)) _weights = _defaults();
  }

  static bool _sameFlex(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _drag(int boundary, double dx, double width) {
    final total = _weights.fold<double>(0, (s, w) => s + w);
    final min = widget.minWidth * total / width;
    final left = _weights[boundary], right = _weights[boundary + 1];
    if (width <= 0 || left + right <= 2 * min) return;
    final delta = (dx * total / width).clamp(min - left, right - min);
    if (delta == 0) return;
    setState(() {
      _weights[boundary] = left + delta;
      _weights[boundary + 1] = right - delta;
    });
  }

  Widget _header(Widget child) => LayoutBuilder(
    builder: (context, box) {
      final width = box.maxWidth;
      final total = _weights.fold<double>(0, (s, w) => s + w);
      if (!width.isFinite || total <= 0) return child;
      var x = 0.0;
      return Stack(
        clipBehavior: Clip.none,
        children: [
          child,
          for (var i = 0; i < _weights.length - 1; i++)
            Positioned(
              left: (x += _weights[i] / total * width) - 5,
              top: 0,
              bottom: 0,
              width: 10,
              child: NetColumnHandle(
                onDrag: (dx) => _drag(i, dx, width),
                onReset: () => setState(() => _weights = _defaults()),
              ),
            ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) => widget.builder(context, [
    for (final w in _weights) max(1, (w * 1000).round()),
  ], _header);
}

/// 表头列分隔线上的拖动手柄。
class NetColumnHandle extends StatefulWidget {
  const NetColumnHandle({
    super.key,
    required this.onDrag,
    required this.onReset,
  });

  final ValueChanged<double> onDrag;
  final VoidCallback onReset;

  @override
  State<NetColumnHandle> createState() => _NetColumnHandleState();
}

class _NetColumnHandleState extends State<NetColumnHandle> {
  bool _hover = false, _dragging = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = _hover || _dragging;
    return Tooltip(
      message: '拖动调整列宽，双击恢复',
      waitDuration: const Duration(milliseconds: 800),
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragStart: (_) => setState(() => _dragging = true),
          onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
          onHorizontalDragEnd: (_) => setState(() => _dragging = false),
          onHorizontalDragCancel: () => setState(() => _dragging = false),
          onDoubleTap: widget.onReset,
          child: Center(
            child: Container(
              width: active ? 2 : 1,
              margin: EdgeInsets.symmetric(vertical: active ? 3 : 8),
              color: active
                  ? scheme.primary
                  : scheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
        ),
      ),
    );
  }
}

String errorText(Object error) {
  final text = error.toString();
  return text
      .replaceFirst(
        RegExp(
          r'^(Exception|SocketException|StateError|FormatException|TimeoutException|HttpException|Bad state): ?',
        ),
        '',
      )
      .trim();
}

/// 输入以秒展示，内部始终使用整毫秒。也接受明确标注的毫秒值。
int? parseNetMilliseconds(String input) {
  final text = input.trim().toLowerCase();
  final ms = RegExp(r'^(\d+)\s*(?:ms|毫秒)$').firstMatch(text);
  if (ms != null) return int.tryParse(ms[1]!);
  final seconds = RegExp(r'^(\d+|\d*\.\d{1,3})\s*(?:s|秒)?$').firstMatch(text);
  if (seconds == null) return null;
  final parts = seconds[1]!.split('.');
  return int.tryParse(
    parts.first + (parts.length == 1 ? '000' : parts.last.padRight(3, '0')),
  );
}

String netSeconds(int ms) =>
    (ms / 1000).toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');

/// 统一输入、预设与范围校验；调用方在开始时读取快照。
class NetNumber extends TextEditingController {
  NetNumber(
    this.label,
    String initial,
    this.min,
    this.max,
    this.presets, {
    this.seconds = false,
    this.zeroLabel,
  }) : super(text: initial);
  NetNumber.time(
    String label,
    String initial, {
    int min = 100,
    int max = 60000,
    String? zeroLabel,
    List<String> presets = const [
      '0.25',
      '0.5',
      '1',
      '2',
      '5',
      '10',
      '15',
      '30',
    ],
  }) : this(
         label,
         initial,
         min,
         max,
         presets,
         seconds: true,
         zeroLabel: zeroLabel,
       );
  final String label;
  final int min, max;
  final List<String> presets;
  final bool seconds;
  final String? zeroLabel;
  String get range => seconds
      ? '${netSeconds(min)}–${netSeconds(max)} 秒，最多 3 位小数，也可填 500ms'
      : '$min–$max 的整数';
  int? get parsed => _parse(text.trim());
  int? _parse(String input) {
    final value = seconds
        ? parseNetMilliseconds(input)
        : RegExp(r'^\d+$').hasMatch(input)
        ? int.tryParse(input)
        : null;
    if (value == 0 && zeroLabel != null) return 0;
    return value != null && value >= min && value <= max ? value : null;
  }

  String get instruction =>
      '$label 请输入$range${zeroLabel == null ? "" : "，0 表示$zeroLabel"}';
  int? read(BuildContext context) {
    final value = parsed;
    if (value == null) AppToast.show(context, instruction);
    return value;
  }

  Widget field({
    required bool enabled,
    double width = 125,
    String? hint,
    ValueChanged<String>? onSubmitted,
  }) {
    final unit = seconds ? '（秒）' : '';
    final choices = [
      if (zeroLabel != null) '0',
      ...presets.where((option) => _parse(option) != null),
    ];
    return SizedBox(
      width: width,
      child: Tooltip(
        message: instruction,
        child: TextField(
          controller: this,
          enabled: enabled,
          onSubmitted: onSubmitted,
          keyboardType: TextInputType.numberWithOptions(decimal: seconds),
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(
            labelText: '$label$unit',
            hintText: hint,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
            suffixIconConstraints: const BoxConstraints.tightFor(
              width: 30,
              height: 34,
            ),
            suffixIcon: PopupMenuButton<String>(
              enabled: enabled,
              tooltip: '选择$label',
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.arrow_drop_down, size: 19),
              onSelected: (v) {
                if (enabled) {
                  value = TextEditingValue(
                    text: v,
                    selection: TextSelection.collapsed(offset: v.length),
                  );
                }
              },
              itemBuilder: (_) => [
                for (final v in choices)
                  PopupMenuItem(
                    value: v,
                    child: Text(
                      v == '0' && zeroLabel != null
                          ? '0 · $zeroLabel'
                          : seconds
                          ? '$v 秒'
                          : v,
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

/// 每次等待上次发送结束，避免 UDP 解析域名时堆积定时回调。
class TimedSend {
  Timer? _timer;
  bool get active => _timer != null;
  void cancel() {
    _timer?.cancel();
    _timer = null;
  }

  void start(
    Duration interval,
    int count,
    FutureOr<bool> Function() send,
    VoidCallback finished,
  ) {
    cancel();
    var sent = 0;
    var pending = false;
    _timer = Timer.periodic(interval, (timer) async {
      if (pending) return;
      pending = true;
      final ok = await send();
      pending = false;
      if (!timer.isActive) return;
      sent++;
      if (!ok || sent == count) {
        cancel();
        finished();
      }
    });
  }
}
