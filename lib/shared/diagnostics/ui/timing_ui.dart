part of 'net_ui.dart';

/// 单位均为毫秒。供定位慢阶段使用，不改变检测状态或超时设置。
enum TimingKind {
  rtt('网络往返 / TCP 连接', 100, 300),
  jitter('抖动', 20, 50),
  dns('DNS 解析', 50, 150),
  tls('TLS 握手', 200, 500),
  write('请求写入', 50, 200),
  wait('等待响应首字节', 300, 1000),
  ttfb('累计首字节 TTFB', 800, 1800),
  headers('接收响应头', 50, 200),
  body('接收响应体', 500, 2000),
  total('HTTP 总耗时 / 每跳', 1000, 3000),
  execution('Ping 命令执行', 200, 500);

  const TimingKind(this.label, this.good, this.slow);
  final String label;
  final int good, slow;

  String grade(double ms) => ms <= good
      ? '正常'
      : ms <= slow
      ? '偏慢'
      : '很慢';

  Color? color(BuildContext context, double? ms) {
    if (ms == null || !ms.isFinite || ms < 0) return null;
    if (ms <= good) return netStateColor(context, NetState.ok);
    if (ms > slow) return netStateColor(context, NetState.error);
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFFFC561)
        : const Color(0xFF995500);
  }
}

class TimingValue {
  const TimingValue(
    this.kind,
    this.ms, {
    this.empty = '—',
    this.measuredOnFailure = false,
  });

  /// 即使请求最终报错，这个阶段仍有独立测得的起止时间。
  final bool measuredOnFailure;
  final TimingKind kind;
  final double? ms;
  final String empty;
  String get text => ms == null ? empty : fmtMs(ms);
  Color? color(BuildContext context) => kind.color(context, ms);
}

class TimingHelp extends StatelessWidget {
  const TimingHelp({super.key, this.kinds = TimingKind.values});
  final Iterable<TimingKind> kinds;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '耗时颜色说明',
    visualDensity: VisualDensity.compact,
    icon: const Icon(Icons.help_outline, size: 17),
    onPressed: () => showTimingGuide(context, kinds),
  );
}

void showTimingGuide(
  BuildContext context,
  Iterable<TimingKind> kinds, {
  String? title,
  String? help,
}) {
  final items = kinds.toSet();
  showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      Widget range(TimingKind kind, double value, String label) => Text(
        label,
        style: TextStyle(
          color: kind.color(ctx, value),
          fontWeight: FontWeight.w600,
          fontSize: 13,
        ),
      );
      return AlertDialog(
        title: Text(title ?? '耗时颜色说明'),
        content: SelectionArea(
          child: SizedBox(
            width: 495,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (help != null) ...[Text(help), const SizedBox(height: 12)],
                  Text('耗时参考范围（毫秒）', style: theme.textTheme.titleSmall),
                  for (final kind in items) ...[
                    const Divider(height: 16),
                    Text(kind.label, style: theme.textTheme.bodyMedium),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 16,
                      runSpacing: 4,
                      children: [
                        range(kind, 0, '正常 ≤ ${kind.good}'),
                        range(
                          kind,
                          kind.slow.toDouble(),
                          '偏慢 > ${kind.good} 且 ≤ ${kind.slow}',
                        ),
                        range(kind, kind.slow + 1.0, '很慢 > ${kind.slow}'),
                      ],
                    ),
                  ],
                  const SizedBox(height: 14),
                  Text(
                    [
                      '颜色仅用于定位慢环节，检测结果以状态列为准。未测量或不适用的阶段不分级。',
                      if (items.contains(TimingKind.ttfb))
                        'TTFB 参考 web.dev 的页面导航建议，这里用于单跳请求。',
                      '经验范围供日常排查参考。跨地区、移动网络、大文件传输等场景请结合平时的表现判断。',
                    ].join('\n'),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      );
    },
  );
}

/// 时间线与表格使用同一组阈值。没有测量值的点断开，不补零。
class LatencyChart extends StatefulWidget {
  const LatencyChart({
    super.key,
    required this.samples,
    this.height = 140,
    this.maxSamples = 120,
    this.kind = TimingKind.rtt,
    this.labels,
    this.markMissing = true,
  });
  final List<double?> samples;
  final double? height;
  final int maxSamples;
  final TimingKind kind;
  final List<String>? labels;
  final bool markMissing;

  @override
  State<LatencyChart> createState() => _LatencyChartState();
}

class _LatencyChartState extends State<LatencyChart> {
  int? _hover;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final start = max(0, widget.samples.length - widget.maxSamples);
    final values = [
      for (final ms in widget.samples.skip(start))
        if (ms != null && ms.isFinite && ms >= 0) ms else null,
    ];
    final index = _hover;
    final selected = index != null && index < values.length ? index : null;
    final label = selected == null
        ? null
        : widget.labels?[selected + start] ?? '#${selected + start + 1}';
    final value = selected == null ? null : values[selected];
    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, bounds) {
          void inspect(Offset point) {
            if (values.isEmpty) return;
            final width = max(1.0, bounds.maxWidth - _LatencyPainter.left - 6);
            final fraction = ((point.dx - _LatencyPainter.left) / width).clamp(
              0.0,
              1.0,
            );
            final i = (fraction * (values.length - 1)).round();
            if (i != _hover) setState(() => _hover = i);
          }

          return MouseRegion(
            onHover: (event) => inspect(event.localPosition),
            onExit: (_) => setState(() => _hover = null),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (event) => inspect(event.localPosition),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CustomPaint(
                    painter: _LatencyPainter(
                      values,
                      selected,
                      widget.kind,
                      widget.markMissing,
                      scheme.primary,
                      scheme.outlineVariant,
                      scheme.error,
                      _axisStyle(context),
                      [
                        for (final ms in [
                          0.0,
                          widget.kind.slow.toDouble(),
                          widget.kind.slow + 1.0,
                        ])
                          widget.kind.color(context, ms)!,
                      ],
                    ),
                  ),
                  if (values.isEmpty)
                    const Center(child: Text('等待采样'))
                  else if (!widget.markMissing && !values.any((v) => v != null))
                    const Center(child: Text('尚未采集到该阶段的耗时'))
                  else if (label != null)
                    Align(
                      alignment: Alignment.topCenter,
                      child: Material(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(6),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          child: Text(
                            '$label  ·  ${value == null ? (widget.markMissing ? "丢包" : "无有效耗时") : "${fmtMs(value)} · ${widget.kind.grade(value)}"}',
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LatencyPainter extends CustomPainter {
  _LatencyPainter(
    this.samples,
    this.selected,
    this.kind,
    this.markMissing,
    this.line,
    this.grid,
    this.loss,
    this.text,
    this.colors,
  );
  static const left = 52.0;
  final List<double?> samples;
  final int? selected;
  final TimingKind kind;
  final bool markMissing;
  final Color line, grid, loss;
  final TextStyle text;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width - left - 6;
    final height = size.height - 18;
    if (width < 1 || height < 16 || samples.isEmpty) return;
    final peak = samples.whereType<double>().fold(0.0, max);
    final top = _niceCeil(max(peak * 1.06, 1));
    final gridPaint = Paint()..color = grid;
    final steps = height < 95 ? 2 : 4;
    for (var i = 0; i <= steps; i++) {
      final y = 8 + height * i / steps;
      canvas.drawLine(Offset(left, y), Offset(left + width, y), gridPaint);
      final label = TextPainter(
        text: TextSpan(
          text:
              '${_axisLabel(top * (steps - i) / steps)}${i == 0 ? " ms" : ""}',
          style: text,
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(
        canvas,
        Offset(max(0.0, left - 6 - label.width), y - label.height / 2),
      );
    }
    final paint = Paint()
      ..color = line
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    final dot = Paint();
    Offset? previous;
    for (final (i, ms) in samples.indexed) {
      final x =
          left +
          (samples.length == 1 ? width / 2 : width * i / (samples.length - 1));
      if (i == selected) {
        canvas.drawLine(
          Offset(x, 5),
          Offset(x, height + 12),
          Paint()..color = line.withValues(alpha: 0.55),
        );
      }
      if (ms == null) {
        previous = null;
        if (markMissing) {
          final point = Offset(x, 12 + height / 2);
          final cross = Paint()
            ..color = loss
            ..strokeWidth = 2;
          canvas.drawLine(
            point - const Offset(3, 3),
            point + const Offset(3, 3),
            cross,
          );
          canvas.drawLine(
            point - const Offset(3, -3),
            point + const Offset(3, -3),
            cross,
          );
        }
        continue;
      }
      final point = Offset(x, 8 + height * (1 - ms / top));
      if (previous != null) canvas.drawLine(previous, point, paint);
      final color =
          colors[ms <= kind.good
              ? 0
              : ms <= kind.slow
              ? 1
              : 2];
      dot.color = color;
      if (i == selected || ms == peak) {
        canvas.drawCircle(
          point,
          6,
          Paint()..color = color.withValues(alpha: 0.2),
        );
      }
      canvas.drawCircle(
        point,
        i == selected || samples.length == 1
            ? 4
            : width / samples.length > 6
            ? 2.7
            : 1.6,
        dot,
      );
      previous = point;
    }
  }

  static double _niceCeil(double value) {
    final magnitude = pow(10, (log(value) / ln10).floor()).toDouble();
    for (final m in [1, 2, 4, 6, 8, 10]) {
      if (value <= m * magnitude) return m * magnitude;
    }
    return 10 * magnitude;
  }

  @override
  bool shouldRepaint(covariant _LatencyPainter old) => true;
}
