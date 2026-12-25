part of 'tools_mqtt.dart';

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
        jsonTextSpan(body, Theme.of(context).brightness == Brightness.dark),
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
    this.live = false,
    this.showDeviceSn = false,
    this.channels,
    this.subscriptions = const [],
    this.onClear,
    this.onAnalyze,
    this.onReuse,
    this.colorFor,
    this.aliases = const {},
    this.showTopics = true,
  });
  final List<MqttLogEntry> messages;
  final bool live, showDeviceSn;
  final _ChannelFilter? channels;
  final List<_MqttSub> subscriptions;
  final VoidCallback? onClear;
  final ValueChanged<List<MqttLogEntry>>? onAnalyze;
  final ValueChanged<MqttLogEntry>? onReuse;
  final Color? Function(String topic)? colorFor;
  final Map<String, String> aliases;
  final bool showTopics;

  String? aliasOf(String topic) {
    final exact = aliases[topic];
    if (exact != null && exact.isNotEmpty) return exact;
    for (final entry in aliases.entries) {
      if (entry.value.isNotEmpty &&
          MqttLiteClient.topicMatches(entry.key, topic)) {
        return entry.value;
      }
    }
    return null;
  }

  String displayTopic(String topic) {
    final alias = aliasOf(topic);
    if (showTopics || alias == null) return topic;
    final sn = showDeviceSn ? mqttDeviceCode(topic) : null;
    return sn == null ? alias : '$alias · $sn';
  }

  @override
  State<_MqttFeed> createState() => _MqttFeedState();
}

class _MqttFeedState extends State<_MqttFeed> {
  final _search = TextEditingController();
  _MsgFilter _filter = _MsgFilter.all;
  _PayloadFormat _view = _PayloadFormat.json;
  bool _multi = false;
  final _picked = <MqttLogEntry>{};
  final _copyFocus = FocusNode();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _center = UniqueKey();
  bool _follow = true;
  MqttLogEntry? _anchor, _seenTail, _arrival;

  @override
  void initState() {
    super.initState();
    _seenTail = widget.messages.lastOrNull;
  }

  void _setFollow(bool value, List<MqttLogEntry> rows) {
    if (value == _follow) return;
    if (value && _scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _follow = value;
      _anchor = value ? null : rows.lastOrNull;
      _arrival = null;
    });
  }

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
    _copyFocus.dispose();
    _scroll.dispose();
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
    if (term.isEmpty && channels == null && _filter == _MsgFilter.all) {
      return widget.messages.toList(growable: false);
    }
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
          (widget.aliasOf(m.topic)?.toLowerCase().contains(term) ?? false) ||
          _body(m).toLowerCase().contains(term);
    }).toList();
  }

  void _toggle(MqttLogEntry row) => setState(() {
    _copyFocus.requestFocus();
    if (!_picked.add(row)) _picked.remove(row);
  });

  @override
  void didUpdateWidget(_MqttFeed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.channels != widget.channels ||
        oldWidget.messages != widget.messages) {
      _picked.clear();
      _multi = false;
      _anchor = null;
      _arrival = null;
      _seenTail = widget.messages.lastOrNull;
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
    return 'HEX: ${HexBytes.format(m.payload)}';
  }

  void _copy(List<MqttLogEntry> selected, {bool send = false}) {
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
    if (send) {
      unawaited(captureNote(context, 'MQTT', text));
      return;
    }
    unawaited(copyText(context, text));
  }

  @override
  Widget build(BuildContext context) {
    final rows = _visible;
    final devices = widget.channels?.deviceCodes(widget.subscriptions, rows);
    final latest = widget.live && _follow && !_multi ? rows.lastOrNull : null;
    // 会话原地追加及淘汰记录，按对象身份判断新批次，筛选或重绘不重播。
    final tail = widget.messages.lastOrNull;
    if (!identical(tail, _seenTail)) {
      // 只检查这一批，避免筛掉高频消息时反向遍历整份历史。
      if (latest != null &&
          (identical(latest, tail) ||
              widget.messages.reversed
                  .takeWhile((m) => !identical(m, _seenTail))
                  .contains(latest))) {
        _arrival = latest;
      }
      _seenTail = tail;
    }
    if (_arrival != latest) _arrival = null;
    final scheme = Theme.of(context).colorScheme;
    if (_multi && _picked.isNotEmpty) _picked.retainAll(rows);
    final chosen = _multi
        ? rows.where(_picked.contains).toList()
        : <MqttLogEntry>[];
    return NetPanel(
      padding: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: _multi
                ? MessageSelectionBar(
                    focusNode: _copyFocus,
                    selected: chosen.length,
                    total: rows.length,
                    onNote: () => _copy(chosen, send: true),
                    onCopy: () => _copy(chosen),
                    onAll: (v) => setState(() {
                      _picked.clear();
                      if (v) _picked.addAll(rows);
                    }),
                    onCancel: () => setState(() {
                      _multi = false;
                      if (_follow) _anchor = null;
                      _picked.clear();
                    }),
                  )
                : _toolbar(rows),
          ),
          if (devices != null && devices.isNotEmpty)
            ColoredBox(
              color: scheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Tooltip(
                        message: devices.join('、'),
                        child: Text(
                          'SN ${devices.join('、')}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '共 ${devices.length} 台',
                      style: TextStyle(
                        color: scheme.onPrimaryContainer,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text(widget.messages.isEmpty ? '暂无消息' : '没有匹配的消息'),
                  )
                : SelectionArea(child: _messageList(rows, latest)),
          ),
        ],
      ),
    );
  }

  Widget _messageList(List<MqttLogEntry> rows, MqttLogEntry? latest) {
    // 取消跟随后，以原来的末条为滚动原点。新消息向下延伸，变高的 JSON 也不会挤走正在阅读的行。
    var anchor = _anchor == null ? -1 : rows.lastIndexOf(_anchor!);
    // 5000 条上限会挤掉取消跟随时的末条。改钉仍留在列表里最接近旧位置的一条，避免视口跳回最新。
    if (!_follow &&
        anchor < 0 &&
        rows.isNotEmpty &&
        (_anchor == null ||
            !widget.messages.any((m) => identical(m, _anchor)))) {
      _anchor = rows.first;
      anchor = rows.lastIndexOf(_anchor!);
    }
    final split = anchor < 0 ? rows.length : anchor + 1;
    Widget item(BuildContext context, MqttLogEntry m) => KeyedSubtree(
      key: ObjectKey(m),
      child: _row(context, m, latest: identical(m, latest)),
    );
    return NotificationListener<UserScrollNotification>(
      onNotification: (notification) {
        if (widget.live &&
            _follow &&
            notification.depth == 0 &&
            notification.direction == ScrollDirection.reverse) {
          _setFollow(false, rows);
        }
        return false;
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: CustomScrollView(
          controller: _scroll,
          reverse: true,
          center: _center,
          slivers: [
            if (split < rows.length)
              SliverList.builder(
                itemCount: rows.length - split,
                itemBuilder: (context, i) => item(context, rows[split + i]),
              ),
            SliverList.builder(
              key: _center,
              itemCount: split,
              itemBuilder: (context, i) => item(context, rows[split - i - 1]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolbar(List<MqttLogEntry> rows) {
    final search = Row(
      children: [
        if (widget.live) ...[
          Checkbox(
            key: const ValueKey('mqtt-follow'),
            value: _follow,
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onChanged: (value) => _setFollow(value!, rows),
          ),
          InkWell(
            onTap: () => _setFollow(!_follow, rows),
            child: const Text('跟随最新', style: TextStyle(fontSize: 12)),
          ),
          const SizedBox(width: 10),
        ],
        PopupMenuButton<_MsgFilter>(
          tooltip: '消息方向',
          initialValue: _filter,
          onSelected: (v) => setState(() => _filter = v),
          itemBuilder: (_) => const [
            PopupMenuItem(value: _MsgFilter.all, child: Text('收发消息')),
            PopupMenuItem(value: _MsgFilter.received, child: Text('仅接收')),
            PopupMenuItem(value: _MsgFilter.sent, child: Text('仅发送')),
          ],
          child: Row(
            children: [
              Text(switch (_filter) {
                _MsgFilter.all => '收发',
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
          onPressed: rows.isEmpty
              ? null
              : () => setState(() {
                  if (widget.live && _follow) _anchor = rows.last;
                  _multi = true;
                }),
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
        if (bounds.maxWidth < (widget.live ? 540 : 470)) {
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

  Widget _row(BuildContext context, MqttLogEntry m, {required bool latest}) {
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
      onPressed: () => copyText(context, _copyBody(m)),
    );
    final badge = Text(
      '最新',
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.bold,
        color: scheme.primary,
      ),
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
              if (latest) badge,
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
                        widget.displayTopic(m.topic),
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  if (latest) badge,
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
    final card = Container(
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
                  Expanded(
                    child: SelectionContainer.disabled(
                      child: IgnorePointer(child: content),
                    ),
                  ),
                ],
              ),
            ),
    );
    if (!latest) return card;
    final animate =
        identical(m, _arrival) && !MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      key: const ValueKey('mqtt-latest'),
      tween: Tween(begin: animate ? 1.0 : 0.0, end: 0.0),
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
      child: RepaintBoundary(child: card),
      builder: (context, t, child) => DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.primary.withValues(alpha: 0.12 + t * 0.20),
          borderRadius: BorderRadius.circular(7),
          border: Border(right: BorderSide(color: scheme.primary, width: 3)),
        ),
        child: child,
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
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _load(reset: true);
  }

  Future<void> _load({bool reset = false}) async {
    if (!reset && _loading) return;
    final epoch = reset ? ++_epoch : _epoch;
    if (reset) {
      _rows.clear();
      _before = null;
    }
    _loading = true;
    try {
      final index = _index;
      final before = _before;
      final page = await widget.runs[index].read(before: before);
      if (!mounted || epoch != _epoch || index != _index) return;
      _rows.insertAll(0, page.rows);
      _before = page.before;
    } catch (e) {
      if (mounted) AppToast.show(context, '无法读取日志 · $e');
    } finally {
      if (epoch == _epoch) {
        _loading = false;
        if (mounted) setState(() {});
      }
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
                            setState(() => _index = v!);
                            _load(reset: true);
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
                    onPressed: _loading
                        ? null
                        : () {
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
