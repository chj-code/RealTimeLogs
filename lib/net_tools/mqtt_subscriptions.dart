part of 'tools_mqtt.dart';

enum _ChannelMode {
  single('单选'),
  include('多选频道'),
  exclude('排除频道');

  const _ChannelMode(this.label);
  final String label;
}

/// 消息视图独立维护筛选条件，不修改代理上的订阅。
class _ChannelFilter {
  _ChannelFilter({
    this.mode = _ChannelMode.single,
    this.device,
    Iterable<String> topics = const [],
  }) : topics = Set.unmodifiable(topics);
  final _ChannelMode mode;
  final String? device;
  final Set<String> topics;
  late final _wildcards = topics
      .where((t) => t.contains('+') || t.contains('#'))
      .toList();
  bool get active => device != null || topics.isNotEmpty;
  bool get excluding => mode == _ChannelMode.exclude;
  String get label {
    if (topics.isEmpty) return 'device/$device/#';
    if (mode == _ChannelMode.single) return topics.single;
    return '${excluding ? "已排除" : "已选"} ${topics.length} 个频道';
  }

  bool matches(String topic) {
    if (device != null && mqttDeviceCode(topic) != device) return false;
    if (topics.isEmpty) return true;
    final hit =
        topics.contains(topic) ||
        _wildcards.any(
          (pattern) => MqttLiteClient.topicMatches(pattern, topic),
        );
    return excluding ? !hit : hit;
  }

  _ChannelFilter withTopics(Iterable<String> next) =>
      _ChannelFilter(mode: mode, device: device, topics: next);

  _ChannelFilter changeMode(_ChannelMode next) => _ChannelFilter(
    device: device,
    mode: next,
    topics: next == _ChannelMode.single ? const [] : topics,
  );

  _ChannelFilter toggle(String topic) {
    if (mode == _ChannelMode.single) {
      return withTopics(topics.contains(topic) ? const [] : [topic]);
    }
    final next = {...topics};
    if (!next.add(topic)) next.remove(topic);
    return withTopics(next);
  }
}

class _ChannelChoice {
  const _ChannelChoice(this.subs, this.code);
  final List<_MqttSub> subs;
  final String? code;
}

class _ChannelDialog extends StatefulWidget {
  const _ChannelDialog({
    required this.device,
    required this.code,
    required this.existing,
    required this.color,
    this.editing,
  });
  final bool device;
  final String code;
  final List<_MqttSub> existing;
  final Color color;
  final _MqttSub? editing;

  @override
  State<_ChannelDialog> createState() => _ChannelDialogState();
}

class _ChannelDialogState extends State<_ChannelDialog> {
  late final _input = TextEditingController(text: widget.editing?.topic);
  late final _alias = TextEditingController(text: widget.editing?.alias);
  late final _code = TextEditingController(text: widget.code);
  late final _deviceRows = [
    for (final name in deviceChannels(widget.code))
      TextEditingController(text: name),
  ];
  final _selected = List.filled(deviceChannelPaths.length, true);
  late Color _color = widget.editing?.color ?? widget.color;
  late final _hex = TextEditingController(text: _rgb(_color));
  late bool _custom = !_topicColors.contains(_color);

  String _rgb(Color color) =>
      color.toARGB32().toRadixString(16).substring(2).toUpperCase();
  Color? get _customColor {
    final raw = _hex.text.trim().replaceFirst(RegExp(r'^#'), '');
    if (!RegExp(r'^[a-fA-F0-9]{6}$').hasMatch(raw)) return null;
    return Color(0xff000000 | int.parse(raw, radix: 16));
  }

  late int _qos = widget.editing?.qos ?? 0;
  bool get _edit => widget.editing != null;

  @override
  void dispose() {
    for (final ctrl in [_input, _alias, _code, _hex, ..._deviceRows]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  void _updateCode(String code) {
    for (final row in _deviceRows) {
      final parts = row.text.split('/');
      if (parts.length >= 3 && parts.first == 'device') {
        parts[1] = code.trim();
        row.text = parts.join('/');
      }
    }
    setState(() {});
  }

  List<String> get _topics {
    if (_edit) return [_input.text.trim()];
    return <String>{
      if (widget.device)
        for (final (i, row) in _deviceRows.indexed)
          if (_selected[i]) row.text.trim(),
      ...splitMqttChannels(_input.text),
    }.toList();
  }

  void _submit() {
    final code = _code.text.trim();
    if (widget.device &&
        (code.isEmpty || RegExp(r'[\s/+#,，;；、]').hasMatch(code))) {
      AppToast.show(context, '请输入有效设备码，不能包含空格、分隔符或通配符');
      return;
    }
    final topics = _topics;
    if (topics.isEmpty) {
      AppToast.show(context, '请填写或勾选频道');
      return;
    }
    for (final t in topics) {
      final error = channelError(t);
      if (error != null) {
        AppToast.show(context, '$error · $t');
        return;
      }
    }
    if (_edit &&
        widget.existing.any(
          (sub) => sub != widget.editing && sub.topic == topics.single,
        )) {
      AppToast.show(context, '这个频道已经存在');
      return;
    }
    if (_custom && _customColor == null) {
      AppToast.show(context, '请填写 6 位十六进制颜色值');
      return;
    }
    final start = _topicColors.indexOf(_color);
    Navigator.pop(
      context,
      _ChannelChoice([
        for (final (i, topic) in topics.indexed)
          _MqttSub(
            topic,
            qos: _qos,
            color: _custom
                ? _customColor!
                : i == 0
                ? _color
                : _topicColors[(start + i) % _topicColors.length],
            alias: topics.length == 1 ? _alias.text.trim() : '',
          ),
      ], widget.device ? code : null),
    );
  }

  Widget _presets() {
    final all = _selected.every((e) => e);
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _code,
                onChanged: _updateCode,
                decoration: const InputDecoration(
                  labelText: '设备码',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () => setState(
                () => _selected.fillRange(0, _selected.length, !all),
              ),
              child: Text(all ? '取消全选' : '全选'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        for (final (index, row) in _deviceRows.indexed)
          Row(
            children: [
              Checkbox(
                value: _selected[index],
                onChanged: (v) => setState(() => _selected[index] = v!),
                visualDensity: VisualDensity.compact,
              ),
              Expanded(
                child: TextField(
                  controller: row,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      vertical: 7,
                      horizontal: 10,
                    ),
                  ),
                ),
              ),
            ],
          ),
        const SizedBox(height: 10),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final topics = _topics;
    final active = {
      for (final item in widget.existing)
        if (item.enabled && item.error == null) item.topic,
    };
    final found = topics.where(active.contains).length;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 24),
      title: Text(
        _edit
            ? '编辑订阅'
            : widget.device
            ? '快速订阅设备'
            : '添加订阅',
      ),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.device) _presets(),
              TextField(
                controller: _input,
                onChanged: (_) => setState(() {}),
                minLines: _edit || widget.device ? 1 : 3,
                maxLines: _edit ? 1 : 6,
                decoration: InputDecoration(
                  labelText: widget.device
                      ? '额外频道（可选）'
                      : _edit
                      ? '频道'
                      : '订阅频道',
                  hintText: 'device/+/status',
                  helperText: _edit ? null : '多个频道用换行、逗号、空格或分号分隔，自动去重',
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  NetDropdown<int>(
                    label: 'QoS',
                    value: _qos,
                    width: 140,
                    items: const {0: '0 最多一次', 1: '1 至少一次', 2: '2 仅一次'},
                    onChanged: (v) => setState(() => _qos = v),
                  ),
                  const SizedBox(width: 10),
                  if (topics.length <= 1)
                    Expanded(
                      child: NetField(
                        controller: _alias,
                        label: '别名（可选）',
                        width: null,
                      ),
                    )
                  else
                    Expanded(
                      child: Text(
                        found > 0
                            ? '已有 $found 个频道，将自动跳过'
                            : (_custom ? '新频道将使用同一个自定义颜色' : '将按顺序为频道分配颜色'),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    topics.length > 1 && !_custom ? '起始颜色' : '频道颜色',
                    style: const TextStyle(fontSize: 12),
                  ),
                  for (final c in _topicColors)
                    InkWell(
                      onTap: () => setState(() {
                        _custom = false;
                        _color = c;
                        _hex.text = _rgb(c);
                      }),
                      child: CircleAvatar(
                        radius: 12,
                        backgroundColor: c,
                        child: !_custom && _color == c
                            ? const Icon(
                                Icons.check,
                                color: Colors.white,
                                size: 16,
                              )
                            : null,
                      ),
                    ),
                  TextButton.icon(
                    icon: Icon(
                      _custom ? Icons.check : Icons.palette_outlined,
                      size: 16,
                    ),
                    label: const Text('自定义'),
                    onPressed: () => setState(() => _custom = true),
                  ),
                ],
              ),
              if (_custom)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: TextField(
                    controller: _hex,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: '自定义颜色',
                      hintText: '#4080FF',
                      isDense: true,
                      errorText: _customColor == null
                          ? '输入 6 位十六进制颜色，如 #4080FF'
                          : null,
                      prefixIcon: Icon(Icons.circle, color: _customColor),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(_edit ? '保存' : '订阅（${topics.length}）'),
        ),
      ],
    );
  }
}
