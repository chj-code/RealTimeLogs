import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'observations.dart';
import 'trend_data.dart';
import 'ui/net_ui.dart';

class AnalysisButton extends StatelessWidget {
  const AnalysisButton(this.read, {super.key});
  final List<Observation> Function() read;
  @override
  Widget build(BuildContext context) => NetButton(
    label: '数据分析',
    primary: false,
    icon: Icons.insights,
    onPressed: () => showAnalysis(context, List.unmodifiable(read())),
  );
}

Future<void> showAnalysis(
  BuildContext context,
  List<Observation> input, {
  List<Observation>? baseline,
  String? comparison,
}) => showDialog<void>(
  context: context,
  builder: (ctx) => Dialog(
    insetPadding: const EdgeInsets.all(16),
    child: SizedBox(
      width: 1000,
      height: 750,
      child: _Analysis(input, baseline, comparison),
    ),
  ),
);

class _Analysis extends StatefulWidget {
  const _Analysis(this.input, this.baseline, this.comparison);
  final List<Observation> input;
  final List<Observation>? baseline;
  final String? comparison;
  @override
  State<_Analysis> createState() => _AnalysisState();
}

class _AnalysisState extends State<_Analysis> {
  int minutes = 0;
  String source = '';
  String? metric;
  String? second;
  late final sources = widget.input.map((r) => r.source).toSet();
  late final end = widget.input
      .map((r) => r.at)
      .reduce((a, b) => a.isAfter(b) ? a : b);
  late SeriesAnalysis stats;
  late Map<Observation, String> diff;
  late List<Observation> alerts;
  late Map<Observation, Observation> previous;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _refresh() {
    stats = SeriesAnalysis(
      widget.input.where((r) => source.isEmpty || source == r.source),
      minutes: minutes,
      end: widget.input.isEmpty ? null : end,
    );
    diff = changes(stats.rows);
    previous = {};
    final last = <(String, String), Observation>{};
    for (final r in stats.rows) {
      final prior = last[r.seriesKey];
      if (prior != null) previous[r] = prior;
      last[r.seriesKey] = r;
    }
    alerts = stats.rows.where((r) => r.abnormal).toList();
    final keys = stats.numbers.keys;
    if (!keys.contains(metric)) {
      metric = [
        '往返耗时 ms',
        '本轮耗时 ms',
        '总耗时 ms',
        '速率 Mbps',
        '偏差 ms',
        ...keys,
      ].where(keys.contains).firstOrNull;
    }
    if (!keys.contains(second) || second == metric) second = null;
  }

  Widget _select(
    String label,
    String value,
    Map<String, String> items,
    ValueChanged<String> change, {
    double width = 180,
  }) => SizedBox(
    width: width,
    child: DropdownButtonFormField<String>(
      key: ValueKey((label, value)),
      initialValue: value,
      isExpanded: true,
      menuMaxHeight: 330,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
      items: [
        for (final e in items.entries)
          DropdownMenuItem(
            value: e.key,
            child: Text(
              e.value,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
      ],
      onChanged: (v) {
        if (v != null) {
          setState(() {
            change(v);
            _refresh();
          });
        }
      },
    ),
  );
  @override
  Widget build(BuildContext context) {
    final compare = widget.baseline != null;
    return DefaultTabController(
      length: compare ? 5 : 4,
      initialIndex: compare ? 4 : 0,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '数据分析 · ${stats.rows.length} 条采样',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  children: [
                    _select(
                      '时间范围',
                      '$minutes',
                      const {
                        '0': '全部时间',
                        '1': '最近 1 分钟',
                        '5': '最近 5 分钟',
                        '30': '最近 30 分钟',
                        '60': '最近 1 小时',
                      },
                      (s) => minutes = int.parse(s),
                      width: 143,
                    ),
                    const SizedBox(width: 10),
                    _select(
                      '采样对象',
                      source,
                      {
                        '': '全部对象',
                        for (final s in sources)
                          if (s.isNotEmpty) s: s,
                      },
                      (s) => source = s,
                      width: 310,
                    ),
                  ],
                ),
              ),
            ),
            TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              tabs: [
                const Tab(text: '质量概览'),
                Tab(text: '异常时间线 ${alerts.length}'),
                Tab(text: '变化记录 ${diff.length}'),
                const Tab(text: '采样明细'),
                if (compare) const Tab(text: '历史对比'),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [
                  _overview(),
                  _list(alerts),
                  _list(diff.keys.toList()),
                  _list(stats.rows),
                  if (compare) _compare(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _overview() {
    final rows = stats.rows;
    if (rows.isEmpty) return const Center(child: Text('该时段无采样'));
    final incidents = stats.incidents;
    final longest = incidents.fold(
      Duration.zero,
      (a, b) => a > b.duration ? a : b.duration,
    );
    final rate = rates(rows);
    final metrics = stats.numbers.keys;
    final selected = metric;
    final rank = <String, List<double>>{};
    if (selected != null) {
      for (final row in rows) {
        if (row.skipped || row.failed || row.metrics[selected] == null) {
          continue;
        }
        (rank[row.source] ??= []).add(row.metrics[selected]!);
      }
    }
    final order =
        [
          for (final e in rank.entries)
            (e.key, Distribution(e.value).average, e.value.length),
        ]..sort(
          (a, b) => selected == '速率 Mbps'
              ? b.$2.compareTo(a.$2)
              : a.$2.compareTo(b.$2),
        );
    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        Text(
          '${trendStamp(rows.first.at)}  —  ${trendStamp(rows.last.at)} · 截至最后采样',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        Text(
          '采样成功率 ${stats.availability}    失败 ${stats.failures} 次    连续失败 ${incidents.length} 段    最长 ${spanLabel(longest)}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (stats.interruptions.isNotEmpty) Text(stats.interruptions),
        if (rate.isNotEmpty) Text(rate),
        const Text(
          '提醒计为已完成。按对象和失败阶段分段，时长估算至恢复或末次同类失败。时间范围以最后采样为准，分位数使用有实测值的样本。',
          style: TextStyle(fontSize: 12),
        ),
        const Divider(),
        SelectableText(diagnosis(stats), style: const TextStyle(height: 1.6)),
        if (selected != null) ...[
          const SizedBox(height: 14),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              _select('趋势指标', selected, {
                for (final k in metrics) k: k,
              }, (v) => metric = v),
              _select('联动指标', second ?? '', {
                '': '关闭',
                for (final k in metrics)
                  if (k != selected) k: k,
              }, (v) => second = v),
            ],
          ),
          const SizedBox(height: 8),
          _Charts(
            rows,
            [selected, ?second],
            (row) => _detail(row),
            key: ValueKey((stats, selected, second)),
          ),
          const Divider(),
          for (final e in stats.numbers.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                '${e.key}  ·  ${e.value.sorted.length} 次    均值 ${number(e.value.average)}    P50 ${number(e.value.percentile(50))}    P95 ${number(e.value.percentile(95))}    P99 ${number(e.value.percentile(99))}    最低 ${number(e.value.sorted.first)}    峰值 ${number(e.value.sorted.last)}    标准差 ${number(e.value.deviation)}',
              ),
            ),
          if (order.length > 1) ...[
            const Divider(),
            Text(
              '$selected · 成功样本均值排序',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            for (final (i, item) in order.indexed)
              Text(
                '${i + 1}.  ${item.$1}    ${number(item.$2)}（${item.$3} 次）  ${i == 0 ? "基准" : "差值 ${number(item.$2 - order.first.$2)}"}',
              ),
          ],
        ],
      ],
    );
  }

  Widget _list(List<Observation> rows) {
    if (rows.isEmpty) return const Center(child: Text('当前范围内没有记录'));
    final starts = {for (final v in stats.incidents) v.first: v};
    return ListView.builder(
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final row = rows[rows.length - i - 1];
        final incident = starts[row];
        final color = netStateColor(
          context,
          row.failed
              ? NetState.error
              : row.warn
              ? NetState.warn
              : NetState.ok,
        );
        return ListTile(
          leading: Icon(Icons.circle, size: 11, color: color),
          title: Text(
            '${trendStamp(row.at)} · ${row.status}',
            style: TextStyle(color: color, fontSize: 14),
          ),
          subtitle: Text(
            [
              row.source,
              if (incident != null)
                '失败 ${incident.count} 次 · ${spanLabel(incident.duration)} · ${incident.open ? "未观察到恢复" : "已恢复"}',
              ?row.facts['判断依据'],
              if (row.facts['异常阶段'] case final stage?) '异常阶段  $stage',
              ?diff[row],
            ].join('\n'),
            maxLines: 5,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _detail(row),
        );
      },
    );
  }

  void _detail(Observation row) {
    final prior = previous[row];
    final maxEnd = row.bars.fold<double>(0, (m, b) => math.max(m, b.$2 + b.$3));
    final total = row.bars.fold<double>(0, (sum, b) => sum + b.$3);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(row.status),
        content: SizedBox(
          width: 720,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SelectableText('${trendStamp(row.at)} · ${row.source}'),
                if (prior != null && row.metrics.isNotEmpty) ...[
                  const Divider(),
                  Text('与上次对比 · ${trendStamp(prior.at)}'),
                  for (final e in row.metrics.entries)
                    if (prior.metrics.containsKey(e.key))
                      _delta(e.key, prior.metrics[e.key], e.value),
                ],
                if (row.bars.isNotEmpty) ...[
                  const Divider(),
                  const Text('阶段瀑布图 · 起点 / 耗时 / 已测阶段占比'),
                  for (final (label, x, w) in row.bars) ...[
                    Text(
                      '$label   ${number(x)} ms / ${number(w)} ms / ${total > 0 ? "${number(100 * w / total)}%" : "—"}',
                    ),
                    LayoutBuilder(
                      builder: (context, box) => SizedBox(
                        height: 12,
                        child: Stack(
                          children: [
                            if (maxEnd > 0)
                              Positioned(
                                left: box.maxWidth * x / maxEnd,
                                width: box.maxWidth * w / maxEnd,
                                height: 8,
                                child: ColoredBox(
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
                const Divider(),
                SelectableText(
                  [
                    ?diff[row],
                    for (final e in row.facts.entries) '${e.key}    ${e.value}',
                    for (final e in row.metrics.entries)
                      '${e.key}    ${number(e.value)}',
                    '',
                    row.detail,
                  ].join('\n'),
                ),
              ],
            ),
          ),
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

  Widget _compare() {
    final baseline = widget.baseline!;
    final before = SeriesAnalysis(
      baseline.where((r) => source.isEmpty || r.source == source),
      minutes: minutes,
      end: baseline.isEmpty
          ? null
          : baseline.map((r) => r.at).reduce((a, b) => a.isAfter(b) ? a : b),
    );
    final after = stats;
    final a = before.numbers, b = after.numbers;
    final fields = {...a.keys, ...b.keys};
    final prior = {for (final r in before.rows) r.source: r};
    final current = {for (final r in after.rows) r.source: r};
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Text(widget.comparison ?? '前次 → 本次'),
        const Text('对比使用两次记录各自的时间范围，其余页签展示本次记录。'),
        Text(
          '成功率  ${before.availability} → ${after.availability}    失败  ${before.failures} → ${after.failures}',
        ),
        Text('前次  ${rates(before.rows)}\n本次  ${rates(after.rows)}'),
        const Divider(),
        const Text('指标均值    前次 → 本次    差值 / 相对变化'),
        for (final k in fields) _delta(k, a[k]?.average, b[k]?.average),
        const Divider(),
        const Text('同一对象的末次记录变化'),
        for (final s in {...prior.keys, ...current.keys})
          SelectableText(
            '$s    ${prior[s] == null
                ? "新增对象"
                : current[s] == null
                ? "本次无采样"
                : changes([prior[s]!, current[s]!], compareRuns: true)[current[s]] ?? "无变化"}',
          ),
      ],
    );
  }

  Widget _delta(String key, double? a, double? b) {
    final delta = a == null || b == null ? null : b - a;
    final relative = delta == null || a == 0
        ? '—'
        : '${number(100 * delta / a!.abs())}%';
    final directional = key.endsWith(' ms') || key == '速率 Mbps';
    final better =
        delta != null && (key == '速率 Mbps' ? delta > 0 : b!.abs() < a!.abs());
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Text(
        '$key    ${a == null ? "—" : number(a)} → ${b == null ? "—" : number(b)}    ${delta == null ? "—" : number(delta)} / $relative',
        style: TextStyle(
          color: !directional || delta == null || delta == 0
              ? null
              : netStateColor(context, better ? NetState.ok : NetState.warn),
        ),
      ),
    );
  }
}

class _Charts extends StatefulWidget {
  const _Charts(this.rows, this.keys, this.open, {super.key});
  final List<Observation> rows;
  final List<String> keys;
  final ValueChanged<Observation> open;
  @override
  State<_Charts> createState() => _ChartsState();
}

class _ChartsState extends State<_Charts> {
  // 每个已选指标至少分配一个有数据的对象。保留这些对象的缺测行，让曲线在缺测处断开。
  late final sources = _visibleSources();
  Set<String> _visibleSources() {
    final result = <String>{};
    for (final key in widget.keys) {
      final eligible = widget.rows.where((r) => r.metrics.containsKey(key));
      if (eligible.isNotEmpty) result.add(eligible.first.source);
    }
    for (final row in widget.rows) {
      if (result.length >= 8) break;
      if (widget.keys.any(row.metrics.containsKey)) result.add(row.source);
    }
    return result;
  }

  late final list = widget.rows
      .where((r) => sources.contains(r.source))
      .toList();
  late int index = list.length - 1;
  late final series = [
    for (final key in widget.keys)
      Distribution(list.map((r) => r.metrics[key]).whereType<double>()),
  ];
  @override
  Widget build(BuildContext context) {
    final row = list[index];
    final scheme = Theme.of(context).colorScheme;
    final colors = [
      scheme.primary,
      scheme.tertiary,
      Colors.teal,
      Colors.orange,
      Colors.pink,
      Colors.blue,
      Colors.purple,
      Colors.brown,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sources.length > 1) Text('按采样顺序绘制，最多展示 8 个对象。可在上方切换对象。'),
        if (sources.length > 1)
          Wrap(
            spacing: 10,
            children: [
              for (final (i, s) in sources.take(8).indexed)
                Text(
                  '● $s',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: colors[i]),
                ),
            ],
          ),
        Text(
          '${trendStamp(row.at)}   ${row.source} · ${row.status}    点击曲线查看该次采样',
        ),
        for (final (i, key) in widget.keys.indexed) ...[
          Text(
            '$key  ${row.metrics[key] == null ? "—" : number(row.metrics[key]!)}      范围 ${number(series[i].sorted.first)} 至 ${number(series[i].sorted.last)}',
          ),
          LayoutBuilder(
            builder: (context, box) {
              int nearest(Offset p) =>
                  ((p.dx / math.max(1, box.maxWidth)) * (list.length - 1))
                      .round()
                      .clamp(0, list.length - 1);
              return GestureDetector(
                onTapUp: (e) => widget.open(list[nearest(e.localPosition)]),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onHover: (e) {
                    final next = nearest(e.localPosition);
                    if (next != index) setState(() => index = next);
                  },
                  child: SizedBox(
                    height: 112,
                    width: box.maxWidth,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        RepaintBoundary(
                          child: CustomPaint(
                            painter: _Graph(list, key, series[i], {
                              for (final (j, s) in sources.take(8).indexed)
                                s: colors[j],
                            }, scheme.outlineVariant),
                          ),
                        ),
                        Positioned(
                          left: list.length == 1
                              ? box.maxWidth / 2
                              : (box.maxWidth - 1) * index / (list.length - 1),
                          width: 1,
                          top: 0,
                          bottom: 0,
                          child: ColoredBox(color: scheme.onSurface),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

class _Graph extends CustomPainter {
  _Graph(this.rows, this.metric, this.data, this.colors, this.grid);
  final List<Observation> rows;
  final String metric;
  final Distribution data;
  final Map<String, Color> colors;
  final Color grid;
  @override
  void paint(Canvas canvas, Size size) {
    final min = data.sorted.first, max = data.sorted.last;
    final pen = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (final f in [0.05, 0.5, 0.95]) {
      canvas.drawLine(
        Offset(0, size.height * f),
        Offset(size.width, size.height * f),
        pen,
      );
    }
    final last = <(String, String), Offset>{};
    for (final (i, r) in rows.indexed) {
      final c = colors[r.source];
      if (c == null) continue;
      final v = r.metrics[metric];
      if (v == null) {
        last.remove(r.seriesKey);
        continue;
      }
      final p = Offset(
        rows.length == 1 ? size.width / 2 : i * size.width / (rows.length - 1),
        size.height * (max == min ? 0.5 : 0.95 - 0.9 * (v - min) / (max - min)),
      );
      pen
        ..color = c
        ..strokeWidth = 1.6;
      if (last[r.seriesKey] case final before?) canvas.drawLine(before, p, pen);
      if (rows.length < 350 || !last.containsKey(r.seriesKey)) {
        canvas.drawCircle(p, 2.4, pen);
      }
      last[r.seriesKey] = p;
    }
  }

  @override
  bool shouldRepaint(_Graph old) =>
      rows != old.rows ||
      metric != old.metric ||
      grid != old.grid ||
      colors.values.firstOrNull != old.colors.values.firstOrNull;
}
