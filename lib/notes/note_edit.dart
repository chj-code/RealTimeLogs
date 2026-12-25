part of 'note_page.dart';

class _CodeIndent extends TextInputFormatter {
  final String unit;
  _CodeIndent(this.unit);
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue old,
    TextEditingValue next,
  ) {
    if (!old.selection.isValid ||
        !old.selection.isCollapsed ||
        !next.composing.isCollapsed ||
        next.text.length != old.text.length + 1) {
      return next;
    }
    final pos = old.selection.start;
    if (pos >= next.text.length || next.selection.end != pos + 1) return next;
    final char = next.text[pos];
    if (char == '\n') {
      final start = pos == 0 ? 0 : old.text.lastIndexOf('\n', pos - 1) + 1;
      final line = old.text.substring(start, pos);
      final indent =
          RegExp(r'^[ \t]*').stringMatch(line)! +
          (RegExp(r'[{(:\[]\s*$').hasMatch(line) ? unit : '');
      return TextEditingValue(
        text: next.text.replaceRange(pos + 1, pos + 1, indent),
        selection: TextSelection.collapsed(offset: pos + 1 + indent.length),
      );
    }
    final pair = const {'{': '}', '[': ']', '(': ')', '"': '"', "'": "'"}[char];
    if (pair != null &&
        (pos == old.text.length || RegExp(r'\s').hasMatch(old.text[pos]))) {
      return next.copyWith(
        text: next.text.replaceRange(pos + 1, pos + 1, pair),
      );
    }
    return next;
  }
}

extension _Assistant on NotePageState {
  void _sync(ScrollController from, ScrollController to) {
    if (!_syncScroll ||
        _syncing ||
        !from.hasClients ||
        !to.hasClients ||
        from.positions.length != 1 ||
        to.positions.length != 1 ||
        !from.position.hasContentDimensions ||
        !to.position.hasContentDimensions ||
        from.position.maxScrollExtent <= 0) {
      return;
    }
    _syncing = true;
    try {
      to.jumpTo(
        (from.offset / from.position.maxScrollExtent).clamp(0.0, 1.0) *
            to.position.maxScrollExtent,
      );
    } finally {
      _syncing = false;
    }
  }

  void _checkTask(String original, int at) {
    if (_frozen || original != _body.text) return;
    final old = _body.value;
    final next = original.replaceRange(
      at,
      at + 1,
      original[at] == ' ' ? 'x' : ' ',
    );
    _body.value = old.copyWith(text: next, composing: TextRange.empty);
    _note = _note.change(text: next);
    _changed(body: true);
    _beforeChange = old;
    _undoLabel = '撤销勾选';
    _previewText = next;
  }

  Future<void> _clipboardImage() async {
    final id = _note.id, edit = _body.value;
    try {
      final bytes = await const MethodChannel(
        'flutter_app_console/note_image',
      ).invokeMethod<Uint8List>('png');
      if (bytes == null || bytes.isEmpty) {
        _tell('剪贴板中没有可用图片');
        return;
      }
      if (bytes.length > 24 * 1024 * 1024) {
        throw const FormatException('图片超过 24 MB');
      }
      final image = await decodeNoteImage(bytes, 256);
      image.dispose();
      final key = await _store.addImage(bytes);
      if (!mounted || _frozen || _note.id != id || _body.value != edit) return;
      _mode = _Mode.compare;
      _insert('\n![图片](attachment:$key)\n');
    } catch (e) {
      _tell('粘贴图片失败 · $e');
    }
  }

  void _reveal(int start, int end) {
    _redraw(() {
      _showNarrow = false;
      if (_mode == _Mode.preview) _mode = _Mode.edit;
    });
    _body.selection = TextSelection(baseOffset: start, extentOffset: end);
    _revealSelection(_body.selection);
  }

  Future<void> _outline() async {
    final source = _body.text;
    final headings = RegExp(
      r'^(#{1,6})[ \t]+(.+)|^(?:class|enum|extension|function|def|func|void|fun)\s+.*',
      multiLine: true,
    ).allMatches(source).toList();
    final items = [
      for (final h in headings)
        (h.start, '${'  ' * ((h[1]?.length ?? 1) - 1)}${h[2] ?? h[0]}'),
      for (final p in _shelf.list('marks-${_note.id}'))
        if ((int.tryParse(p) ?? -1) >= 0 && int.parse(p) <= source.length)
          (
            int.parse(p),
            '★ ${source.substring(int.parse(p)).split('\n').first}',
          ),
    ];
    final pos = await showDialog<int>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('文档大纲与书签'),
        children: [
          if (items.isEmpty)
            const Padding(
              padding: EdgeInsets.all(18),
              child: Text('使用 Markdown 标题或添加行书签'),
            ),
          for (final e in items)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, e.$1),
              child: Text(e.$2, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
        ],
      ),
    );
    if (pos != null && mounted && source == _body.text) _reveal(pos, pos);
  }

  void _mark() {
    final at = _body.selection.start;
    if (at < 0) return;
    final key = 'marks-${_note.id}',
        pos = (at == 0 ? 0 : _body.text.lastIndexOf('\n', at - 1) + 1)
            .toString();
    final marks = _shelf.list(key);
    final removed = marks.remove(pos);
    if (!removed) marks.add(pos);
    _shelf.data[key] = marks;
    _patch({key: marks});
    _tell(removed ? '已取消书签' : '已添加行书签');
  }

  void _linesEdit(String action) {
    if (_frozen || !_body.selection.isValid) return;
    final v = _body.value, t = v.text, s = v.selection;
    final start = s.start == 0 ? 0 : t.lastIndexOf('\n', s.start - 1) + 1;
    final endAt = t.indexOf(
      '\n',
      s.end > s.start && t[s.end - 1] == '\n' ? s.end - 1 : s.end,
    );
    final end = endAt < 0 ? t.length : endAt;
    final line = t.substring(start, end);
    var a = start, b = end, value = line;
    switch (action) {
      case '缩进':
        value = line.split('\n').map((l) => _unit + l).join('\n');
      case '反缩进':
        value = line.replaceAll(
          RegExp(
            _unit == '\t' ? r'^\t' : '^ {1,${_unit.length}}',
            multiLine: true,
          ),
          '',
        );
      case '复制行':
        value = '$line\n$line';
      case '删除行':
        value = '';
        if (b < t.length) {
          b++;
        } else if (a > 0) {
          a--;
        }
      case '上移行':
        if (a == 0) return;
        a = start < 2 ? 0 : t.lastIndexOf('\n', start - 2) + 1;
        value = '$line\n${t.substring(a, start - 1)}';
      case '下移行':
        if (b == t.length) return;
        b = t.indexOf('\n', end + 1);
        if (b < 0) b = t.length;
        value = '${t.substring(end + 1, b)}\n$line';
    }
    _update(
      TextEditingValue(
        text: t.replaceRange(a, b, value),
        selection: TextSelection(baseOffset: a, extentOffset: a + value.length),
      ),
    );
    _beforeChange = v;
    _undoLabel = '撤销行操作';
  }

  Future<void> _searchAll() async {
    if (_frozen || !await flush() || !mounted) return;
    await _loadForSearch();
    if (!mounted) return;
    final notes = List<Note>.of(_items);
    final recent = _shelf.list('queries');
    final hit = await showDialog<SearchHit>(
      context: context,
      builder: (c) => NoteFindDialog(
        notes: notes,
        current: _note.id,
        recent: recent,
        onQuery: (q) {
          if (q.length > 160) return;
          recent.remove(q);
          recent.insert(0, q);
          if (recent.length > 12) recent.removeLast();
          _shelf.data['queries'] = recent;
          _patch({'queries': recent});
        },
      ),
    );
    if (hit == null || !mounted) return;
    final n = notes.firstWhere((n) => n.id == hit.id);
    await _open(target: n);
    if (mounted && n.id == _note.id && n.text == _body.text) {
      _reveal(hit.start, hit.end);
    }
  }

  Widget _editMenu() => PopupMenuButton<String>(
    tooltip: '编辑操作与大纲',
    icon: const Icon(Icons.tune, size: 18),
    onSelected: (v) {
      switch (v) {
        case '高级搜索':
          _searchAll();
        case '正文等宽':
        case '系统字体':
          _redraw(
            () => _font = v == '正文等宽'
                ? (Platform.isWindows ? 'Consolas' : 'Menlo')
                : '',
          );
        case '行距':
          _redraw(
            () => _lineSpacing = _lineSpacing == 1.55
                ? 1.9
                : _lineSpacing == 1.9
                ? 1.3
                : 1.55,
          );
        case '大纲':
          _outline();
        case '书签':
          _mark();
        case '粘贴图片':
          _clipboardImage();
        case '同步滚动':
          _redraw(() => _syncScroll = !_syncScroll);
        case '2 空格':
        case '4 空格':
        case 'Tab':
          _redraw(
            () => _unit = v == 'Tab'
                ? '\t'
                : v == '2 空格'
                ? '  '
                : '    ',
          );
        default:
          _linesEdit(v);
      }
    },
    itemBuilder: (_) => [
      for (final v in [
        '高级搜索',
        '大纲',
        '正文等宽',
        '系统字体',
        '行距',
        '书签',
        if (_note.format == NoteFormat.markdown) '同步滚动',
        if (_note.format != NoteFormat.plain) '粘贴图片',
        '缩进',
        '反缩进',
        '复制行',
        '删除行',
        '上移行',
        '下移行',
        '2 空格',
        '4 空格',
        'Tab',
      ])
        PopupMenuItem(
          value: v,
          child: Text(
            v == '书签'
                ? '添加或取消书签'
                : v == '同步滚动' && _syncScroll
                ? '✓ 同步滚动'
                : v,
          ),
        ),
    ],
  );
  Widget _mdMenu() => PopupMenuButton<String>(
    tooltip: 'Markdown 插入',
    icon: const Icon(Icons.add_box_outlined, size: 19),
    onSelected: _markdown,
    itemBuilder: (_) => [
      for (final v in [
        for (var i = 1; i <= 6; i++) '标题 $i',
        '斜体',
        '删除线',
        '行内代码',
        '链接',
        '引用',
        '有序列表',
        '待办',
        '表格',
        '分割线',
        '提示',
        '警告',
        '指定代码语言',
      ])
        PopupMenuItem(value: v, child: Text(v)),
    ],
  );
  Future<void> _markdown(String v) async {
    if (v.startsWith('标题 ')) {
      _insert('${'#' * int.parse(v.split(' ').last)} ');
      return;
    }
    if (v == '表格') {
      await _table();
      return;
    }
    if (v == '指定代码语言') {
      final lang = await noteAsk(context, '代码语言', hint: '例如 dart、json、python');
      if (lang != null && mounted) {
        _insert('\x60\x60\x60$lang\n', '\n\x60\x60\x60');
      }
      return;
    }
    final p = const {
      '斜体': ('*', '*'),
      '删除线': ('~~', '~~'),
      '行内代码': ('\x60', '\x60'),
      '链接': ('[', '](https://)'),
      '引用': ('> ', ''),
      '有序列表': ('1. ', ''),
      '待办': ('- [ ] ', ''),

      '分割线': ('\n\n---\n\n', ''),
      '提示': ('> [!NOTE]\n> ', ''),
      '警告': ('> [!WARNING]\n> ', ''),
    }[v]!;
    _insert(p.$1, p.$2);
  }
}

extension _MarkdownTools on NotePageState {
  Widget _slashBar() {
    final pos = _body.selection.extentOffset;
    if (_note.format != NoteFormat.markdown ||
        _mode == _Mode.preview ||
        pos < 1 ||
        !_body.selection.isCollapsed ||
        _body.text[pos - 1] != '/' ||
        (pos > 1 && _body.text[pos - 2] != '\n')) {
      return const SizedBox.shrink();
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      primary: false,
      child: Row(
        children: [
          for (final command in ['标题 1', '待办', '引用', '表格', '提示', '指定代码语言'])
            TextButton(
              onPressed: () {
                if (_body.selection.extentOffset != pos || _frozen) return;
                final source = _body.value;
                _update(
                  TextEditingValue(
                    text: source.text.replaceRange(pos - 1, pos, ''),
                    selection: TextSelection.collapsed(offset: pos - 1),
                  ),
                );
                _markdown(command);
              },
              child: Text(command),
            ),
        ],
      ),
    );
  }

  Future<void> _table() async {
    final before = _body.value, id = _note.id;
    final range = before.selection.isValid
        ? before.selection
        : TextSelection.collapsed(offset: before.text.length);
    final raw = range.textInside(before.text).trim();
    final lines = raw.isEmpty ? <String>[] : raw.split('\n');
    final isTable =
        lines.length > 1 &&
        lines[1].contains('---') &&
        lines.first.contains('|');
    final cells = <List<String>>[];
    for (final (i, line) in lines.indexed) {
      if (isTable && i == 1) continue;
      cells.add(
        isTable
            ? line
                  .trim()
                  .replaceFirst(RegExp(r'^\|'), '')
                  .replaceFirst(RegExp(r'\|$'), '')
                  .split(RegExp(r'(?<!\\)\|'))
                  .map((v) => v.trim())
                  .toList()
            : line.split('\t'),
      );
    }
    if (cells.isEmpty) cells.add(['名称', '值']);
    if (cells.length > 60 || cells.any((v) => v.length > 12)) {
      _tell('可视化编辑支持最多 60 行、12 列，请缩小选区');
      return;
    }
    var count = cells.fold<int>(2, (c, r) => c < r.length ? r.length : c);
    for (final row in cells) {
      while (row.length < count) {
        row.add('');
      }
    }
    if (cells.length == 1) cells.add(List.filled(count, '', growable: true));
    final result = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, change) => AlertDialog(
          title: const Text('编辑表格'),
          content: SizedBox(
            width: 620,
            child: SingleChildScrollView(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Column(
                  children: [
                    for (final (y, row) in cells.indexed)
                      Row(
                        children: [
                          for (var x = 0; x < count; x++)
                            SizedBox(
                              width: 142,
                              child: TextFormField(
                                key: ValueKey((x, y)),
                                initialValue: row[x],
                                decoration: InputDecoration(
                                  hintText: y == 0 ? '列标题 ${x + 1}' : '',
                                  border: const OutlineInputBorder(),
                                  isDense: true,
                                ),
                                onChanged: (v) => row[x] = v,
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: cells.length >= 60
                  ? null
                  : () => change(
                      () => cells.add(List.filled(count, '', growable: true)),
                    ),
              child: const Text('加行'),
            ),
            TextButton(
              onPressed: count >= 12
                  ? null
                  : () => change(() {
                      for (final row in cells) {
                        row.add('');
                      }
                      count++;
                    }),
              child: const Text('加列'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('应用表格'),
            ),
          ],
        ),
      ),
    );
    if (!mounted ||
        id != _note.id ||
        before.text != _body.text ||
        result != true ||
        _frozen) {
      return;
    }
    final output = StringBuffer();
    if (range.start > 0 && before.text[range.start - 1] != '\n') {
      output.writeln();
    }
    for (final (i, row) in cells.indexed) {
      output.writeln(
        '| ${row.map((s) => s.replaceAll(RegExp(r'(?<!\\)\|'), r'\|')).join(' | ')} |',
      );
      if (i == 0) output.writeln('|${' --- |' * count}');
    }
    _update(
      TextEditingValue(
        text: before.text.replaceRange(
          range.start,
          range.end,
          output.toString(),
        ),
        selection: TextSelection.collapsed(offset: range.start + output.length),
      ),
    );
    _beforeChange = before;
    _undoLabel = '撤销表格';
  }
}
