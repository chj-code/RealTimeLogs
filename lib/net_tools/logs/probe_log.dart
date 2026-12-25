import 'dart:convert';
import '../../shared/note_actions.dart';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/observations.dart';
import '../../shared/diagnostics/trend_data.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/json_text.dart';
import '../core/net_system.dart';
import '../history/trend_dialog.dart';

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
    this.metrics = const {},
    this.facts = const {},
    this.bars = const [],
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
  final Map<String, double> metrics;
  final Map<String, String> facts;
  final List<(String, double, double)> bars;
  final Map<int, TimingValue> timings = {};
  final createdAt = DateTime.now();
  final String series;
  final bool lastHop, interrupted;
  final int? hop;

  bool get failed =>
      facts['采样状态'] != '已停止' &&
      (interrupted || state == NetState.timeout || state == NetState.error);
  double? sample(int index) {
    final timing = timings[index];
    if (timing == null ||
        ((failed || interrupted) && !timing.measuredOnFailure)) {
      return null;
    }
    final ms = timing.ms;
    return ms != null && ms.isFinite && ms >= 0 ? ms : null;
  }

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
  // 同一张表的列定义固定。有的阶段只在部分记录里出现，例如中断前的等待。
  final _timingKinds = <int, TimingKind>{};

  void prepend(Iterable<ProbeRow> results) {
    final batch = results.toList();
    assert(batch.every((r) => r.cells.length == columns.length));
    if (rows.isEmpty) _timingKinds.clear();
    for (final row in batch) {
      for (final entry in row.timings.entries) {
        _timingKinds[entry.key] = entry.value.kind;
      }
    }
    rows.insertAll(0, batch);
    if (rows.length > limit) rows.removeRange(limit, rows.length);
    notifyListeners();
  }

  List<Observation> observations({
    Iterable<ProbeRow>? subset,
    String fallback = '默认对象',
  }) {
    final stamp = columns.indexWhere(
      (c) => ['开始时间', '采样时间', '检测时间'].contains(c.$1),
    );
    final status = columns.indexWhere((c) => ['结果', '状态'].contains(c.$1));
    return [
      for (final r in subset ?? rows)
        Observation(
          stamp < 0
              ? r.createdAt
              : DateTime.tryParse(r.cells[stamp]) ?? r.createdAt,
          r.facts['监测对象'] ??
              '${r.series.isEmpty ? fallback : r.series}${r.hop == null ? "" : " · 第 ${r.hop} 跳"}',
          status < 0 ? r.state.name : r.cells[status],
          failed: r.failed || r.facts['异常阶段'] != null,
          warn: r.state == NetState.warn || r.facts['业务判断'] == '无法判断',
          metrics: {
            for (final i in r.timings.keys)
              if ((r.lastHop || columns[i].$1 != '本轮耗时') && r.sample(i) != null)
                '${columns[i].$1} ms': r.sample(i)!,
            ...r.metrics,
          },
          facts: {
            for (final (i, c) in columns.indexed)
              if (['目标 IP', '节点', 'TTL', '轮次', '连续未响应', '域名'].contains(c.$1))
                c.$1: r.cells[i],
            ...r.facts,
          },
          bars: r.bars,
          detail: r.facts.containsKey('监测对象')
              ? r.cells.last
              : r.hop == null
              ? describe(r)
              : r.detail,
        ),
    ];
  }

  List<TrendPoint> trends({
    Iterable<ProbeRow>? subset,
    String fallback = '默认对象',
  }) {
    final stamp = columns.indexWhere((c) => c.$1 == '开始时间' || c.$1 == '采样时间');
    final statusIndex = columns.indexWhere((c) => c.$1 == '结果' || c.$1 == '状态');
    final result = <TrendPoint>[];
    for (final row in subset ?? rows) {
      final time = stamp < 0
          ? row.createdAt
          : DateTime.tryParse(row.cells[stamp]) ?? row.createdAt;
      final status = statusIndex < 0 ? row.state.name : row.cells[statusIndex];
      final name = row.series.isEmpty ? fallback : row.series;
      final metrics = <String, TimingValue>{};
      for (final e in row.timings.entries) {
        final key = columns[e.key].$1;
        final value = TimingValue(e.value.kind, row.sample(e.key));
        if (key == '本轮耗时') {
          if (row.lastHop) {
            result.add(
              TrendPoint(
                time,
                name,
                {key: value},
                scope: '整轮',
                failed: row.failed,
                status: status,
              ),
            );
          }
        } else {
          metrics[key] = value;
        }
      }
      if (metrics.isNotEmpty) {
        result.add(
          TrendPoint(
            time,
            name,
            metrics,
            scope: row.hop == null ? '' : '第 ${row.hop} 跳',
            failed: row.failed,
            status: status,
          ),
        );
      }
    }
    return result;
  }

  String describe(ProbeRow row) => [
    for (final (i, col) in columns.indexed) '${col.$1}    ${row.cells[i]}',
    if (row.detail.isNotEmpty) '\n${row.detail}',
    if (row.responseHeaders.isNotEmpty)
      '\n完整响应头\n${row.responseHeaders.join("\n")}',
    if (row.bodyPreview != null) '\n响应体预览（最多 2 KiB）\n${row.bodyPreview}',
  ].join('\n');

  /// 可选的逐行详情同样写入复制表格和历史，保留一条采样一行。
  String? get detailColumn => null;

  String tsv([Iterable<ProbeRow>? subset]) {
    String field(String value) => value.replaceAll(RegExp(r'[\t\r\n]+'), ' ');
    return [
      [for (final c in columns) c.$1, ?detailColumn].join('\t'),
      for (final row in subset ?? rows)
        [
          ...row.cells.map(field),
          if (detailColumn != null)
            field(row.detail.replaceAll(RegExp(r'[\r\n]+'), ' | ')),
        ].join('\t'),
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
      ProbeRow(
        state,
        [
          '#$sequence',
          result.resolutionFailed
              ? '解析失败'
              : result.commandFailed
              ? '采样失败'
              : result.ok
              ? '成功'
              : state == NetState.timeout
              ? '超时'
              : '丢包',
          probeStamp(start),
          result.targetIp == host ? '—' : host,
          result.targetIp ?? '—',
          TimingValue(TimingKind.rtt, result.ms),
          result.ttl?.toString() ?? '—',
          TimingValue(
            TimingKind.execution,
            watch.elapsedMicroseconds / 1000,
            measuredOnFailure: true,
          ),
          size == null ? '默认' : '$size B',
          '$timeout ms',
          '$interval ms',
          result.line,
        ],
        facts: {
          if (result.resolutionMs != null || result.resolutionFailed)
            'DNS': result.resolutionFailed ? '失败' : '成功',
          if (!result.resolutionFailed)
            '命令': result.commandFailed ? '失败' : '成功',
          if (!result.resolutionFailed && !result.commandFailed)
            'Ping': result.ok ? '成功' : '失败',
          if (!result.ok)
            '异常阶段': result.resolutionFailed
                ? 'DNS'
                : result.commandFailed
                ? '本机命令'
                : 'ICMP',
        },
        metrics: {'DNS ms': ?result.resolutionMs, '命令耗时 ms': ?result.commandMs},
        detail: result.output ?? '',
      ),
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.log,
    builder: (context, _) => _table(context),
  );

  Widget _table(BuildContext context) {
    final log = widget.log;
    final scheme = Theme.of(context).colorScheme;
    final columns = log.columns;
    final rows = log.rows;
    final timings = rows.isEmpty ? const <int, TimingKind>{} : log._timingKinds;
    final widths = [
      for (final col in columns) (_custom[col.$1] ?? col.$2) * _density.scale,
    ];
    final width = widths.fold<double>(0, (sum, w) => sum + w);
    final padding = EdgeInsets.symmetric(horizontal: _density.padding);
    String tip(ProbeRow? row, int i) {
      if (row == null) {
        return timings.containsKey(i) ? '查看${columns[i].$1}趋势' : columns[i].$1;
      }
      final timing = row.timings[i];
      if (timing == null || row.sample(i) == null) {
        return row.cells[i];
      }
      return '${columns[i].$1} · ${row.cells[i]} · ${timing.kind.grade(timing.ms!)}';
    }

    void openTrend([int? column]) => showDialog<void>(
      context: context,
      builder: (_) => _TrendDialog(log, widget.title, column),
    );
    Widget cell(ProbeRow? row, int i, String label) {
      if (row == null && timings.containsKey(i)) {
        return InkWell(
          onTap: () => openTrend(i),
          child: SizedBox.expand(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: scheme.primary,
                ),
              ),
            ),
          ),
        );
      }
      return Text(
        row?.cells[i] ?? label,
        overflow: TextOverflow.ellipsis,
        maxLines: 1,
        style: TextStyle(
          fontSize: 12,
          fontWeight: row == null || i == 1 ? FontWeight.w600 : FontWeight.w400,
          color: row == null
              ? scheme.onSurfaceVariant
              : i == 1
              ? netStateColor(context, row.state)
              : row.sample(i) == null
              ? scheme.onSurface
              : row.timings[i]?.color(context) ?? scheme.onSurface,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
    }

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
              child: cell(row, i, col.$1),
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
                        child: SelectionArea(
                          child: Text(
                            '${widget.title} · ${rows.length} 条${rows.length == log.limit ? "（最近）" : ""}    点击行查看详情',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      ),
                      _columnPicker(bounds.maxWidth),
                      if (timings.isNotEmpty) ...[
                        TimingHelp(kinds: timings.values),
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
                        tooltip: '发送到记事本',
                        icon: const Icon(Icons.note_add_outlined, size: 16),
                        visualDensity: VisualDensity.compact,
                        onPressed: rows.isEmpty
                            ? null
                            : () => captureNote(context, '网络检测', log.tsv()),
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
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    SelectionArea(child: line(null)),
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
                              child: SelectionArea(
                                key: ObjectKey(log),
                                child: ListView.builder(
                                  controller: _vertical,
                                  padding: const EdgeInsets.only(bottom: 10),
                                  itemExtent: 33,
                                  itemCount: rows.length,
                                  // 记录从顶部插入，保留已有行的选区与点击目标。
                                  findChildIndexCallback: (key) {
                                    if (key is! ObjectKey) return null;
                                    final index = rows.indexOf(
                                      key.value as ProbeRow,
                                    );
                                    return index < 0 ? null : index;
                                  },
                                  itemBuilder: (context, i) {
                                    final row = rows[i];
                                    return Material(
                                      key: ObjectKey(row),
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
  const _TrendDialog(this.log, this.title, this.initialIndex);
  final int? initialIndex;
  final ProbeLog log;
  final String title;
  @override
  State<_TrendDialog> createState() => _TrendDialogState();
}

class _TrendDialogState extends State<_TrendDialog> {
  late int? _index = widget.initialIndex;
  String? _series;

  String _missingReason(List<ProbeRow> rows, int index) {
    if (rows.every((r) => r.timings[index]?.empty == '不适用')) {
      return '这些请求未使用 HTTPS，无需 TLS 握手。';
    }
    if (rows.every((r) => r.timings[index]?.empty == '无正文')) {
      return '这些响应没有正文，无法计算正文接收耗时。';
    }
    if (rows.every((r) => r.failed)) {
      return '本组请求均失败、超时或中断，未取得此项完整耗时。';
    }
    return '当前对象未测得「${widget.log.columns[index].$1}」，请切换指标或采样对象。';
  }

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
              // 同一批里可能有失败行、跳转和不适用的阶段。以全部记录确定候选列。
              final options = log._timingKinds;
              if (options.isEmpty) return const Text('当前记录没有耗时指标');
              final columns = options.keys.toList()..sort();
              final fallback = columns.where((i) {
                final whole = log.columns[i].$1 == '本轮耗时';
                return log.rows.any(
                  (row) => (!whole || row.lastHop) && row.sample(i) != null,
                );
              }).firstOrNull;
              final index = options.containsKey(_index)
                  ? _index!
                  : fallback ?? columns.first;
              final metric = options[index]!;
              final whole = log.columns[index].$1 == '本轮耗时';
              final groups = <String, List<ProbeRow>>{};
              for (final row in log.rows) {
                if (whole && !row.lastHop) continue;
                final name = whole || row.hop == null
                    ? row.series
                    : '第 ${row.hop} 跳 · ${row.series}';
                (groups[name] ??= []).add(row);
              }
              if (groups.isEmpty) return const Text('尚无完整轮次');
              final availableGroup = groups.keys
                  .where(
                    (key) => groups[key]!.any((r) => r.sample(index) != null),
                  )
                  .firstOrNull;
              final series = groups.containsKey(_series)
                  ? _series!
                  : availableGroup ?? groups.keys.first;
              final rows = groups[series]!.reversed.toList();
              final values = [for (final row in rows) row.sample(index)];
              final abnormal = rows
                  .where((r) => r.failed && r.sample(index) != null)
                  .length;
              final valid = values.whereType<double>().toList()..sort();
              final stamp = log.columns.indexWhere(
                (c) => c.$1 == '开始时间' || c.$1 == '采样时间',
              );
              final labels = rows.map((row) {
                final id = whole
                    ? row.cells.first.split(' · ').first
                    : row.cells.first;
                final time = stamp <= 0
                    ? ''
                    : '  ${row.cells[stamp].split(' ').last}';
                return '$id$time${row.failed && row.cells.length > 1 ? ' · ${row.cells[1]}' : ''}';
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
                        key: ValueKey(index),
                        value: index,
                        width: 180,
                        items: {
                          for (final index in columns)
                            index: log.columns[index].$1,
                        },
                        onChanged: (v) => setState(() {
                          _index = v;
                          // 换指标时保留当前对象，若该对象没有测到此项就选择有值的对象。
                          _series = rows.any((r) => r.sample(v) != null)
                              ? series
                              : null;
                        }),
                      ),
                      if (groups.length > 1)
                        NetDropdown<String>(
                          key: ValueKey((index, series)),
                          label: '采样对象',
                          value: series,
                          width: 260,
                          items: {
                            for (final g in groups.keys)
                              g: g.isEmpty ? '默认对象' : g,
                          },
                          onChanged: (v) => setState(() => _series = v),
                        ),
                      TimingHelp(kinds: [metric]),
                      NetButton(
                        label: '缩放与导出',
                        icon: Icons.open_in_full,
                        primary: false,
                        onPressed: () => showTrends(
                          context,
                          widget.title,
                          log.trends(subset: rows, fallback: widget.title),
                          initialMetric: log.columns[index].$1,
                          initialScope: whole ? '整轮' : null,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 18,
                    runSpacing: 6,
                    children: [
                      Text('有效 $count / ${rows.length}'),
                      if (abnormal > 0)
                        Text(
                          '含 $abnormal 条异常记录的实测值',
                          style: TextStyle(
                            color: netStateColor(context, NetState.warn),
                          ),
                        ),
                      if (valid.isNotEmpty) ...[
                        stat('最低', valid.first),
                        stat('平均', valid.reduce((a, b) => a + b) / count),
                        stat('P95', valid[(count * 0.95).ceil() - 1]),
                        stat('最高', valid.last),
                      ],
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (valid.isEmpty) ...[
                    const Text('该指标暂无有效耗时'),
                    Text(
                      _missingReason(rows, index),
                      style: theme.textTheme.bodySmall,
                    ),
                    if (availableGroup != null)
                      TextButton(
                        onPressed: () =>
                            setState(() => _series = availableGroup),
                        child: const Text('切换到有数据的采样对象'),
                      )
                    else if (fallback != null)
                      TextButton(
                        onPressed: () => setState(() {
                          _index = fallback;
                          _series = null;
                        }),
                        child: Text('查看${log.columns[fallback].$1}趋势'),
                      ),
                  ] else ...[
                    if (count == 1) const Text('当前只有 1 个有效点，连续两次测到该指标后可看到折线。'),
                    LatencyChart(
                      key: ValueKey((index, series)),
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
                    '按采样先后排列，悬停或点击查看单次耗时。仅统计实测值。请求失败时仍保留已测阶段，缺测处断开，不补零。P95 表示约 95% 的有效采样不超过该值。',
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
