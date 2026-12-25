part of 'note_page.dart';

const _templates = {
  '每日工作记录': '## 今日计划\n- [ ] \n\n## 已完成\n\n## 明日待办',
  'Bug 排查': '## 环境与版本\n\n## 复现步骤\n1. \n\n## 预期结果\n\n## 实际结果\n\n## 修复与验证',
  '接口调试': '## URL\n\n## 请求参数\n\n## 响应\n\n## 结论',
  'MQTT 消息分析': '## 设备 SN\n\n## 频道 / QoS\n\n## 消息\n\n## 结论',
  '硬件调试': '## 设备与固件\n\n## 串口参数\n\n## 现象与日志\n\n## 分析',
  '网络故障排查': '## 目标与环境\n\n## DNS / TCP / TLS\n\n## 异常时间线\n\n## 结论',
  '测试用例': '| 步骤 | 预期 | 实际 |\n| --- | --- | --- |\n| 1 | | |',
  '待办清单': '- [ ] \n- [ ] \n- [ ] ',
  '会议记录': '## 参会人\n\n## 议题\n\n## 结论\n\n## 待办\n- [ ] ',
  '代码片段': '\x60\x60\x60dart\n\n\x60\x60\x60',
  '临时草稿': '',
};

String? detectNoteTool(String raw) {
  final s = raw.trim();
  if (s.length < 70 && InternetAddress.tryParse(s) != null) return 'http';
  if (RegExp(r'^device/[^/\s]+/(up|down)/\S+$').hasMatch(s)) return 'mqtt';
  if (RegExp(r'^https?://\S+$').hasMatch(s)) return 'url';
  if (RegExp(r'^-?\d{10}(?:\d{3}){0,3}$').hasMatch(s)) return 'time';
  if (RegExp(r'^#[a-fA-F0-9]{3,8}$').hasMatch(s)) return 'color';
  if (RegExp(r'^ey[\w-]+\.[\w-]+\.[\w-]*$').hasMatch(s)) return 'jwt';
  if (s.startsWith('{') || s.startsWith('[')) return 'json';
  if (s.length >= 16 && RegExp(r'^[a-zA-Z0-9+/]+=*$').hasMatch(s)) {
    return 'codec';
  }
  return null;
}

extension _WorkUi on NotePageState {
  String get _excerpt {
    final sel = _body.selection;
    return sel.isValid && !sel.isCollapsed
        ? sel.textInside(_body.text)
        : _body.text;
  }

  Widget _sendMenu() => PopupMenuButton<String>(
    tooltip: '发送选区或全文到工具',
    icon: const Icon(Icons.send_outlined, size: 17),
    onSelected: (id) async {
      final text = _excerpt;
      if (text.isEmpty) {
        _tell('请先输入或选择内容');
        return;
      }
      if (await flush() && mounted) widget.onSend?.call(id, text);
    },
    itemBuilder: (_) {
      const labels = {
        'json': 'JSON',
        'diff': '对比左侧',
        'time': '时间戳',
        'url': 'URL',
        'http': 'HTTP 跟踪草稿',
        'mqtt': 'MQTT 订阅草稿',
        'codec': '编解码',
        'hash': '哈希',
        'regex': '正则',
        'jwt': 'JWT',
        'text': '文本处理',
        'color': '颜色',
      };
      final preferred = detectNoteTool(_excerpt);
      return [
        for (final k in {?preferred, ...labels.keys})
          PopupMenuItem(
            value: k,
            child: Text('${k == preferred ? "推荐 · " : ""}${labels[k]}'),
          ),
      ];
    },
  );
  Future<void> _template(bool save) async {
    final custom = Map<String, String>.from(_shelf.data['templates'] ?? {});
    if (save) {
      if (noteAssetPattern.hasMatch(_note.text)) {
        _tell('模板仅保存文字，请先移除本地附件');
        return;
      }
      final name = await noteAsk(
        context,
        '保存为文字模板',
        hint: '可在内容中用 {{date}}、{{time}} 插入日期时间',
      );
      if (name == null || name.isEmpty || !mounted) return;
      if (custom.containsKey(name) || _templates.containsKey(name)) {
        _tell('模板名称已存在');
        return;
      }
      custom[name] = _note.text;
      _shelf.data['templates'] = custom;
      _patch({'templates': custom});
      _tell('已保存模板');
      return;
    }
    final all = {..._templates, ...custom};
    final key = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('从模板新建'),
        children: [
          for (final key in all.keys)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, key),
              child: Text(key),
            ),
        ],
      ),
    );
    if (key == null || !mounted) return;
    final now = DateTime.now().toString(), date = now.substring(0, 10);
    final text = all[key]!
        .replaceAll('{{date}}', date)
        .replaceAll('{{time}}', now.substring(11, 19));
    await _open(
      imported: Note.blank().change(
        title: '$key · $date',
        format: NoteFormat.markdown,
        text: text,
      ),
    );
  }

  Future<void> _splitWith(Axis? axis) async {
    if (!await flush() || !mounted) return;
    if (axis == null) {
      if (await _peer.currentState?.flushAndLock() == false || !mounted) return;
      _redraw(() => _split = null);
      await refresh();
      return;
    }
    final candidates = _items
        .where((n) => n.id != _note.id && !n.deleted)
        .toList();
    if (candidates.isEmpty) {
      _tell('请先创建第二篇笔记');
      return;
    }
    final target = await showDialog<Note>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('选择另一篇笔记'),
        children: [
          for (final n in candidates)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, n),
              child: Text(n.label, maxLines: 1),
            ),
        ],
      ),
    );
    if (target == null || !mounted) return;
    if (await _peer.currentState?.flushAndLock() == false || !mounted) return;
    _redraw(() {
      _peer = GlobalKey<NotePageState>();
      _second = target.id;
      _split = axis;
      _sidebar = false;
    });
  }

  Widget _panes(BuildContext c, BoxConstraints box) {
    final horizontal = _split == Axis.horizontal;
    if (_split == null) return _pane(c);
    final size = horizontal ? box.maxWidth : box.maxHeight;
    final floor = horizontal ? 350.0 : 292.0;
    final total = size.clamp(2 * floor + 8, double.infinity);
    final minShare = floor / (total - 8);
    final ratio = _share.clamp(minShare, 1 - minShare);
    return SingleChildScrollView(
      primary: false,
      scrollDirection: _split!,
      child: SizedBox(
        width: horizontal ? total : box.maxWidth,
        height: horizontal ? box.maxHeight : total,
        child: Flex(
          direction: _split ?? Axis.horizontal,
          children: [
            Expanded(flex: (ratio * 1000).round(), child: _pane(c)),
            if (_split != null) ...[
              MouseRegion(
                cursor: horizontal
                    ? SystemMouseCursors.resizeColumn
                    : SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => _redraw(() => _share = .5),
                  onPanUpdate: (v) => _redraw(
                    () => _share =
                        (ratio + (horizontal ? v.delta.dx : v.delta.dy) / total)
                            .clamp(.3, .7),
                  ),
                  child: Container(
                    width: horizontal ? 8 : null,
                    height: horizontal ? null : 8,
                    color: Theme.of(c).colorScheme.surfaceContainerHighest,
                  ),
                ),
              ),
              Expanded(
                flex: ((1 - ratio) * 1000).round(),
                child: NotePage(
                  key: _peer,
                  active: widget.active,
                  store: _store,
                  parentPane: this,
                  initialId: _second,
                  onSend: widget.onSend,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
