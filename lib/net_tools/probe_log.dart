import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';

import 'json_text.dart';
import 'net_ui.dart';
import 'net_system.dart';

part 'probe_details.dart';

String probeStamp(DateTime time) =>
    time.toLocal().toIso8601String().substring(0, 23).replaceFirst('T', ' ');

String logMs(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(3)} ms';

/// 一行对应一次独立测量。所有列都保留未截断原值，详情只用于本地查看。
class ProbeRow {
  ProbeRow(
    this.state,
    List<Object> values, {
    this.detail = '',
    this.responseHeaders = const [],
    this.bodyPreview,
    this.series = '',
    this.hop,
    this.lastHop = true,
    this.interrupted = false,
  }) {
    for (final (index, value) in values.indexed) {
      if (value is TimingValue) {
        timings[index] = value;
        cells.add(value.ms == null ? value.empty : logMs(value.ms));
      } else {
        cells.add(value as String);
      }
    }
  }
  final Map<int, TimingValue> timings = {};
  final String series;
  final bool lastHop, interrupted;
  final int? hop;

  bool get failed =>
      interrupted || state == NetState.timeout || state == NetState.error;
  double? sample(int index) => failed ? null : timings[index]?.ms;

  final NetState state;
  final List<String> cells = [];
  final String detail;
  final List<String> responseHeaders;
  final String? bodyPreview;
}

class ProbeLog extends ChangeNotifier {
  ProbeLog(this.columns, {this.limit = 1000});
  final List<(String, double)> columns;
  final int limit;
  final rows = <ProbeRow>[];

  void prepend(Iterable<ProbeRow> results) {
    final batch = results.toList();
    assert(batch.every((r) => r.cells.length == columns.length));
    rows.insertAll(0, batch);
    if (rows.length > limit) rows.removeRange(limit, rows.length);
    notifyListeners();
  }

  String describe(ProbeRow row) => [
    for (final (i, col) in columns.indexed) '${col.$1}    ${row.cells[i]}',
    if (row.detail.isNotEmpty) '\n${row.detail}',
    if (row.responseHeaders.isNotEmpty)
      '\n完整响应头\n${row.responseHeaders.join("\n")}',
    if (row.bodyPreview != null) '\n响应体预览（最多 2 KiB）\n${row.bodyPreview}',
  ].join('\n');

  String tsv([Iterable<ProbeRow>? subset]) {
    String field(String value) => value.replaceAll(RegExp(r'[\t\r\n]+'), ' ');
    return [
      columns.map((c) => c.$1).join('\t'),
      for (final row in subset ?? rows) row.cells.map(field).join('\t'),
    ].join('\n');
  }
}

class PingLog extends ProbeLog {
  PingLog()
    : super(const [
        ('序号', 76),
        ('状态', 92),
        ('开始时间', 181),
        ('域名', 175),
        ('目标 IP', 172),
        ('往返耗时', 106),
        ('TTL', 62),
        ('执行耗时', 112),
        ('包大小', 88),
        ('超时', 98),
        ('间隔', 98),
        ('原始回复', 440),
      ], limit: 500);

  void sample(
    int sequence,
    DateTime start,
    String host,
    PingResult result,
    Stopwatch watch, {
    required int timeout,
    required int interval,
    int? size,
  }) {
    final state = result.ok ? NetState.ok : NetLog.failure(result.line);
    prepend([
      ProbeRow(state, [
        '#$sequence',
        result.ok
            ? '成功'
            : state == NetState.timeout
            ? '超时'
            : '丢包',
        probeStamp(start),
        result.targetIp == host ? '—' : host,
        result.targetIp ?? '—',
        TimingValue(TimingKind.rtt, result.ms),
        result.ttl?.toString() ?? '—',
        TimingValue(TimingKind.execution, watch.elapsedMicroseconds / 1000),
        size == null ? '默认' : '$size B',
        '$timeout ms',
        '$interval ms',
        result.line,
      ]),
    ]);
  }
}

enum _ColumnDensity {
  compact('紧凑', 0.82, 4),
  normal('适中', 1, 8),
  spacious('宽松', 1.35, 12);

  const _ColumnDensity(this.label, this.scale, this.padding);
  final String label;
  final double scale, padding;
}

class ProbeLogTable extends StatefulWidget {
  const ProbeLogTable(this.log, {super.key, required this.title, this.onClear});
  final ProbeLog log;
  final String title;
  final VoidCallback? onClear;
  @override
  State<ProbeLogTable> createState() => _ProbeLogTableState();
}

class _ProbeLogTableState extends State<ProbeLogTable> {
  final _horizontal = ScrollController();
  final _vertical = ScrollController();
  _ColumnDensity _density = _ColumnDensity.normal;

  /// 用户拖动过的列宽，按列名记录，与密度无关（显示时再乘密度倍率）。
  final _custom = <String, double>{};

  void _setDensity(_ColumnDensity next) {
    if (next == _density) return;
    // 保留视口左侧的列，缩窄后超过可滚动范围则贴齐最右端。
    final offset = _horizontal.offset * next.scale / _density.scale;
    setState(() => _density = next);
    if (offset == 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_horizontal.hasClients || _density != next) return;
      _horizontal.jumpTo(
        offset.clamp(0.0, _horizontal.position.maxScrollExtent),
      );
    });
  }

  Widget _columnPicker(double width) {
    if (width < 620) {
      return PopupMenuButton<_ColumnDensity>(
        tooltip: '表格列宽 · ${_density.label}',
        icon: const Icon(Icons.view_column_outlined, size: 18),
        constraints: const BoxConstraints(minWidth: 108),
        padding: EdgeInsets.zero,
        position: PopupMenuPosition.under,
        popUpAnimationStyle: AnimationStyle.noAnimation,
        onSelected: _setDensity,
        itemBuilder: (_) => [
          for (final option in _ColumnDensity.values)
            CheckedPopupMenuItem(
              value: option,
              checked: option == _density,
              height: 36,
              child: Text(option.label),
            ),
        ],
      );
    }
    return Tooltip(
      message: '表格列宽',
      child: SegmentedButton<_ColumnDensity>(
        showSelectedIcon: false,
        style: const ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: WidgetStatePropertyAll(Size(0, 34)),
          padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
          textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12)),
        ),
        segments: [
          for (final option in _ColumnDensity.values)
            ButtonSegment(value: option, label: Text(option.label)),
        ],
        selected: {_density},
        onSelectionChanged: (selection) => _setDensity(selection.single),
      ),
    );
  }

  @override
  void dispose() {
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  void _show(ProbeRow row) {
    final log = widget.log;
    final title = widget.title;
    showDialog<void>(
      context: context,
      builder: (dialog) => SelectionCopyShortcuts(
        autofocus: true,
        onCopy: () => copyText(dialog, log.describe(row)),
        child: _ProbeDetails(log: log, title: title, row: row),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final log = widget.log;
    final scheme = Theme.of(context).colorScheme;
    final columns = log.columns;
    final rows = log.rows;
    final timings = rows.firstOrNull?.timings;
    final widths = [
      for (final col in columns) (_custom[col.$1] ?? col.$2) * _density.scale,
    ];
    final width = widths.fold<double>(0, (sum, w) => sum + w);
    final padding = EdgeInsets.symmetric(horizontal: _density.padding);
    String tip(ProbeRow? row, int i) {
      if (row == null) return columns[i].$1;
      final timing = row.timings[i];
      if (timing == null || timing.ms == null || row.failed) {
        return row.cells[i];
      }
      return '${columns[i].$1} · ${row.cells[i]} · ${timing.kind.grade(timing.ms!)}';
    }

    void openTrend() => showDialog<void>(
      context: context,
      builder: (_) => _TrendDialog(log, widget.title),
    );
    Widget line(ProbeRow? row) => Row(
      children: [
        for (final (i, col) in columns.indexed)
          Container(
            alignment: Alignment.centerLeft,
            width: widths[i],
            padding: padding,
            decoration: BoxDecoration(
              border: Border(
                right: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.5),
                ),
              ),
            ),
            child: Tooltip(
              message: tip(row, i),
              waitDuration: const Duration(milliseconds: 450),
              child: Text(
                row?.cells[i] ?? col.$1,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: row == null || i == 1
                      ? FontWeight.w600
                      : FontWeight.w400,
                  color: row == null
                      ? scheme.onSurfaceVariant
                      : i == 1
                      ? netStateColor(context, row.state)
                      : row.failed
                      ? scheme.onSurface
                      : row.timings[i]?.color(context) ?? scheme.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
      ],
    );

    return NetPanel(
      padding: 0,
      child: LayoutBuilder(
        builder: (context, bounds) {
          return Column(
            children: [
              if (bounds.maxHeight >= 105)
                SizedBox(
                  height: 36,
                  child: Row(
                    children: [
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '${widget.title} · ${rows.length} 条${rows.length == log.limit ? "（最近）" : ""}    点击行查看详情',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      _columnPicker(bounds.maxWidth),
                      if (timings != null && timings.isNotEmpty) ...[
                        TimingHelp(kinds: timings.values.map((t) => t.kind)),
                        if (bounds.maxWidth >= 480)
                          TextButton.icon(
                            onPressed: openTrend,
                            icon: const Icon(Icons.show_chart, size: 18),
                            label: const Text('耗时趋势'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 30),
                            ),
                          )
                        else
                          IconButton(
                            tooltip: '耗时趋势',
                            icon: const Icon(Icons.show_chart, size: 18),
                            visualDensity: VisualDensity.compact,
                            onPressed: openTrend,
                          ),
                      ] else
                        const TimingHelp(),
                      IconButton(
                        tooltip: '复制表格',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.copy_outlined, size: 16),
                        onPressed: rows.isEmpty
                            ? null
                            : () => copyText(context, log.tsv()),
                      ),
                      if (widget.onClear != null)
                        IconButton(
                          tooltip: '清空日志',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.delete_sweep_outlined,
                            size: 17,
                          ),
                          onPressed: widget.onClear,
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(
                    context,
                  ).copyWith(scrollbars: false),
                  child: Scrollbar(
                    controller: _horizontal,
                    thumbVisibility: true,
                    notificationPredicate: (n) =>
                        n.metrics.axis == Axis.horizontal,
                    child: SingleChildScrollView(
                      controller: _horizontal,
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: max(width, bounds.maxWidth),
                        child: Column(
                          children: [
                            if (bounds.maxHeight >= 65)
                              Container(
                                height: 30,
                                color: scheme.surfaceContainerHighest,
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    line(null),
                                    for (final (i, col) in columns.indexed)
                                      Positioned(
                                        left:
                                            widths
                                                .take(i + 1)
                                                .fold<double>(
                                                  0,
                                                  (s, w) => s + w,
                                                ) -
                                            5,
                                        top: 0,
                                        bottom: 0,
                                        width: 10,
                                        child: NetColumnHandle(
                                          onDrag: (dx) => setState(() {
                                            final scale = _density.scale;
                                            _custom[col.$1] = max(
                                              40 / scale,
                                              (_custom[col.$1] ?? col.$2) +
                                                  dx / scale,
                                            );
                                          }),
                                          onReset: () => setState(
                                            () => _custom.remove(col.$1),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            Expanded(
                              child: ListView.builder(
                                controller: _vertical,
                                padding: const EdgeInsets.only(bottom: 10),
                                itemExtent: 33,
                                itemCount: rows.length,
                                itemBuilder: (context, i) {
                                  final row = rows[i];
                                  return Material(
                                    color: i.isEven
                                        ? scheme.surface
                                        : scheme.surfaceContainerHighest
                                              .withValues(alpha: 0.28),
                                    child: InkWell(
                                      onTap: () => _show(row),
                                      child: line(row),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 原表按新到旧排列。每条线只比较同一采样对象，整轮耗时只取末跳。
class _TrendDialog extends StatefulWidget {
  const _TrendDialog(this.log, this.title);
  final ProbeLog log;
  final String title;
  @override
  State<_TrendDialog> createState() => _TrendDialogState();
}

class _TrendDialogState extends State<_TrendDialog> {
  late int _index = widget.log.rows.first.timings.keys.first;
  String? _series;

  @override
  Widget build(BuildContext context) {
    final log = widget.log;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
      title: Text('${widget.title} · 耗时趋势'),
      content: SizedBox(
        width: 800,
        child: SingleChildScrollView(
          child: ListenableBuilder(
            listenable: log,
            builder: (context, _) {
              if (log.rows.isEmpty) return const Text('暂无采样');
              final options = log.rows.first.timings;
              final metric = options[_index]!.kind;
              final whole = log.columns[_index].$1 == '本轮耗时';
              String group(ProbeRow row) => whole || row.hop == null
                  ? row.series
                  : '第 ${row.hop} 跳 · ${row.series}';
              final candidates = log.rows.where((r) => !whole || r.lastHop);
              final groups = candidates.map(group).toSet();
              if (groups.isEmpty) return const Text('暂无采样');
              final series = _series != null && groups.contains(_series)
                  ? _series!
                  : groups.first;
              final rows = candidates
                  .toList()
                  .reversed
                  .where((r) => group(r) == series)
                  .toList();
              final values = [for (final row in rows) row.sample(_index)];
              final valid = values.whereType<double>().toList()..sort();
              final stamp = log.columns.indexWhere(
                (c) => c.$1 == '开始时间' || c.$1 == '采样时间',
              );
              final labels = rows.map((row) {
                final id = whole
                    ? row.cells.first.split(' · ').first
                    : row.cells.first;
                if (stamp <= 0) return id;
                return '$id  ${row.cells[stamp].split(' ').last}';
              }).toList();
              final count = valid.length;
              final theme = Theme.of(context);
              Widget stat(String label, double ms) => Text(
                '$label  ${fmtMs(ms)}',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: metric.color(context, ms),
                ),
              );
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      NetDropdown<int>(
                        label: '耗时指标',
                        value: _index,
                        width: 180,
                        items: {
                          for (final index in options.keys)
                            index: log.columns[index].$1,
                        },
                        onChanged: (v) => setState(() => _index = v),
                      ),
                      if (groups.length > 1)
                        NetDropdown<String>(
                          label: '采样对象',
                          value: series,
                          width: 260,
                          items: {for (final g in groups) g: g},
                          onChanged: (v) => setState(() => _series = v),
                        ),
                      TimingHelp(kinds: [metric]),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 18,
                    runSpacing: 6,
                    children: [
                      Text('有效 $count / ${rows.length}'),
                      if (valid.isNotEmpty) ...[
                        stat('最低', valid.first),
                        stat('平均', valid.reduce((a, b) => a + b) / count),
                        stat('P95', valid[(count * 0.95).ceil() - 1]),
                        stat('最高', valid.last),
                      ],
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (valid.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 40),
                      child: Center(child: Text('该指标暂无有效耗时')),
                    )
                  else ...[
                    LatencyChart(
                      key: ValueKey((_index, series)),
                      kind: metric,
                      samples: values,
                      labels: labels,
                      height: 205,
                      maxSamples: log.limit,
                      markMissing: false,
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Text(
                            labels.first,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                        if (labels.length > 1)
                          Flexible(
                            child: Text(
                              labels.last,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                      ],
                    ),
                    Text(
                      '最低出现在 ${labels[values.indexOf(valid.first)]}，最高出现在 ${labels[values.indexOf(valid.last)]}。',
                      style: theme.textTheme.bodyMedium,
                    ),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    '按采样先后排列，悬停或点击查看单次耗时。失败、超时、中断和无数据处留空，不计入统计。P95 表示约 95% 的有效采样不超过该值。',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
