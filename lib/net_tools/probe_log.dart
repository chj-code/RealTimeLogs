import 'dart:math';

import 'package:flutter/material.dart';

import 'net_ui.dart';
import 'net_system.dart';

String probeStamp(DateTime time) =>
    time.toLocal().toIso8601String().substring(0, 23).replaceFirst('T', ' ');

String logMs(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(3)} ms';

/// 一行对应一次独立测量。所有列都保留未截断原值，详情只用于本地查看。
class ProbeRow {
  const ProbeRow(this.state, this.cells, {this.detail = ''});
  final NetState state;
  final List<String> cells;
  final String detail;
}

class ProbeLog {
  ProbeLog(this.columns, {this.limit = 1000});
  final List<(String, double)> columns;
  final int limit;
  final rows = <ProbeRow>[];

  void prepend(Iterable<ProbeRow> results) {
    final batch = results.toList();
    assert(batch.every((r) => r.cells.length == columns.length));
    rows.insertAll(0, batch);
    if (rows.length > limit) rows.removeRange(limit, rows.length);
  }

  String describe(ProbeRow row) => [
    for (final (i, col) in columns.indexed) '${col.$1}    ${row.cells[i]}',
    if (row.detail.isNotEmpty) '\n${row.detail}',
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
        ('目标', 175),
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
        host,
        logMs(result.ms),
        result.ttl?.toString() ?? '—',
        logMs(watch.elapsedMicroseconds / 1000),
        size == null ? '默认' : '$size B',
        '$timeout ms',
        '$interval ms',
        result.line,
      ]),
    ]);
  }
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

  @override
  void dispose() {
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  void _show(ProbeRow row) {
    final text = widget.log.describe(row);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${widget.title} · ${row.cells.first}'),
        content: SizedBox(
          width: 740,
          height: 480,
          child: NetTextBlock(text, lineState: NetLog.line),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final log = widget.log;
    final scheme = Theme.of(context).colorScheme;
    final columns = log.columns;
    final rows = log.rows;
    final width = columns.fold<double>(0, (w, c) => w + c.$2);
    Widget line(ProbeRow? row) => Row(
      children: [
        for (final (i, col) in columns.indexed)
          Container(
            alignment: Alignment.centerLeft,
            width: col.$2,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              border: Border(
                right: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.5),
                ),
              ),
            ),
            child: Tooltip(
              message: row?.cells[i] ?? col.$1,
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
                      : scheme.onSurface,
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
                                child: line(null),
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
