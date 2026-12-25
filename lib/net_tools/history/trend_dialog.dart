import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../ui/app_toast.dart';

void showTrends(
  BuildContext context,
  String title,
  List<TrendPoint> points, {
  String? initialMetric,
  String? initialScope,
}) {
  final samples = points.where((e) => e.values.isNotEmpty).toList()
    ..sort((a, b) => a.time.compareTo(b.time));
  if (samples.isEmpty) {
    AppToast.show(context, '所选记录没有可重画的耗时采样，请选择含采样表的记录');
    return;
  }
  showDialog<void>(
    context: context,
    builder: (_) => _TrendView(title, samples, initialMetric, initialScope),
  );
}

class _TrendView extends StatefulWidget {
  const _TrendView(this.title, this.samples, this.metric, this.scope);
  final String title;
  final List<TrendPoint> samples;
  final String? metric, scope;
  @override
  State<_TrendView> createState() => _TrendViewState();
}

class _TrendViewState extends State<_TrendView> {
  final _picture = GlobalKey();
  late final _scopes = {for (final p in widget.samples) p.scope};
  late String _scope = _scopes.contains(widget.scope)
      ? widget.scope!
      : widget.samples
                .where((p) => p.values.containsKey(widget.metric))
                .firstOrNull
                ?.scope ??
            _scopes.first;
  late String? _metric = widget.metric;
  Set<String>? _chosen;
  RangeValues? _range;
  bool _saving = false;

  Future<void> _save(bool png, List<TrendPoint> points, String metric) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final Uint8List data;
      if (png) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
        final box =
            _picture.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await box.toImage(pixelRatio: 2);
        try {
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          if (bytes == null) throw StateError('无法编码图片');
          data = bytes.buffer.asUint8List(
            bytes.offsetInBytes,
            bytes.lengthInBytes,
          );
        } finally {
          image.dispose();
        }
      } else {
        data = utf8.encode(trendCsv(points, metric));
      }
      if (!mounted) return;
      final result = await FilePicker.saveFile(
        dialogTitle: '导出耗时趋势',
        fileName:
            'trend_${DateTime.now().millisecondsSinceEpoch}.${png ? "png" : "csv"}',
        mimeType: png ? 'image/png' : 'text/csv',
        bytes: data,
      );
      if (result != null && mounted) {
        AppToast.show(context, '已保存到 ${result.path}');
      }
    } catch (e) {
      if (mounted) AppToast.show(context, '导出失败 · $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.samples.where((p) => p.scope == _scope).toList();
    final metrics = <String, TimingKind>{};
    final measured = <String>{};
    for (final p in rows) {
      for (final e in p.values.entries) {
        metrics[e.key] = e.value.kind;
        if (e.value.ms != null) measured.add(e.key);
      }
    }
    final metric = metrics.containsKey(_metric)
        ? _metric!
        : measured.firstOrNull ?? metrics.keys.first;
    final names = {for (final p in rows) p.series}.toList();
    final chosen = _chosen ?? names.take(8).toSet();
    final times = {
      for (final p in rows)
        if (p.aligned || chosen.contains(p.series)) p.time,
    }.toList();
    final last = times.length - 1;
    final from = min(last, _range?.start.round() ?? 0);
    final to = min(last, _range?.end.round() ?? last);
    final range = times.sublist(from, to + 1);
    final visible = rows
        .where(
          (p) =>
              chosen.contains(p.series) &&
              !p.time.isBefore(range.first) &&
              !p.time.isAfter(range.last),
        )
        .toList();
    final scheme = Theme.of(context).colorScheme;
    final colors = <String, Color>{
      for (final (i, name) in chosen.indexed)
        name: HSLColor.fromAHSL(
          1,
          [213, 15, 152, 282, 43, 184, 333, 86][i].toDouble(),
          .72,
          Theme.of(context).brightness == Brightness.dark ? 0.67 : 0.39,
        ).toColor(),
    };
    void zoom(double scale) {
      final width = ((to - from + 1) * scale).round().clamp(1, times.length);
      final start = ((from + to + 1 - width) / 2).round().clamp(
        0,
        times.length - width,
      );
      setState(
        () => _range = RangeValues(
          start.toDouble(),
          (start + width - 1).toDouble(),
        ),
      );
    }

    void recent(int minutes) {
      final cutoff = times.last.subtract(Duration(minutes: minutes));
      final start = times.indexWhere((t) => !t.isBefore(cutoff));
      setState(() => _range = RangeValues(start.toDouble(), last.toDouble()));
    }

    final stats = trendDiagnosis(visible, metric);
    final canSave = visible.isNotEmpty && !_saving;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      title: const Text('趋势分析'),
      content: SizedBox(
        width: 900,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_scopes.length > 1)
                    NetDropdown<String>(
                      label: '请求范围',
                      width: 245,
                      value: _scope,
                      items: {for (final s in _scopes) s: s.isEmpty ? '默认' : s},
                      onChanged: (v) => setState(() {
                        _scope = v;
                        _range = null;
                        _chosen = null;
                        _metric = null;
                      }),
                    ),
                  NetDropdown<String>(
                    key: ValueKey((_scope, metric)),
                    label: '耗时指标',
                    width: 173,
                    value: metric,
                    items: {
                      for (final k in metrics.keys)
                        k: measured.contains(k) ? k : '$k（缺测）',
                    },
                    onChanged: (v) => setState(() => _metric = v),
                  ),
                  TimingHelp(kinds: [metrics[metric]!]),
                  IconButton(
                    tooltip: '放大',
                    onPressed: from == to ? null : () => zoom(.5),
                    icon: const Icon(Icons.zoom_in),
                  ),
                  IconButton(
                    tooltip: '缩小',
                    onPressed: from == 0 && to == last ? null : () => zoom(2),
                    icon: const Icon(Icons.zoom_out),
                  ),
                  for (final m in [1, 5, 15])
                    TextButton(
                      onPressed: () => recent(m),
                      child: Text('近 $m 分钟'),
                    ),
                  TextButton(
                    onPressed: () => setState(() => _range = null),
                    child: const Text('全部时间'),
                  ),
                ],
              ),
              if (names.length > 1) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '对比对象 ${chosen.length}/${names.length} · 最多 8 条',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '选择对比对象',
                      icon: const Icon(Icons.playlist_add),
                      onSelected: (name) => setState(() {
                        _range = null;
                        _chosen = {...chosen, name};
                      }),
                      itemBuilder: (_) => [
                        for (final name in names)
                          CheckedPopupMenuItem(
                            value: name,
                            checked: chosen.contains(name),
                            enabled:
                                !chosen.contains(name) && chosen.length < 8,
                            child: Text(
                              name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ],
              RepaintBoundary(
                key: _picture,
                child: ColoredBox(
                  color: scheme.surface,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '${widget.title} · $metric (ms)${_scope.isEmpty ? "" : " · $_scope"}',
                          style: Theme.of(context).textTheme.titleSmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          '${trendStamp(range.first)} — ${trendStamp(range.last)} · 按采样顺序',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        Wrap(
                          spacing: 12,
                          runSpacing: 2,
                          children: [
                            for (final e in colors.entries)
                              Tooltip(
                                message: chosen.length > 1
                                    ? '${e.key} · 点击移除对比'
                                    : e.key,
                                child: InkWell(
                                  onTap: chosen.length <= 1
                                      ? null
                                      : () => setState(() {
                                          _range = null;
                                          _chosen = {...chosen}..remove(e.key);
                                        }),
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 390,
                                    ),
                                    child: Text(
                                      '● ${e.key}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: e.value,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        _Plot(range, visible, metric, colors),
                        Text(
                          '诊断 · $stats',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (last > 0)
                RangeSlider(
                  min: 0,
                  max: last.toDouble(),
                  divisions: last,
                  values: RangeValues(from.toDouble(), to.toDouble()),
                  onChanged: (r) => setState(() => _range = r),
                ),
              Text(
                last > 0
                    ? '拖动滑块选择时间段，悬停查看数值。缺测处断开，点击图例移除对象。'
                    : '当前只有一个采样时间。增加次数或勾选多条历史可查看折线。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: canSave ? () => _save(true, visible, metric) : null,
          child: const Text('导出 PNG'),
        ),
        TextButton(
          onPressed: canSave ? () => _save(false, visible, metric) : null,
          child: const Text('导出 CSV'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _Plot extends StatefulWidget {
  const _Plot(this.times, this.points, this.metric, this.colors);
  final List<DateTime> times;
  final List<TrendPoint> points;
  final String metric;
  final Map<String, Color> colors;
  @override
  State<_Plot> createState() => _PlotState();
}

class _PlotState extends State<_Plot> {
  int? _focus;
  late Map<DateTime, Map<String, TrendPoint>> _frames;
  @override
  void initState() {
    super.initState();
    _index();
  }

  @override
  void didUpdateWidget(_Plot old) {
    super.didUpdateWidget(old);
    _index();
  }

  void _index() {
    _focus = null;
    _frames = {};
    for (final p in widget.points) {
      (_frames[p.time] ??= {})[p.series] = p;
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final n = widget.times.length;
      final i = _focus;
      final time = widget.times[i ?? n - 1];
      final frame = _frames[time];
      final text = Theme.of(context).colorScheme.onSurfaceVariant;
      void focus(Offset offset) {
        final index = ((offset.dx - 58) / max(1, box.maxWidth - 70) * (n - 1))
            .round()
            .clamp(0, n - 1);
        if (index != _focus) setState(() => _focus = index);
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MouseRegion(
            onHover: (e) => focus(e.localPosition),
            onExit: (_) => setState(() => _focus = null),
            child: GestureDetector(
              onTapDown: (e) => focus(e.localPosition),
              child: CustomPaint(
                size: Size(box.maxWidth, 208),
                painter: _TrendPainter(
                  widget.times,
                  _frames,
                  widget.metric,
                  widget.colors,
                  text,
                  i,
                ),
              ),
            ),
          ),
          Text(
            '${trendStamp(time)}   ${widget.colors.keys.map((key) {
              final point = frame?[key];
              return "$key  ${fmtMs(point?.values[widget.metric]?.ms)} ${point?.status ?? ''}";
            }).join('   ·   ')}',
            style: Theme.of(context).textTheme.bodySmall,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),
        ],
      );
    },
  );
}

class _TrendPainter extends CustomPainter {
  _TrendPainter(
    this.times,
    this.frames,
    this.metric,
    this.colors,
    this.ink,
    this.focus,
  );
  final List<DateTime> times;
  final Map<DateTime, Map<String, TrendPoint>> frames;
  final String metric;
  final Map<String, Color> colors;
  final Color ink;
  final int? focus;
  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 80) return;
    double peak = 1;
    for (final frame in frames.values) {
      for (final p in frame.values) {
        peak = max(peak, p.values[metric]?.ms ?? 0);
      }
    }
    final w = size.width - 70, h = size.height - 32;
    double x(int i) =>
        58 + (times.length == 1 ? w / 2 : w * i / (times.length - 1));
    final grid = Paint()..color = ink.withValues(alpha: .2);
    void label(String value, Offset offset) {
      final tp = TextPainter(
        text: TextSpan(
          text: value,
          style: TextStyle(fontSize: 11, color: ink),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: 54);
      tp.paint(canvas, offset);
      tp.dispose();
    }

    for (var j = 0; j <= 4; j++) {
      final y = 12 + h * (1 - j / 4);
      canvas.drawLine(Offset(58, y), Offset(58 + w, y), grid);
      label(
        (peak * j / 4).toStringAsFixed(peak < 10 ? 2 : 0),
        Offset(0, y - 7),
      );
    }
    final slots = min(times.length, max(1, (w / 95).floor()));
    for (var j = 0; j < slots; j++) {
      final index = (j * (times.length - 1) / max(1, slots - 1)).round();
      label(
        trendStamp(times[index]).substring(11, 19),
        Offset(min(x(index) - 22, size.width - 54), h + 14),
      );
    }
    if (focus != null) {
      canvas.drawLine(
        Offset(x(focus!), 12),
        Offset(x(focus!), h + 12),
        grid..color = ink,
      );
    }
    final aligned = frames.values.any(
      (frame) => frame.values.firstOrNull?.aligned == true,
    );
    for (final e in colors.entries) {
      final pen = Paint()
        ..strokeWidth = 1.9
        ..color = e.value;
      Offset? prev;
      for (final (i, t) in times.indexed) {
        final pointData = frames[t]?[e.key];
        // 独立运行的历史记录采样时刻不同。只有同轮对比或实际缺测才断线。
        if (pointData == null && !aligned) {
          continue;
        }
        final ms = pointData?.values[metric]?.ms;
        if (ms == null) {
          prev = null;
          continue;
        }
        final point = Offset(x(i), 12 + h * (1 - ms / peak));
        if (prev != null) canvas.drawLine(prev, point, pen);
        canvas.drawCircle(
          point,
          i == focus
              ? 4
              : times.length > 100
              ? 1.1
              : 2.9,
          pen,
        );
        prev = point;
      }
    }
  }

  @override
  bool shouldRepaint(_TrendPainter old) =>
      old.frames != frames || old.focus != focus || old.ink != ink;
}
