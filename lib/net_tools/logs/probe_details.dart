part of 'probe_log.dart';

// 只格式化完整对象和数组。预览可能已截断，解析失败时保留全部原文。
TextSpan? _formattedJson(BuildContext context, String text) {
  if (text.length > 65536) return null;
  final raw = text.trim();
  if (!raw.startsWith('{') && !raw.startsWith('[')) return null;
  try {
    jsonDecode(raw);
  } on FormatException {
    return null;
  }
  return jsonTextSpan(raw, Theme.of(context).brightness == Brightness.dark);
}

const _detailStyle = TextStyle(
  fontFamily: 'Menlo',
  fontFamilyFallback: ['Consolas', 'monospace'],
  fontSize: 12.5,
  height: 1.5,
  fontFeatures: [FontFeature.tabularFigures()],
);

class _ProbeDetails extends StatelessWidget {
  const _ProbeDetails({
    required this.log,
    required this.title,
    required this.row,
  });

  final ProbeLog log;
  final String title;
  final ProbeRow row;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pages = <String, Widget>{
      '概览': _overview(context),
      if (row.bodyPreview case final body?) '响应体': _ResponsePreview(body),
      if (row.responseHeaders.isNotEmpty)
        '响应头': _fields(context, row.responseHeaders, headers: true),
      if (row.detail.isNotEmpty)
        (log.detailColumn ?? (row.hop == null ? '补充信息' : '链路详情')): _notes(
          context,
        ),
    };
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800, maxHeight: 610),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '$title · ${row.cells.first}',
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '复制详情',
                    icon: const Icon(Icons.copy_outlined, size: 18),
                    onPressed: () => copyText(context, log.describe(row)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(50, 34),
                    ),
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
            Flexible(
              child: pages.length == 1
                  ? pages.values.single
                  : DefaultTabController(
                      length: pages.length,
                      child: Column(
                        children: [
                          TabBar(
                            isScrollable: true,
                            tabAlignment: TabAlignment.start,
                            tabs: [
                              for (final name in pages.keys)
                                Tab(text: name, height: 36),
                            ],
                          ),
                          Expanded(
                            child: TabBarView(children: pages.values.toList()),
                          ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _overview(BuildContext context) {
    final phases =
        row.timings.entries
            .where(
              (e) =>
                  row.hop != null &&
                  e.value.kind != TimingKind.ttfb &&
                  e.value.kind != TimingKind.total &&
                  e.value.ms != null &&
                  e.value.ms! > 0,
            )
            .toList()
          ..sort((a, b) => b.value.ms!.compareTo(a.value.ms!));
    final measured = phases.fold(0.0, (sum, e) => sum + e.value.ms!);

    return SelectionArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(16),
        children: [
          if (measured > 0) ...[
            Text(
              '已测阶段占比 · 最长阶段为${log.columns[phases.first.key].$1}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 10,
              child: Row(
                children: [
                  for (final e in phases)
                    Expanded(
                      flex: max(1, (10000 * e.value.ms! / measured).round()),
                      child: Tooltip(
                        message:
                            '${log.columns[e.key].$1} · ${logMs(e.value.ms)}',
                        child: Container(
                          margin: const EdgeInsets.only(right: 1),
                          color: e.value.color(context),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                for (final e in phases)
                  Text(
                    '${log.columns[e.key].$1} ${(100 * e.value.ms! / measured).toStringAsFixed(1)}%',
                    style: TextStyle(
                      fontSize: 12,
                      color: e.value.color(context),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],

          for (final (i, column) in log.columns.indexed)
            _field(
              context,
              column.$1,
              row.cells[i],
              i,
              color: i == 1
                  ? netStateColor(context, row.state)
                  : row.sample(i) == null
                  ? null
                  : row.timings[i]?.color(context),
            ),
        ],
      ),
    );
  }

  Widget _notes(BuildContext context) {
    final json = _formattedJson(context, row.detail);
    if (json != null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: SelectableText.rich(json, style: _detailStyle),
      );
    }
    return _fields(context, const LineSplitter().convert(row.detail));
  }

  Widget _fields(
    BuildContext context,
    List<String> lines, {
    bool headers = false,
  }) {
    // 响应头允许重名，值也可能有冒号。链路和证书的文本按首个列间隔对齐。
    final separator = headers ? RegExp(':') : RegExp(r' {2,}');
    return SelectionArea(
      child: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: lines.length,
        itemBuilder: (context, index) {
          final line = lines[index];
          final json = headers ? null : _formattedJson(context, line);
          final split = json == null ? separator.firstMatch(line) : null;
          return split == null || split.start == 0
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 6,
                    horizontal: 10,
                  ),
                  child: Text.rich(
                    json ?? netLogSpan(context, line, NetLog.line),
                    style: _detailStyle,
                  ),
                )
              : _field(
                  context,
                  line.substring(0, split.start),
                  line.substring(split.end).trimLeft(),
                  index,
                  header: headers,
                );
        },
      ),
    );
  }

  Widget _field(
    BuildContext context,
    String label,
    String value,
    int index, {
    Color? color,
    bool header = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final formatted = _formattedJson(context, value);
    return ColoredBox(
      color: index.isEven
          ? scheme.surfaceContainerHighest.withValues(alpha: 0.45)
          : Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: min(
                header ? 190.0 : 120.0,
                MediaQuery.sizeOf(context).width * 0.25,
              ),
              child: Text(
                label,
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12.5,
                  height: 1.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text.rich(
                formatted ?? TextSpan(text: value),
                style: _detailStyle.copyWith(color: color ?? scheme.onSurface),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ResponsePreview extends StatefulWidget {
  const _ResponsePreview(this.raw);
  final String raw;
  @override
  State<_ResponsePreview> createState() => _ResponsePreviewState();
}

class _ResponsePreviewState extends State<_ResponsePreview> {
  bool _original = false;

  @override
  Widget build(BuildContext context) {
    final json = _formattedJson(context, widget.raw);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text('响应体预览（最多 2 KiB）', style: TextStyle(fontSize: 12)),
              ),
              if (json != null)
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(0, 32)),
                  onPressed: () => setState(() => _original = !_original),
                  child: Text(_original ? '格式化 JSON' : '查看原文'),
                ),
              IconButton(
                tooltip: '复制响应体原文',
                icon: const Icon(Icons.copy_outlined, size: 17),
                onPressed: () => copyText(context, widget.raw),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: json != null && !_original
                ? SelectableText.rich(json, style: _detailStyle)
                : SelectableText(widget.raw, style: _detailStyle),
          ),
        ),
      ],
    );
  }
}
