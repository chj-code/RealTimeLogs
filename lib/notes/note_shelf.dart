part of 'note_page.dart';

class _Shelf {
  final data = <String, dynamic>{};
  final tabs = <String>[], fixed = <String>{}, batch = <String>{};
  String view = '全部', sort = '修改';
  bool selecting = false;
  List<String> list(String key) =>
      data[key] is List ? (data[key] as List).whereType<String>().toList() : [];
  Map meta(String id) => data[id] is Map ? data[id] as Map : const {};
  String folder(String id) => meta(id)['folder'] ?? '';
  List<String> tags(String id) =>
      ((meta(id)['tags'] ?? const []) as List).whereType<String>().toList();
  bool flag(String id, String key) => meta(id)[key] == true;
  int value(String id, String key) => meta(id)[key] ?? 0;
  void restore(Map<String, dynamic> raw) {
    data.addAll(raw);
    tabs.addAll(list('tabs').toSet());
    fixed.addAll(list('fixed'));
    sort = data['sort'] ?? '修改';
  }

  bool show(Note n) {
    final id = n.id;
    if (view == '归档') return flag(id, 'archive');
    if (flag(id, 'archive')) return false;
    if (view == '收藏') return flag(id, 'star');
    if (view == '最近') return value(id, 'visit') > 0;
    if (view.startsWith('#')) return tags(id).contains(view.substring(1));
    if (view.startsWith('/')) {
      return folder(id) == view.substring(1) ||
          folder(id).startsWith('${view.substring(1)}/');
    }
    return true;
  }

  Object? _indexedOrder;
  Map<String, int> _rank = {};

  int compare(Note a, Note b) {
    if (view == '最近') {
      return value(b.id, 'visit').compareTo(value(a.id, 'visit'));
    }
    if (sort == '自定义') {
      if (!identical(_indexedOrder, data['order'])) {
        _indexedOrder = data['order'];
        _rank = {for (final (i, id) in list('order').indexed) id: i};
      }
      return (_rank[a.id] ?? -1).compareTo(_rank[b.id] ?? -1);
    }
    if (sort == '创建') {
      return value(b.id, 'created').compareTo(value(a.id, 'created'));
    }
    return 0;
  }
}

Future<String?> noteAsk(
  BuildContext context,
  String title, {
  String value = '',
  String? hint,
}) async {
  var text = value;
  return showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 360,
        child: TextFormField(
          initialValue: value,
          autofocus: true,
          decoration: InputDecoration(helperText: hint, helperMaxLines: 3),
          onChanged: (v) => text = v,
          onFieldSubmitted: (v) => Navigator.pop(c, v.trim()),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(c, text.trim()),
          child: const Text('确定'),
        ),
      ],
    ),
  );
}

extension _ShelfUi on NotePageState {
  void _patch(Map<String, dynamic> patch) {
    final other = _otherPane;
    // Share note metadata, keeping each pane's active tab and caret independent.
    if (!patch.containsKey('active') && other != null && other.mounted) {
      other._redraw(() => other._shelf.data.addAll(patch));
    }
    if (!_keepLayout) return;
    _layoutPending = _store.patchSettings(patch).catchError((Object e) {
      _tell('工作区未保存 · $e');
    });
  }

  void _layout() {
    if (widget.parentPane != null) return;
    final s = _shelf;
    _patch({
      'tabs': s.tabs,
      'fixed': s.fixed.toList(),
      'active': _note.id,
      'sort': s.sort,
      'width': _sidebarWidth,
      'positions': {
        for (final e in _positions.entries)
          if (s.tabs.contains(e.key))
            e.key: [
              e.value.revision,
              e.value.selection.baseOffset,
              e.value.selection.extentOffset,
              e.value.scroll,
            ],
      },
    });
  }

  void _visit(Note n) {
    final s = _shelf;
    if (!s.tabs.contains(n.id)) s.tabs.add(n.id);
    final now = DateTime.now().microsecondsSinceEpoch;
    final m = {
      ...s.meta(n.id),
      'visit': now,
      'created':
          s.meta(n.id)['created'] ?? (n.modified == 0 ? now : n.modified),
    };
    s.data[n.id] = m;
    _patch({n.id: m});
    _layout();
  }

  void _rebuildShelf(void Function() fn) => _redraw(fn);
  void _meta(Iterable<String> ids, Map<String, dynamic> change) {
    final patch = <String, dynamic>{};
    for (final id in ids) {
      patch[id] = _shelf.data[id] = {..._shelf.meta(id), ...change};
    }
    _patch(patch);
    _rebuildShelf(() {});
  }

  Future<void> _organize(String action, List<Note> notes) async {
    if (notes.isEmpty || _frozen) return;
    var n = notes.first;
    final s = _shelf, ids = notes.map((n) => n.id);
    if (action == '属性' && n.excerpt) {
      try {
        n = await _store.complete(n);
      } catch (e) {
        _tell('读取失败 · $e');
        return;
      }
      if (!mounted) return;
    }
    switch (action) {
      case '属性':
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(n.label),
            content: SelectableText(
              '目录  ${s.folder(n.id)}\n标签  ${s.tags(n.id).join(" · ")}\n创建或首次记录  ${DateTime.fromMicrosecondsSinceEpoch(s.value(n.id, 'created') == 0 ? n.modified : s.value(n.id, 'created'))}\n修改  ${DateTime.fromMicrosecondsSinceEpoch(n.modified)}\n正文  ${utf8.encode(n.text).length} 字节\n图片  ${noteAttachmentPattern.allMatches(n.text).length} 张\n修订  ${n.revision}',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      case '收藏':
      case '归档':
        final key = action == '收藏' ? 'star' : 'archive';
        _meta(ids, {key: !notes.every((v) => s.flag(v.id, key))});
      case '移至文件夹':
      case '标签':
      case '图标':
        final old = action == '标签'
            ? s.tags(n.id).join(' ')
            : action == '图标'
            ? s.meta(n.id)['icon'] ?? ''
            : s.folder(n.id);
        final text = await noteAsk(
          context,
          action,
          value: notes.length > 1 ? '' : old,
          hint: action == '标签'
              ? '空格或逗号分隔，多选时追加标签'
              : action == '图标'
              ? '输入一个表情，留空取消'
              : '输入目录路径，例如 项目/接口，留空移回根目录',
        );
        if (text == null || !mounted) return;
        if (action == '标签') {
          final tags = text
              .split(RegExp(r'[\s,，#]+'))
              .where((v) => v.isNotEmpty);
          final patch = <String, dynamic>{};
          for (final id in ids) {
            patch[id] = s.data[id] = {
              ...s.meta(id),
              'tags': {if (notes.length > 1) ...s.tags(id), ...tags}.toList(),
            };
          }
          _patch(patch);
          _rebuildShelf(() {});
        } else if (action == '图标') {
          _meta(ids, {'icon': text.characters.take(1).toString()});
        } else {
          _meta(ids, {
            'folder': text
                .split('/')
                .map((v) => v.trim())
                .where((v) => v.isNotEmpty)
                .join('/'),
          });
        }
      case '颜色':
        final color = await showDialog<int>(
          context: context,
          builder: (c) => SimpleDialog(
            title: const Text('标记颜色'),
            children: [
              Wrap(
                children: [
                  for (final color in [
                    0,
                    ...Colors.primaries.map((e) => e.toARGB32()),
                  ])
                    IconButton(
                      onPressed: () => Navigator.pop(c, color),
                      icon: Icon(
                        color == 0 ? Icons.block : Icons.circle,
                        color: color == 0 ? null : Color(color),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
        if (color != null && mounted) _meta(ids, {'color': color});
      case '批量管理':
        _rebuildShelf(() {
          s.selecting = true;
          s.batch.add(n.id);
        });
        return;
      case '移入回收站':
        if (await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: Text('将 ${notes.length} 篇笔记移入回收站？'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('移入回收站'),
                  ),
                ],
              ),
            ) !=
            true) {
          return;
        }
        for (final item in notes) {
          if (!mounted) return;
          await _move(item);
        }
      case '导出':
        final path = (await FilePicker.pickDirectory())?.toFilePath();
        if (path == null || !mounted || !await flush()) return;
        try {
          for (final target in notes) {
            final item = _items.firstWhere((i) => i.id == target.id);
            final f = File.fromUri(
              Directory(path).uri.resolve(
                '${item.id}-${DateTime.now().microsecondsSinceEpoch}.note.json',
              ),
            );
            final data = await exportNoteBackup(
              item.excerpt ? await _store.complete(item) : item,
              _store,
            );
            await f.create(exclusive: true);
            await f.writeAsBytes(data, flush: true);
          }
          _tell('已导出 ${notes.length} 篇笔记');
        } catch (e) {
          _tell('导出中断 · $e');
        }
    }
    if (mounted) {
      _rebuildShelf(() {
        s.batch.clear();
        s.selecting = false;
      });
    }
  }

  List<PopupMenuEntry<String>> _actions(List<Note> notes) => [
    for (final a in [
      '收藏',
      '归档',
      '移至文件夹',
      '标签',
      '颜色',
      '图标',
      '导出',
      if (!_shelf.selecting) ...['属性', '批量管理'],
      '移入回收站',
    ])
      PopupMenuItem(
        value: a,
        child: Text(
          a == '收藏' && notes.every((n) => _shelf.flag(n.id, 'star'))
              ? '取消收藏'
              : a == '归档' && notes.every((n) => _shelf.flag(n.id, 'archive'))
              ? '取消归档'
              : a,
        ),
      ),
  ];
  Future<void> _noteMenu(Offset at, Note n) async {
    final size = Overlay.of(context).context.size!;
    final result = await showMenu<String>(
      context: context,
      position: RelativeRect.fromSize(at & Size.zero, size),
      items: _actions([n]),
      popUpAnimationStyle: AnimationStyle.noAnimation,
    );
    if (result != null && mounted) await _organize(result, [n]);
  }

  Widget _shelfBar(List<Note> notes) {
    final s = _shelf;
    if (s.selecting) {
      final selected = _items
          .where((n) => s.batch.contains(n.id) && !n.deleted)
          .toList();
      return Row(
        children: [
          Checkbox(
            value:
                notes.isNotEmpty && notes.every((e) => s.batch.contains(e.id)),
            onChanged: (v) => _rebuildShelf(() {
              s.batch.clear();
              if (v == true) s.batch.addAll(notes.map((e) => e.id));
            }),
          ),
          Expanded(child: Text('${selected.length} 篇')),
          PopupMenuButton<String>(
            tooltip: '批量操作',
            enabled: selected.isNotEmpty,
            itemBuilder: (_) => _actions(selected),
            onSelected: (v) => _organize(v, selected),
          ),
          _icon(
            '退出多选',
            Icons.close,
            () => _rebuildShelf(() {
              s.selecting = false;
              s.batch.clear();
            }),
          ),
        ],
      );
    }
    final folders = <String>{...s.list('folders')}, tags = <String>{};
    for (final n in _items.where((n) => !n.deleted)) {
      var path = '';
      for (final part in s.folder(n.id).split('/').where((e) => e.isNotEmpty)) {
        path = '$path/$part';
        folders.add(path.substring(1));
      }
      tags.addAll(s.tags(n.id));
    }
    return Row(
      children: [
        Expanded(
          child: PopupMenuButton<String>(
            tooltip: '目录、收藏与标签',
            onSelected: (v) async {
              if (v == '新建文件夹' || v == '重命名文件夹') {
                final rename = v.startsWith('重');
                final old = rename ? s.view.substring(1) : '';
                final path = await noteAsk(
                  context,
                  v,
                  value: old,
                  hint: '用 / 分隔多级目录',
                );
                if (path == null ||
                    path.isEmpty ||
                    !mounted ||
                    path.split('/').any((v) => v.trim().isEmpty)) {
                  return;
                }
                String move(String f) =>
                    rename && (f == old || f.startsWith('$old/'))
                    ? path + f.substring(old.length)
                    : f;
                final patch = <String, dynamic>{
                  'folders': {...folders.map(move), path}.toList(),
                };
                if (rename) {
                  for (final n in _items) {
                    final f = s.folder(n.id);
                    if (move(f) != f) {
                      patch[n.id] = {...s.meta(n.id), 'folder': move(f)};
                    }
                  }
                }
                s.data.addAll(patch);
                _patch(patch);
                v = '/$path';
              }
              if (v == '批量管理') {
                _rebuildShelf(() => s.selecting = true);
                return;
              }
              if (v.startsWith('排序')) {
                _rebuildShelf(() {
                  s.sort = v.substring(2);
                  _byTitle = false;
                  _layout();
                });
                return;
              }
              _rebuildShelf(() => s.view = v);
            },
            itemBuilder: (_) => [
              for (final v in [
                '全部',
                '收藏',
                '最近',
                '归档',
                ...folders.map((f) => '/$f'),
                ...tags.map((v) => '#$v'),
                '新建文件夹',
                if (s.view.startsWith('/')) '重命名文件夹',
                '批量管理',
                '排序创建',
                '排序自定义',
              ])
                PopupMenuItem(
                  value: v,
                  child: Text(v.startsWith('排序') ? '按${v.substring(2)}排序' : v),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  const Icon(Icons.folder_open, size: 17),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(s.view, overflow: TextOverflow.ellipsis),
                  ),
                  const Icon(Icons.expand_more, size: 16),
                ],
              ),
            ),
          ),
        ),
        PopupMenuButton<String>(
          tooltip: '管理当前笔记',
          icon: const Icon(Icons.sell_outlined, size: 17),
          itemBuilder: (_) => _actions([_note]),
          onSelected: (v) => _organize(v, [_note]),
        ),
      ],
    );
  }

  Widget _tile(Note n, List<Note> notes) {
    final s = _shelf, id = n.id;
    final mark = [
      s.meta(id)['icon'] ?? '',
      if (s.flag(id, 'star')) '★',
      if (s.folder(id).isNotEmpty) '/${s.folder(id)}',
      ...s.tags(id).map((v) => '#$v'),
    ].where((e) => e.isNotEmpty).join(' ');
    void open() => s.selecting
        ? _rebuildShelf(() {
            if (!s.batch.remove(id)) s.batch.add(id);
          })
        : unawaited(_open(target: n));
    final body = GestureDetector(
      onSecondaryTapUp: (d) => _noteMenu(d.globalPosition, n),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (mark.isNotEmpty || s.value(id, 'color') != 0 || s.selecting)
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: InkWell(
                onTap: open,
                child: Text(
                  '${s.selecting
                      ? s.batch.contains(id)
                            ? "☑ "
                            : "☐ "
                      : ""}${s.value(id, 'color') > 0 ? '● ' : ''}$mark',
                  style: TextStyle(
                    fontSize: 12,
                    color: s.value(id, 'color') == 0
                        ? null
                        : Color(s.value(id, 'color')),
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          NoteListTile(
            note: n,
            selected: s.selecting ? s.batch.contains(id) : id == _note.id,
            snippet: _finder.snippet(n),
            onOpen: open,
            onMove: s.selecting ? open : () => _move(n),
          ),
        ],
      ),
    );
    return DragTarget<Note>(
      onAcceptWithDetails: (d) {
        final order = _items.map((v) => v.id).toList();
        final visible = notes.map((v) => v.id).toList();
        final dst = visible.indexOf(id);
        visible.remove(d.data.id);
        visible.insert(dst, d.data.id);
        final visibleIds = visible.toSet();
        final ids = [
          ...visible,
          ...order.where((v) => !visibleIds.contains(v)),
        ];
        _rebuildShelf(() {
          s.sort = '自定义';
          _byTitle = false;
          s.data['order'] = ids;
          _patch({'order': ids, 'sort': s.sort});
        });
      },
      onWillAcceptWithDetails: (v) => v.data.id != id,
      builder: (_, x, _) => Draggable<Note>(
        data: n,
        feedback: Material(child: Text(n.label)),
        child: body,
      ),
    );
  }
}

extension _OpenNotes on NotePageState {
  Future<void> _tabAction(String action, String id) async {
    final s = _shelf;
    if (_frozen || !await flush() || !mounted) return;
    if (action == '固定') {
      if (!s.fixed.remove(id)) {
        s.fixed.add(id);
        s.tabs.remove(id);
        s.tabs.insert(0, id);
      }
    } else {
      final index = s.tabs.indexOf(id);
      final closing = s.tabs
          .where(
            (e) =>
                !s.fixed.contains(e) &&
                (action == '关闭'
                    ? e == id
                    : action == '关闭其他'
                    ? e != id
                    : s.tabs.indexOf(e) > index),
          )
          .toList();
      if (closing.length == s.tabs.length) return;
      if (closing.contains(_note.id)) {
        final next = s.tabs.firstWhere((e) => !closing.contains(e));
        final target = _items
            .where((n) => n.id == next && !n.deleted)
            .firstOrNull;
        if (target == null) return;
        await _open(target: target);
        if (!mounted || closing.contains(_note.id)) return;
      }
      s.tabs.removeWhere(closing.contains);
    }
    _redraw(_layout);
  }

  Widget _tabBar() {
    final s = _shelf;
    final colors = Theme.of(context).colorScheme;
    final notes = {
      for (final n in _items)
        if (!n.deleted) n.id: n,
      _note.id: _note,
    };
    return SizedBox(
      height: 34,
      child: ReorderableListView.builder(
        scrollDirection: Axis.horizontal,
        buildDefaultDragHandles: false,
        itemCount: s.tabs.length,
        onReorder: (a, b) => _redraw(() {
          final id = s.tabs.removeAt(a);
          s.tabs.insert(a < b ? b - 1 : b, id);
          _layout();
        }),
        itemBuilder: (_, i) {
          final id = s.tabs[i], n = notes[id], active = id == _note.id;
          return ReorderableDragStartListener(
            key: ValueKey('tab-$id'),
            index: i,
            child: Material(
              color: active
                  ? colors.primaryContainer
                  : colors.surfaceContainerLow,
              child: Row(
                children: [
                  InkWell(
                    onTap: () => n == null ? null : _open(target: n),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 146),
                        child: Text(
                          '${s.fixed.contains(id) ? "◆ " : ""}${n?.label ?? "…"} ',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: active
                                ? FontWeight.bold
                                : FontWeight.normal,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '标签页操作',
                    onSelected: (a) => _tabAction(a, id),
                    itemBuilder: (_) => [
                      for (final a in [
                        '固定',
                        if (!s.fixed.contains(id)) '关闭',
                        '关闭其他',
                        '关闭右侧',
                      ])
                        PopupMenuItem(
                          value: a,
                          child: Text(
                            a == '固定' && s.fixed.contains(id) ? '取消固定' : a,
                          ),
                        ),
                    ],
                    child: const Icon(Icons.more_horiz, size: 18),
                  ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
