part of 'tools_mqtt.dart';

/// 使用原始词法片段保留数字精度、转义和字段顺序，着色不改变复制内容。
final _token = RegExp(r'"(?:\\.|[^"\\])*"|[^\s{}\[\],:"]+|[{}\[\],:]');
TextSpan _jsonSpan(String raw, bool dark) {
  final spans = <TextSpan>[];
  final tokens = _token.allMatches(raw).iterator;
  var depth = 0;
  String? previous;
  if (!tokens.moveNext()) return TextSpan(text: raw);
  String? next = tokens.current[0];
  while (next != null) {
    final value = next;
    next = tokens.moveNext() ? tokens.current[0] : null;
    final opening = value == '{' || value == '[';
    final closing = value == '}' || value == ']';
    final empty = closing && (previous == '{' || previous == '[');
    if (closing) depth--;
    final newline =
        !empty &&
        (closing || previous == '{' || previous == '[' || previous == ',');
    final prefix = newline
        ? '\n${"  " * depth.clamp(0, 32)}'
        : previous == ':'
        ? ' '
        : '';
    Color? color;
    if (value.startsWith('"')) {
      color = next == ':'
          ? (dark ? const Color(0xFF91C9FF) : const Color(0xFF1453A1))
          : (dark ? const Color(0xFF87E2AF) : const Color(0xFF086233));
    } else if (value == 'true' || value == 'false' || value == 'null') {
      color = dark ? const Color(0xFFDEB2FF) : const Color(0xFF7430A4);
    } else if (!opening && !closing && value != ',' && value != ':') {
      color = dark ? const Color(0xFFFFC081) : const Color(0xFF944009);
    }
    spans.add(
      TextSpan(
        text: '$prefix$value',
        style: color == null ? null : TextStyle(color: color),
      ),
    );
    if (opening) depth++;
    previous = value;
  }
  return TextSpan(children: spans);
}

class _MessageBody extends StatelessWidget {
  const _MessageBody(this.body, this.pretty);
  final String body;
  final bool pretty;
  @override
  Widget build(BuildContext context) {
    const style = TextStyle(
      fontFamily: 'Menlo',
      fontFamilyFallback: ['Consolas', 'monospace'],
      fontSize: 12.5,
      height: 1.42,
    );
    if (body.length > 65536) {
      return SelectableText(
        '${body.substring(0, 65536)}\n… 内容较长，复制可获取完整消息',
        style: style,
      );
    }
    if (pretty) {
      return SelectableText.rich(
        _jsonSpan(body, Theme.of(context).brightness == Brightness.dark),
        style: style,
      );
    }
    return SelectableText(body.isEmpty ? '（空消息）' : body, style: style);
  }
}

class _MqttFeed extends StatefulWidget {
  const _MqttFeed({
    super.key,
    required this.messages,
    this.channels,
    this.clearChannel,
    this.onClear,
    this.onAnalyze,
    this.onReuse,
    this.colorFor,
  });
  final List<MqttLogEntry> messages;
  final _ChannelFilter? channels;
  final VoidCallback? clearChannel, onClear;
  final ValueChanged<List<MqttLogEntry>>? onAnalyze;
  final ValueChanged<MqttLogEntry>? onReuse;
  final Color? Function(String topic)? colorFor;
  @override
  State<_MqttFeed> createState() => _MqttFeedState();
}

class _MqttFeedState extends State<_MqttFeed> {
  final _search = TextEditingController();
  _MsgFilter _filter = _MsgFilter.all;
  _PayloadFormat _view = _PayloadFormat.json;
  bool _multi = false;
  final _picked = <MqttLogEntry>{};
  bool _foldAll = false;
  // 按消息对象保存状态，插入新消息或翻页时不会折叠到其他行。
  var _folded = Expando<bool>();
  final _jsonValid = Expando<bool>();

  bool _isJson(MqttLogEntry entry, String body) {
    final cached = _jsonValid[entry];
    if (cached != null) return cached;
    try {
      jsonDecode(body);
      return _jsonValid[entry] = true;
    } on FormatException {
      return _jsonValid[entry] = false;
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  String _body(MqttLogEntry row) =>
      row.note ??
      (_view == _PayloadFormat.json ? _PayloadFormat.text : _view).decode(
        row.payload,
      );

  List<MqttLogEntry> get _visible {
    final term = _search.text.trim().toLowerCase();
    final channels = widget.channels;
    return widget.messages.where((m) {
      if (m.note != null) {
        return channels == null &&
            _filter == _MsgFilter.all &&
            m.note!.toLowerCase().contains(term);
      }
      if (_filter == _MsgFilter.sent && !m.outgoing ||
          _filter == _MsgFilter.received && m.outgoing) {
        return false;
      }
      if (channels != null && !channels.matches(m.topic)) return false;
      return term.isEmpty ||
          m.topic.toLowerCase().contains(term) ||
          _body(m).toLowerCase().contains(term);
    }).toList();
  }

  void _toggle(MqttLogEntry row) => setState(() {
    if (!_picked.add(row)) _picked.remove(row);
  });

  @override
  void didUpdateWidget(_MqttFeed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.channels != widget.channels ||
        oldWidget.messages != widget.messages) {
      _picked.clear();
      _multi = false;
    }
  }

  // 二进制载荷中的 NUL 在 Windows 文本剪贴板会导致后续内容被截断。
  String _copyBody(MqttLogEntry m) {
    if (m.note != null ||
        _view == _PayloadFormat.hex ||
        _view == _PayloadFormat.base64) {
      return _body(m);
    }
    if (!m.payload.contains(0)) {
      try {
        return utf8.decode(m.payload);
      } on FormatException {
        // 非 UTF-8 消息改用无损的十六进制表示。
      }
    }
    return 'HEX: ${NetParsers.hex(m.payload)}';
  }

  Future<void> _writeClipboard(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) AppToast.show(context, '已复制');
    } catch (_) {
      if (mounted) AppToast.show(context, '复制失败，请稍后重试');
    }
  }

  void _copy(List<MqttLogEntry> selected) {
    final text = selected
        .map((m) {
          final label = m.note != null
              ? '事件'
              : m.outgoing
              ? '发送'
              : '接收';
          return '[${m.stamp}] $label ${m.topic}\n${_copyBody(m)}';
        })
        .join('\n\n');
    unawaited(_writeClipboard(text));
  }

  @override
  Widget build(BuildContext context) {
    final rows = _visible;
    if (_multi && _picked.isNotEmpty) _picked.retainAll(rows);
    final chosen = _multi
        ? rows.where(_picked.contains).toList()
        : <MqttLogEntry>[];
    final all = chosen.isNotEmpty && chosen.length == rows.length;
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: _multi
                ? Row(
                    children: [
                      Checkbox(
                        value: all,
                        onChanged: (v) => setState(() {
                          _picked.clear();
                          if (v!) _picked.addAll(rows);
                        }),
                      ),
                      Expanded(
                        child: Text(
                          '全选 · 已选 ${chosen.length}/${rows.length}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.copy, size: 16),
                        label: const Text('复制所选'),
                        onPressed: chosen.isEmpty ? null : () => _copy(chosen),
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          _multi = false;
                          _picked.clear();
                        }),
                        child: const Text('取消'),
                      ),
                    ],
                  )
                : _toolbar(rows),
          ),
          if (widget.channels != null)
            Material(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: InkWell(
                onTap: widget.clearChannel,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${widget.channels!.label} · ${rows.length} 条',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(
                              context,
                            ).colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                      Text(
                        '显示全部 ×',
                        style: TextStyle(
                          color: Theme.of(
                            context,
                          ).colorScheme.onPrimaryContainer,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text(widget.messages.isEmpty ? '暂无消息' : '没有匹配的消息'),
                  )
                : ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final m = rows[rows.length - i - 1];
                      return KeyedSubtree(
                        key: ObjectKey(m),
                        child: _row(context, m),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _toolbar(List<MqttLogEntry> rows) {
    final search = Row(
      children: [
        PopupMenuButton<_MsgFilter>(
          tooltip: '消息方向',
          initialValue: _filter,
          onSelected: (v) => setState(() => _filter = v),
          itemBuilder: (_) => const [
            PopupMenuItem(value: _MsgFilter.all, child: Text('全部消息')),
            PopupMenuItem(value: _MsgFilter.received, child: Text('仅接收')),
            PopupMenuItem(value: _MsgFilter.sent, child: Text('仅发送')),
          ],
          child: Row(
            children: [
              Text(switch (_filter) {
                _MsgFilter.all => '全部',
                _MsgFilter.received => '接收',
                _MsgFilter.sent => '发送',
              }, style: const TextStyle(fontSize: 13)),
              const Icon(Icons.arrow_drop_down),
            ],
          ),
        ),
        const SizedBox(width: 5),
        Expanded(
          child: TextField(
            controller: _search,
            onChanged: (_) => setState(() {}),
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              hintText: '搜索频道或内容',
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 9,
                vertical: 9,
              ),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close, size: 15),
                      onPressed: () => setState(_search.clear),
                    ),
            ),
          ),
        ),
      ],
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PopupMenuButton<_PayloadFormat>(
          tooltip: '显示格式',
          initialValue: _view,
          onSelected: (v) => setState(() => _view = v),
          itemBuilder: (_) => [
            for (final format in _PayloadFormat.values)
              PopupMenuItem(value: format, child: Text(format.label)),
          ],
          child: Row(
            children: [
              Text(_view.label, style: const TextStyle(fontSize: 12)),
              const Icon(Icons.arrow_drop_down),
            ],
          ),
        ),
        TextButton.icon(
          onPressed: rows.isEmpty ? null : () => setState(() => _multi = true),
          icon: const Icon(Icons.checklist, size: 17),
          label: const Text('多选'),
        ),
        if (_view == _PayloadFormat.json || _view == _PayloadFormat.text)
          IconButton(
            tooltip: _foldAll ? '展开全部 JSON' : '折叠全部 JSON',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _foldAll ? Icons.unfold_more : Icons.unfold_less,
              size: 18,
            ),
            onPressed: () => setState(() {
              _foldAll = !_foldAll;
              _folded = Expando<bool>();
            }),
          ),
        if (widget.onAnalyze != null)
          IconButton(
            tooltip: '消息分析',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.bar_chart, size: 18),
            onPressed: rows.isEmpty ? null : () => widget.onAnalyze!(rows),
          ),
        if (widget.onClear != null)
          IconButton(
            tooltip: '清空显示，保留历史',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_sweep_outlined, size: 18),
            onPressed: widget.messages.isEmpty ? null : widget.onClear,
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        if (bounds.maxWidth < 470) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              search,
              Align(alignment: Alignment.centerRight, child: actions),
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: search),
            const SizedBox(width: 6),
            actions,
          ],
        );
      },
    );
  }

  Widget _row(BuildContext context, MqttLogEntry m) {
    final scheme = Theme.of(context).colorScheme;
    final picked = _picked.contains(m);
    final time = m.stamp.substring(11);
    final body = _body(m);
    final accent = m.outgoing
        ? scheme.primary
        : widget.colorFor?.call(m.topic) ?? scheme.outline;
    final json =
        m.note == null &&
        body.length <= 65536 &&
        (_view == _PayloadFormat.json || _view == _PayloadFormat.text) &&
        _isJson(m, body);
    final foldable =
        json &&
        (body.trimLeft().startsWith('{') || body.trimLeft().startsWith('['));
    final folded = foldable && (_folded[m] ?? _foldAll);
    final copy = IconButton(
      tooltip: '复制消息',
      icon: const Icon(Icons.copy_outlined, size: 16),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
      padding: EdgeInsets.zero,
      onPressed: () => _writeClipboard(_copyBody(m)),
    );
    final content = m.note != null
        ? Row(
            children: [
              Expanded(
                child: Text(
                  '$time  $body',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: NetLog.noteColor(context, body),
                  ),
                ),
              ),
              if (!_multi) copy,
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    m.outgoing ? Icons.north_east : Icons.south_west,
                    size: 15,
                    color: accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Tooltip(
                      message: m.topic,
                      child: Text(
                        m.topic,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  if (!_multi) copy,
                  if (!_multi && widget.onReuse != null && m.outgoing)
                    IconButton(
                      tooltip: '填入发布面板',
                      icon: const Icon(Icons.replay, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => widget.onReuse!(m),
                    ),
                ],
              ),
              Wrap(
                spacing: 10,
                children: [
                  Text(
                    '$time · ${m.outgoing ? "发送" : "接收"} · ${m.payload.length} B · QoS ${m.qos}${m.retained ? " · 保留" : ""}',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (foldable) ...[
                    InkWell(
                      onTap: () => setState(() => _folded[m] = !folded),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            folded ? Icons.chevron_right : Icons.expand_more,
                            size: 16,
                            color: scheme.primary,
                          ),
                          Text(
                            folded ? '展开 JSON' : '折叠 JSON',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                    InkWell(
                      onTap: () => showMessageJson(context, m.payload),
                      child: Text(
                        '树形查看',
                        style: TextStyle(fontSize: 12, color: scheme.primary),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 5),
              if (folded)
                Text(
                  body.replaceAll(RegExp(r'[\r\n]+'), ' '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                )
              else
                _MessageBody(body, json && _view == _PayloadFormat.json),
            ],
          );
    return Container(
      decoration: BoxDecoration(
        color: picked
            ? scheme.primaryContainer.withValues(alpha: 0.55)
            : m.note != null
            ? null
            : m.outgoing
            ? scheme.primary.withValues(alpha: 0.07)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(7),
        border: picked
            ? Border.all(color: scheme.primary, width: 1.4)
            : m.note == null
            ? Border(left: BorderSide(color: accent, width: 3))
            : null,
      ),
      margin: const EdgeInsets.symmetric(vertical: 3),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      child: !_multi
          ? content
          : InkWell(
              onTap: () => _toggle(m),
              child: Row(
                children: [
                  Checkbox(value: picked, onChanged: (_) => _toggle(m)),
                  Expanded(child: IgnorePointer(child: content)),
                ],
              ),
            ),
    );
  }
}

Future<void> _openHistory(BuildContext context, MqttArchive archive) async {
  try {
    final runs = await archive.list();
    if (!context.mounted) return;
    if (runs.isEmpty) {
      AppToast.show(context, archive.error ?? '暂无 MQTT 历史日志');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => _HistoryDialog(runs),
    );
  } catch (e) {
    if (context.mounted) AppToast.show(context, '读取历史失败 · $e');
  }
}

class _HistoryDialog extends StatefulWidget {
  const _HistoryDialog(this.runs);
  final List<MqttRun> runs;
  @override
  State<_HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends State<_HistoryDialog> {
  int _index = 0;
  final _rows = <MqttLogEntry>[];
  int? _before;
  bool _loading = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _loading = true;
    try {
      final page = await widget.runs[_index].read(before: _before);
      if (!mounted) return;
      _rows.insertAll(0, page.rows);
      _before = page.before;
    } catch (e) {
      if (mounted) AppToast.show(context, '无法读取日志 · $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(22),
    child: SizedBox(
      width: 980,
      height: 720,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            Row(
              children: [
                const Text(
                  '历史日志',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: _index,
                    items: [
                      for (final (i, run) in widget.runs.indexed)
                        DropdownMenuItem(
                          value: i,
                          child: Text(
                            run.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                    ],
                    onChanged: _loading
                        ? null
                        : (v) {
                            setState(() {
                              _index = v!;
                              _rows.clear();
                              _before = null;
                            });
                            _load();
                          },
                  ),
                ),
                IconButton(
                  tooltip: '关闭历史',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '最近 20 轮 · 已加载 ${_rows.length} 条',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (_loading)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if ((_before ?? 0) > 0)
                  TextButton(
                    onPressed: () {
                      setState(() {});
                      _load();
                    },
                    child: const Text('加载更早记录'),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Expanded(
              child: _MqttFeed(key: ValueKey(_index), messages: _rows),
            ),
          ],
        ),
      ),
    ),
  );
}
